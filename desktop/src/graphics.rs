//! Processing on the graphics card: the stored preference and the switch that installs or removes the GPU stages in
//! the backend (`up60p-gpu`). A software adapter is never used; without a graphics card every stage runs on the CPU.

use std::path::PathBuf;
use std::sync::{Arc, Mutex};

use up60p::accel::{self, Accelerator};
use up60p_gpu::GpuAccelerator;

/// What the log says about the processing hardware for a run.
#[derive(Debug, PartialEq, Eq)]
pub enum Hardware {
    Gpu(String),
    Cpu,
    /// The preference is on but no graphics card could be opened.
    Unavailable(String),
}

impl Hardware {
    pub fn describe(&self) -> String {
        match self {
            Hardware::Gpu(name) => format!("Processing on the graphics card: {name}\n"),
            Hardware::Cpu => "Processing on the processor.\n".into(),
            Hardware::Unavailable(why) => format!("No usable graphics card ({why}); processing on the processor.\n"),
        }
    }
}

fn file() -> Option<PathBuf> {
    crate::presets::settings_dir().map(|d| d.join("app.txt"))
}

/// The stored preference; on when nothing is stored.
pub fn parse(text: &str) -> bool {
    !text.lines().map(str::trim).any(|l| l == "gpu=off")
}

pub fn format(use_gpu: bool) -> String {
    format!("# myUpscaler preferences.\ngpu={}\n", if use_gpu { "on" } else { "off" })
}

pub fn load() -> bool {
    file().and_then(|f| std::fs::read_to_string(f).ok()).map(|t| parse(&t)).unwrap_or(true)
}

pub fn save(use_gpu: bool) {
    let Some(file) = file() else { return };
    if let Some(dir) = file.parent() {
        let _ = std::fs::create_dir_all(dir);
    }
    let _ = std::fs::write(file, format(use_gpu));
}

/// The opened graphics card, kept for the rest of the run (opening it takes a moment).
static OPENED: Mutex<Option<Result<Arc<GpuAccelerator>, String>>> = Mutex::new(None);

/// Installs or removes the GPU stages in the backend according to `use_gpu` and says which hardware will be used.
pub fn apply(use_gpu: bool) -> Hardware {
    if !use_gpu {
        accel::clear();
        return Hardware::Cpu;
    }
    let mut opened = OPENED.lock().unwrap_or_else(|e| e.into_inner());
    let result = opened.get_or_insert_with(|| GpuAccelerator::new(false).map(Arc::new));
    match result {
        Ok(gpu) => {
            let name = gpu.name();
            accel::install(gpu.clone());
            Hardware::Gpu(name)
        }
        Err(why) => {
            accel::clear();
            Hardware::Unavailable(why.clone())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preference_round_trips_and_defaults_to_on() {
        assert!(parse(""));
        assert!(parse("# comment\n"));
        assert!(parse(&format(true)));
        assert!(!parse(&format(false)));
        assert!(!parse("gpu=off\n"));
        // Anything but an explicit off keeps the default.
        assert!(parse("gpu=maybe\n"));
    }

    #[test]
    fn descriptions_name_the_hardware() {
        assert!(Hardware::Gpu("Card".into()).describe().contains("Card"));
        assert!(Hardware::Cpu.describe().contains("processor"));
        assert!(Hardware::Unavailable("none".into()).describe().contains("none"));
    }
}
