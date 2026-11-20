//! Times the CPU and GPU stages on a 1920x1080 plane: `cargo run --release --example bench`.

use std::time::Instant;
use up60p::accel::Accelerator;
use up60p::filters::bm3d::denoise_plane;
use up60p::filters::scale::resize;
use up60p::frame::Plane;
use up60p_gpu::GpuAccelerator;

fn main() {
    let mut src = Plane::new(1920, 1080, 0.0);
    for (i, v) in src.data.iter_mut().enumerate() {
        *v = ((i * 7919) % 251) as f32;
    }
    let gpu = match GpuAccelerator::new(true) {
        Ok(g) => g,
        Err(e) => {
            println!("no GPU: {e}");
            return;
        }
    };
    println!("adapter: {}", gpu.name());
    let time = |label: &str, f: &dyn Fn() -> Plane| {
        f();
        let start = Instant::now();
        let runs = 5;
        let mut last = None;
        for _ in 0..runs {
            last = Some(f());
        }
        println!("{label:<28} {:>8.1} ms", start.elapsed().as_secs_f64() * 1000.0 / runs as f64);
        last.unwrap()
    };
    let cpu = time("lanczos x2 CPU", &|| resize(&src, 3840, 2160));
    let fast = time("lanczos x2 GPU", &|| gpu.resize(&src, 3840, 2160).unwrap());
    let d = cpu.data.iter().zip(&fast.data).map(|(a, b)| (a - b).abs()).fold(0.0f32, f32::max);
    println!("max difference {d}");

    // BM3D on a noisy 1920x1080 plane (one run is enough for the CPU: it takes seconds).
    let mut noisy = Plane::new(1920, 1080, 0.0);
    let mut state = 7u32;
    for (i, v) in noisy.data.iter_mut().enumerate() {
        state = state.wrapping_mul(1664525).wrapping_add(1013904223);
        let base = if ((i % 1920) / 60 + (i / 1920) / 45) % 2 == 0 { 80.0 } else { 170.0 };
        *v = base + (state >> 24) as f32 / 255.0 * 20.0 - 10.0;
    }
    let start = Instant::now();
    let cpu = denoise_plane(&noisy, 10.0);
    println!("{:<28} {:>8.1} ms", "bm3d CPU", start.elapsed().as_secs_f64() * 1000.0);
    let fast = time("bm3d GPU", &|| gpu.bm3d(&noisy, 10.0).unwrap());
    let mean = cpu.data.iter().zip(&fast.data).map(|(a, b)| (a - b).abs()).sum::<f32>() / cpu.data.len() as f32;
    println!("bm3d mean difference {mean:.4}");
}
