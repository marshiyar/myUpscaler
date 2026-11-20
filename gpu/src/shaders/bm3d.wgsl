// BM3D hard-threshold denoising, one pass per stage:
//   match_blocks: one thread per reference block picks the group members (the CPU's search window, stride and limit).
//   transform:    one workgroup per group: 2D DCT per member, Walsh-Hadamard across the group, threshold, inverse,
//                 then the Kaiser-weighted contributions are accumulated per pixel.
//   resolve:      numerator / denominator.
// Contributions from different groups land on the same pixels, and WGSL has no float atomics, so numerator and
// denominator are fixed-point i32 sums (NUM_SCALE, DEN_SCALE). Integer addition is exact and order independent, so
// the result does not depend on thread scheduling. A pixel receives at most about 600 contributions (16 block
// positions covering it, each chosen by at most 36 references), each of magnitude below 300 and weight at most 1:
// the numerator stays below 600 * 300 * 8192 < 2^31 and the denominator below 600 * 65536.

const NUM_SCALE: f32 = 8192.0;
const DEN_SCALE: f32 = 65536.0;
const WG_ROW: u32 = 4096u;
const N: u32 = 8u;
const STEP_SEARCH: i32 = 2;
const SEARCH: i32 = 10;

struct Params {
    w: u32,
    h: u32,
    nx: u32,
    ny: u32,
    threshold: f32,
    ssd_limit: f32,
    pad0: u32,
    pad1: u32,
}

@group(0) @binding(0) var<uniform> p: Params;
@group(0) @binding(1) var<storage, read> src: array<f32>;
// Per reference block: group size, then the packed (x | y << 16) position of each member (the reference first).
@group(0) @binding(2) var<storage, read_write> groups: array<u32>;
// 64 DCT basis values (row k, column n), then 64 Kaiser window values.
@group(0) @binding(3) var<storage, read> consts: array<f32>;
@group(0) @binding(4) var<storage, read_write> num: array<atomic<i32>>;
@group(0) @binding(5) var<storage, read_write> den: array<atomic<i32>>;
@group(0) @binding(6) var<storage, read_write> out: array<f32>;

// Position of grid index i: every 4 pixels, the last block flush with the edge.
fn grid_pos(i: u32, len: u32, count: u32) -> u32 {
    if (i == count - 1u && (len - N) % 4u != 0u) {
        return len - N;
    }
    return i * 4u;
}

@compute @workgroup_size(64)
fn match_blocks(@builtin(workgroup_id) wid: vec3<u32>, @builtin(local_invocation_index) lid: u32) {
    let r = (wid.y * WG_ROW + wid.x) * 64u + lid;
    if (r >= p.nx * p.ny) {
        return;
    }
    let rx = i32(grid_pos(r % p.nx, p.w, p.nx));
    let ry = i32(grid_pos(r / p.nx, p.h, p.ny));
    let w = i32(p.w);
    var best_d: array<f32, 7>;
    var best_p: array<u32, 7>;
    var kept = 0u;
    var total = 0u;
    let y_lo = max(ry - SEARCH, 0);
    let y_hi = min(ry + SEARCH, i32(p.h) - 8);
    let x_lo = max(rx - SEARCH, 0);
    let x_hi = min(rx + SEARCH, w - 8);
    for (var cy = y_lo; cy <= y_hi; cy += STEP_SEARCH) {
        for (var cx = x_lo; cx <= x_hi; cx += STEP_SEARCH) {
            if (cx == rx && cy == ry) {
                continue;
            }
            var ssd = 0.0;
            var ok = true;
            for (var j = 0; j < 8; j++) {
                let a = (ry + j) * w + rx;
                let b = (cy + j) * w + cx;
                for (var i = 0; i < 8; i++) {
                    let d = src[a + i] - src[b + i];
                    ssd += d * d;
                }
                if (j % 2 == 1 && ssd > p.ssd_limit) {
                    ok = false;
                    break;
                }
            }
            if (!ok) {
                continue;
            }
            total++;
            if (kept < 7u || ssd < best_d[6]) {
                // Insert after equal distances, keeping the list ascending; the last entry falls off when full.
                var at = min(kept, 6u);
                while (at > 0u && best_d[at - 1u] > ssd) {
                    best_d[at] = best_d[at - 1u];
                    best_p[at] = best_p[at - 1u];
                    at--;
                }
                best_d[at] = ssd;
                best_p[at] = u32(cx) | (u32(cy) << 16u);
                kept = min(kept + 1u, 7u);
            }
        }
    }
    var size = 1u;
    while (size * 2u <= min(total + 1u, 8u)) {
        size *= 2u;
    }
    let base = r * 9u;
    groups[base] = size;
    groups[base + 1u] = u32(rx) | (u32(ry) << 16u);
    for (var g = 1u; g < size; g++) {
        groups[base + 1u + g] = best_p[g - 1u];
    }
}

var<workgroup> blk: array<f32, 512>;
var<workgroup> tmp: array<f32, 512>;
var<workgroup> kept_count: atomic<u32>;

@compute @workgroup_size(64)
fn transform(@builtin(workgroup_id) wid: vec3<u32>, @builtin(local_invocation_index) t: u32) {
    let r = wid.y * WG_ROW + wid.x;
    if (r >= p.nx * p.ny) {
        return;
    }
    let base = r * 9u;
    let size = groups[base];
    let y = t / 8u;
    let x = t % 8u;
    if (t == 0u) {
        atomicStore(&kept_count, 0u);
    }
    for (var g = 0u; g < size; g++) {
        let pos = groups[base + 1u + g];
        blk[g * 64u + t] = src[((pos >> 16u) + y) * p.w + (pos & 0xffffu) + x];
    }
    workgroupBarrier();
    // Rows: tmp[y][k] = sum_n B[y][n] * M[k][n].
    for (var g = 0u; g < size; g++) {
        var s = 0.0;
        for (var n = 0u; n < 8u; n++) {
            s += blk[g * 64u + y * 8u + n] * consts[x * 8u + n];
        }
        tmp[g * 64u + t] = s;
    }
    workgroupBarrier();
    // Columns: B'[u][x] = sum_y M[u][y] * tmp[y][x].
    for (var g = 0u; g < size; g++) {
        var s = 0.0;
        for (var n = 0u; n < 8u; n++) {
            s += consts[y * 8u + n] * tmp[g * 64u + n * 8u + x];
        }
        blk[g * 64u + t] = s;
    }
    workgroupBarrier();
    // Walsh-Hadamard across the group at this coefficient, threshold, and back.
    var v: array<f32, 8>;
    for (var g = 0u; g < size; g++) {
        v[g] = blk[g * 64u + t];
    }
    let scale = 1.0 / sqrt(f32(size));
    for (var len = 1u; len < size; len *= 2u) {
        for (var s = 0u; s < size; s += len * 2u) {
            for (var k = s; k < s + len; k++) {
                let a = v[k];
                let b = v[k + len];
                v[k] = a + b;
                v[k + len] = a - b;
            }
        }
    }
    var kept = 0u;
    for (var g = 0u; g < size; g++) {
        v[g] *= scale;
        if (abs(v[g]) < p.threshold) {
            v[g] = 0.0;
        } else {
            kept++;
        }
    }
    atomicAdd(&kept_count, kept);
    for (var len = 1u; len < size; len *= 2u) {
        for (var s = 0u; s < size; s += len * 2u) {
            for (var k = s; k < s + len; k++) {
                let a = v[k];
                let b = v[k + len];
                v[k] = a + b;
                v[k + len] = a - b;
            }
        }
    }
    for (var g = 0u; g < size; g++) {
        blk[g * 64u + t] = v[g] * scale;
    }
    workgroupBarrier();
    let weight = 1.0 / f32(max(atomicLoad(&kept_count), 1u));
    // Inverse rows: tmp[y][k] = sum_n B[y][n] * M[n][k].
    for (var g = 0u; g < size; g++) {
        var s = 0.0;
        for (var n = 0u; n < 8u; n++) {
            s += blk[g * 64u + y * 8u + n] * consts[n * 8u + x];
        }
        tmp[g * 64u + t] = s;
    }
    workgroupBarrier();
    // Inverse columns: B'[u][x] = sum_y M[y][u] * tmp[y][x]; each result goes straight to its pixel.
    let window = consts[64u + t] * weight;
    for (var g = 0u; g < size; g++) {
        var s = 0.0;
        for (var n = 0u; n < 8u; n++) {
            s += consts[n * 8u + y] * tmp[g * 64u + n * 8u + x];
        }
        let pos = groups[base + 1u + g];
        let at = ((pos >> 16u) + y) * p.w + (pos & 0xffffu) + x;
        atomicAdd(&num[at], i32(round(window * s * NUM_SCALE)));
        atomicAdd(&den[at], i32(round(window * DEN_SCALE)));
    }
}

@compute @workgroup_size(64)
fn resolve(@builtin(workgroup_id) wid: vec3<u32>, @builtin(local_invocation_index) lid: u32) {
    let i = (wid.y * WG_ROW + wid.x) * 64u + lid;
    if (i >= p.w * p.h) {
        return;
    }
    let d = atomicLoad(&den[i]);
    if (d > 0) {
        out[i] = f32(atomicLoad(&num[i])) / f32(d) * (DEN_SCALE / NUM_SCALE);
    } else {
        out[i] = src[i];
    }
}
