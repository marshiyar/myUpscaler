//! Each GPU stage against the CPU stage in `up60p`, which is the reference. Without a graphics adapter (not even a
//! software one) the tests report that and pass.

use up60p::filters::scale::resize;
use up60p::frame::Plane;
use up60p_gpu::GpuAccelerator;

/// Largest allowed difference on the 0..255 sample scale.
const TOLERANCE: f32 = 0.01;

fn accelerator() -> Option<GpuAccelerator> {
    match GpuAccelerator::new(true) {
        Ok(a) => Some(a),
        Err(e) => {
            eprintln!("no GPU available, test skipped: {e}");
            None
        }
    }
}

/// A deterministic test image with edges, gradients and noise.
pub fn picture(w: usize, h: usize) -> Plane {
    let mut p = Plane::new(w, h, 0.0);
    let mut state = 12345u32;
    for y in 0..h {
        for x in 0..w {
            state = state.wrapping_mul(1664525).wrapping_add(1013904223);
            let noise = (state >> 24) as f32 / 255.0 * 20.0;
            let edge = if (x / 9 + y / 7) % 2 == 0 { 40.0 } else { 200.0 };
            p.data[y * w + x] = (edge + (x as f32 * 0.5) + noise).clamp(0.0, 255.0);
        }
    }
    p
}

fn max_difference(a: &Plane, b: &Plane) -> f32 {
    assert_eq!((a.w, a.h), (b.w, b.h));
    a.data.iter().zip(&b.data).map(|(x, y)| (x - y).abs()).fold(0.0, f32::max)
}

#[test]
fn lanczos_matches_the_cpu() {
    let Some(gpu) = accelerator() else { return };
    use up60p::accel::Accelerator;
    for (sw, sh, dw, dh) in [(97, 61, 194, 122), (200, 120, 76, 44), (64, 64, 96, 96), (33, 17, 100, 50)] {
        let src = picture(sw, sh);
        let cpu = resize(&src, dw, dh);
        let fast = gpu.resize(&src, dw, dh).expect("the GPU resizes a small plane");
        let d = max_difference(&cpu, &fast);
        assert!(d <= TOLERANCE, "{sw}x{sh} -> {dw}x{dh}: max difference {d} on {}", gpu.name());
    }
}

/// Edges and gradients (the clean image), and the same image with Gaussian noise of standard deviation `sigma`.
fn noisy_pair(w: usize, h: usize, sigma: f32) -> (Plane, Plane) {
    let mut clean = Plane::new(w, h, 0.0);
    for y in 0..h {
        for x in 0..w {
            let base = if (x / 40 + y / 30) % 2 == 0 { 70.0 } else { 180.0 };
            clean.data[y * w + x] = base + x as f32 * 0.2 + y as f32 * 0.1;
        }
    }
    let mut noisy = clean.clone();
    let mut state = 2024u32;
    let mut uniform = || {
        state = state.wrapping_mul(1664525).wrapping_add(1013904223);
        ((state >> 8) as f32 + 0.5) / (1u32 << 24) as f32
    };
    for v in noisy.data.iter_mut() {
        let gauss = (-2.0 * uniform().ln()).sqrt() * (2.0 * std::f32::consts::PI * uniform()).cos();
        *v = (*v + sigma * gauss).clamp(0.0, 255.0);
    }
    (clean, noisy)
}

fn rms_error(a: &Plane, b: &Plane) -> f32 {
    (a.data.iter().zip(&b.data).map(|(x, y)| (x - y) * (x - y)).sum::<f32>() / a.data.len() as f32).sqrt()
}

/// BM3D picks group members by block distance, and equal or nearly equal distances can resolve differently on the
/// GPU, so the outputs are compared by how far apart they are (mean <= 0.5, 99th percentile <= 4.0 on the 0..255
/// scale) and by their error against the clean image (within 5% of the CPU's).
#[test]
fn bm3d_matches_the_cpu() {
    let Some(gpu) = accelerator() else { return };
    use up60p::accel::Accelerator;
    use up60p::filters::bm3d::denoise_plane;
    for (w, h) in [(160, 120), (203, 131)] {
        let (clean, noisy) = noisy_pair(w, h, 10.0);
        let cpu = denoise_plane(&noisy, 10.0);
        let fast = gpu.bm3d(&noisy, 10.0).expect("the GPU denoises a small plane");
        assert_eq!((fast.w, fast.h), (w, h));
        let mut diffs: Vec<f32> = cpu.data.iter().zip(&fast.data).map(|(a, b)| (a - b).abs()).collect();
        diffs.sort_by(|a, b| a.total_cmp(b));
        let mean = diffs.iter().sum::<f32>() / diffs.len() as f32;
        let p99 = diffs[(diffs.len() * 99 / 100).min(diffs.len() - 1)];
        let (noisy_err, cpu_err, gpu_err) =
            (rms_error(&noisy, &clean), rms_error(&cpu, &clean), rms_error(&fast, &clean));
        println!(
            "{w}x{h} on {}: mean diff {mean:.4}, p99 diff {p99:.4}, max diff {:.3}; rms vs clean: noisy {noisy_err:.3}, cpu {cpu_err:.3}, gpu {gpu_err:.3}",
            gpu.name(),
            diffs[diffs.len() - 1]
        );
        assert!(mean <= 0.5, "mean difference {mean}");
        assert!(p99 <= 4.0, "99th percentile difference {p99}");
        assert!(gpu_err <= cpu_err * 1.05, "gpu rms {gpu_err} against cpu rms {cpu_err}");
        assert!(gpu_err < noisy_err * 0.8, "gpu rms {gpu_err} against noisy rms {noisy_err}");
    }
    assert!(gpu.bm3d(&Plane::new(7, 40, 0.0), 10.0).is_none());
    assert!(gpu.bm3d(&Plane::new(40, 7, 0.0), 10.0).is_none());
}
