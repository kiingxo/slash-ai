//! slashd — the Slash server agent.
//!
//! Usage:
//!   slashd rpc                 JSON-lines RPC on stdin/stdout (used by the app over SSH)
//!   slashd daemon              background sampler / tracker
//!   slashd install-service     install + start the daemon (systemd, user systemd, or cron)
//!   slashd uninstall-service   stop + remove it
//!   slashd mcp [--allow-writes] [--allow-exec]
//!                              MCP server on stdin/stdout (for AI coding agents)
//!   slashd mcp --print-config <claude|codex|gemini>
//!   slashd sentinel-check      one sentinel evaluation pass (dry run), printed as JSON
//!   slashd version             print the version

mod channels;
mod cmdpolicy;
mod daemon;
mod docker;
mod drain;
mod exec;
mod fsops;
mod history;
mod http;
mod incidents;
mod llm;
mod logs;
mod mcp;
mod metrics;
mod redact;
mod report;
mod rpc;
mod search;
mod sentinel;
mod store;
mod sysinfo;
mod timeline;
mod track;
mod util;

fn usage() -> i32 {
    eprintln!("slashd {} — Slash server agent\n\nusage: slashd <rpc|daemon|mcp|sentinel-check|install-service|uninstall-service|status|version>\n       slashd mcp [--allow-writes] [--allow-exec] [--print-config claude|codex|gemini]", util::VERSION);
    2
}

fn main() {
    let arg = std::env::args().nth(1).unwrap_or_default();
    let code = match arg.as_str() {
        "rpc" => rpc::serve(),
        "daemon" => daemon::run(),
        "mcp" => mcp::main(std::env::args().skip(2).collect()),
        "sentinel-check" => sentinel::check_cli(),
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
