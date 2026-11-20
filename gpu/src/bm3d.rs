//! BM3D hard-threshold denoising on the GPU (see `shaders/bm3d.wgsl`). The group-selection rules, search window,
//! threshold, transforms and Kaiser window are those of the CPU stage in `up60p::filters::bm3d`. Block matching can
//! pick different members than the CPU when distances are equal or nearly equal, so results agree in quality, not
//! bit for bit.

use crate::context::Gpu;
use bytemuck::{Pod, Zeroable};
use up60p::frame::Plane;

const N: usize = 8;
const STEP: usize = 4;
const LAMBDA: f32 = 2.7;
/// Workgroups per dispatch row; must equal `WG_ROW` in the shader.
const WG_ROW: usize = 4096;
/// `u32` words per reference block: group size and eight member positions.
const GROUP_WORDS: usize = 9;

#[repr(C)]
#[derive(Clone, Copy, Pod, Zeroable)]
struct Params {
    w: u32,
    h: u32,
    nx: u32,
    ny: u32,
    threshold: f32,
    ssd_limit: f32,
    pad: [u32; 2],
}

pub struct Bm3d {
    matching: wgpu::ComputePipeline,
    transform: wgpu::ComputePipeline,
    resolve: wgpu::ComputePipeline,
    layout: wgpu::BindGroupLayout,
    /// The DCT basis followed by the Kaiser window (beta = 2), 64 values each.
    consts: Vec<f32>,
}

fn entry(binding: u32, ty: wgpu::BufferBindingType) -> wgpu::BindGroupLayoutEntry {
    wgpu::BindGroupLayoutEntry {
        binding,
        visibility: wgpu::ShaderStages::COMPUTE,
        ty: wgpu::BindingType::Buffer { ty, has_dynamic_offset: false, min_binding_size: None },
        count: None,
    }
}

fn constants() -> Vec<f32> {
    let mut out = Vec::with_capacity(2 * N * N);
    for k in 0..N {
        let a = if k == 0 { (1.0 / N as f64).sqrt() } else { (2.0 / N as f64).sqrt() };
        for n in 0..N {
            out.push((a * (std::f64::consts::PI * (2 * n + 1) as f64 * k as f64 / (2 * N) as f64).cos()) as f32);
        }
    }
    let beta = 2.0f64;
    let i0 = |x: f64| {
        let (mut sum, mut term) = (1.0f64, 1.0f64);
        for k in 1..30 {
            term *= (x / 2.0) * (x / 2.0) / (k * k) as f64;
            sum += term;
        }
        sum
    };
    let k1: Vec<f64> = (0..N)
        .map(|i| {
            let r = 2.0 * i as f64 / (N - 1) as f64 - 1.0;
            i0(beta * (1.0 - r * r).max(0.0).sqrt()) / i0(beta)
        })
        .collect();
    for a in &k1 {
        for b in &k1 {
            out.push((a * b) as f32);
        }
    }
    out
}

/// Workgroup counts for `count` workgroups laid out in rows of `WG_ROW`.
fn dispatch_size(count: usize) -> (u32, u32) {
    (count.min(WG_ROW) as u32, count.div_ceil(WG_ROW).max(1) as u32)
}

impl Bm3d {
    pub fn new(gpu: &Gpu) -> Bm3d {
        let module = gpu.device.create_shader_module(wgpu::ShaderModuleDescriptor {
            label: Some("bm3d"),
            source: wgpu::ShaderSource::Wgsl(include_str!("shaders/bm3d.wgsl").into()),
        });
        let ro = wgpu::BufferBindingType::Storage { read_only: true };
        let rw = wgpu::BufferBindingType::Storage { read_only: false };
        let layout = gpu.device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
            label: None,
            entries: &[
                entry(0, wgpu::BufferBindingType::Uniform),
                entry(1, ro),
                entry(2, rw),
                entry(3, ro),
                entry(4, rw),
                entry(5, rw),
                entry(6, rw),
            ],
        });
        let pipeline_layout = gpu.device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
            label: None,
            bind_group_layouts: &[Some(&layout)],
            immediate_size: 0,
        });
        let make = |name: &str| {
            gpu.device.create_compute_pipeline(&wgpu::ComputePipelineDescriptor {
                label: Some(name),
                layout: Some(&pipeline_layout),
                module: &module,
                entry_point: Some(name),
                compilation_options: Default::default(),
                cache: None,
            })
        };
        Bm3d {
            matching: make("match_blocks"),
            transform: make("transform"),
            resolve: make("resolve"),
            layout,
            consts: constants(),
        }
    }

    /// `None` for planes smaller than a block, planes whose buffers do not fit the device, or a failed readback.
    pub fn denoise(&self, gpu: &Gpu, p: &Plane, sigma: f32) -> Option<Plane> {
        let (w, h) = (p.w, p.h);
        if w < N || h < N || w > 0xffff || h > 0xffff {
            return None;
        }
        let count = |len: usize| (len - N) / STEP + 1 + usize::from(!(len - N).is_multiple_of(STEP));
        let (nx, ny) = (count(w), count(h));
        let plane_bytes = (w * h * 4) as u64;
        let group_bytes = (nx * ny * GROUP_WORDS * 4) as u64;
        if !gpu.fits(plane_bytes) || !gpu.fits(group_bytes) || nx * ny > WG_ROW * 65535 {
            return None;
        }
        let _guard = gpu.lock.lock().unwrap_or_else(|e| e.into_inner());
        let match_limit = 2.0 * sigma * sigma + 400.0;
        let params = Params {
            w: w as u32,
            h: h as u32,
            nx: nx as u32,
            ny: ny as u32,
            threshold: LAMBDA * sigma,
            ssd_limit: match_limit * (N * N) as f32,
            pad: [0; 2],
        };
        let params = gpu.uniform(bytemuck::bytes_of(&params));
        let src = gpu.storage(bytemuck::cast_slice(&p.data));
        let groups = gpu.empty_storage(group_bytes);
        let consts = gpu.storage(bytemuck::cast_slice(&self.consts));
        let num = gpu.empty_storage(plane_bytes);
        let den = gpu.empty_storage(plane_bytes);
        let out = gpu.empty_storage(plane_bytes);
        let bind = gpu.device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: None,
            layout: &self.layout,
            entries: &[
                wgpu::BindGroupEntry { binding: 0, resource: params.as_entire_binding() },
                wgpu::BindGroupEntry { binding: 1, resource: src.as_entire_binding() },
                wgpu::BindGroupEntry { binding: 2, resource: groups.as_entire_binding() },
                wgpu::BindGroupEntry { binding: 3, resource: consts.as_entire_binding() },
                wgpu::BindGroupEntry { binding: 4, resource: num.as_entire_binding() },
                wgpu::BindGroupEntry { binding: 5, resource: den.as_entire_binding() },
                wgpu::BindGroupEntry { binding: 6, resource: out.as_entire_binding() },
            ],
        });
        let mut encoder = gpu.device.create_command_encoder(&wgpu::CommandEncoderDescriptor::default());
        for (pipeline, workgroups) in [
            (&self.matching, (nx * ny).div_ceil(64)),
            (&self.transform, nx * ny),
            (&self.resolve, (w * h).div_ceil(64)),
        ] {
            let (x, y) = dispatch_size(workgroups);
            let mut pass = encoder.begin_compute_pass(&wgpu::ComputePassDescriptor::default());
            pass.set_pipeline(pipeline);
            pass.set_bind_group(0, &bind, &[]);
            pass.dispatch_workgroups(x, y, 1);
        }
        gpu.queue.submit([encoder.finish()]);
        let data = gpu.read_f32(&out, w * h).ok()?;
        Some(Plane { w, h, data })
    }
}
