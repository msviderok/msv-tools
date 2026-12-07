mod api;
mod audio;
mod config;
mod error_reporter;
mod gateway;
mod orchestrator;
mod stt;
mod t3;

const APP_VERSION: &str = env!("CARGO_PKG_VERSION");

fn main() -> anyhow::Result<()> {
    // Headless operation is the default, including when T3 Voice passes --daemon.
    let orch = orchestrator::new_orchestrator();
    api::start_api_server(orch.clone())?;
    if let Err(err) = gateway::start_gateway(orch) {
        eprintln!("[Gateway] Failed to start: {err:#}");
    }
    loop {
        std::thread::park();
    }
}
