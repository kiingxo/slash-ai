//! slashd — the Slash server agent.
//!
//! Usage:
//!   slashd rpc                 JSON-lines RPC on stdin/stdout (used by the app over SSH)
//!   slashd daemon              background sampler / tracker
//!   slashd install-service     install + start the daemon (systemd, user systemd, or cron)
//!   slashd uninstall-service   stop + remove it
//!   slashd version             print the version

mod daemon;
mod docker;
mod drain;
mod exec;
mod fsops;
mod history;
mod logs;
mod metrics;
mod rpc;
mod search;
mod store;
mod sysinfo;
mod timeline;
mod track;
mod util;

fn usage() -> i32 {
    eprintln!("slashd {} — Slash server agent\n\nusage: slashd <rpc|daemon|install-service|uninstall-service|status|version>", util::VERSION);
    2
}

fn main() {
    let arg = std::env::args().nth(1).unwrap_or_default();
    let code = match arg.as_str() {
        "rpc" => rpc::serve(),
        "daemon" => daemon::run(),
        "install-service" => daemon::install_service(),
        "uninstall-service" => daemon::uninstall_service(),
        "status" => {
            println!("{}", daemon::status());
            0
        }
        "version" | "--version" | "-V" => {
            println!("{}", util::VERSION);
            0
        }
        _ => usage(),
    };
    std::process::exit(code);
}
