#![feature(deref_patterns)]

use core::panic::AssertUnwindSafe;
use std::panic;
use std::path::Path;

use futures::FutureExt as _;
use mcp_muxer_tests::{Agent, Echo, HarnessError, Isolated, Whoami, call, called, decoded, text};
use rasm_testing::{Failure, Folder};
use rmcp::RoleClient;
use rmcp::model::CallToolRequestParams;
use rmcp::service::RunningService;
use sysinfo::{Pid, ProcessRefreshKind, ProcessesToUpdate, System, UpdateKind};

// --- [CONSTANTS] -----------------------------------------------------------------------

const HOME: &str = "HOME";

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn scoped(test: impl AsyncFnOnce(&Isolated) -> Result<(), HarnessError>) -> Result<(), Failure> {
    let ended = async |folder: &Folder| {
        let isolated = Isolated::new(folder.path(), env!("CARGO_BIN_FILE_MCP_MUXER"), env!("CARGO_BIN_EXE_mcp-fixture"))?;
        let outcome = AssertUnwindSafe(test(&isolated)).catch_unwind().await;
        isolated.ended().await?;
        outcome.unwrap_or_else(|panicked| panic::resume_unwind(panicked))
    };
    Folder::scoped(Path::new(env!("CARGO_TARGET_TMPDIR")), ended).await
}

async fn whoami(running: &RunningService<RoleClient, Agent>, name: &str) -> Result<Whoami, HarnessError> {
    let pid = decoded::<u32>(text(&called(running, CallToolRequestParams::new("whoami")).await?).as_bytes())?;
    let mut system = System::new()?;
    system.refresh_processes_specifics(ProcessesToUpdate::Some(&[Pid::from_u32(pid)]), true, ProcessRefreshKind::nothing().with_cwd(UpdateKind::Always).with_environ(UpdateKind::Always));
    let process = system.process(Pid::from_u32(pid)).ok_or(HarnessError::Gone { pid })?;
    let value = process.environ().iter().find_map(|entry| entry.to_str()?.split_once('=').filter(|&(held, _)| held == name).map(|(_, value)| value.to_owned()));
    Ok(Whoami { pid, directory: process.cwd().map(Path::to_path_buf), value })
}

async fn echoed(running: &RunningService<RoleClient, Agent>, said: &str) -> Result<String, HarnessError> { Ok(text(&called(running, call("echo", &Echo { text: said.to_owned() })?).await?)) }

// --- [COMPOSITION] ---------------------------------------------------------------------

mod daemon;
mod sharing;
