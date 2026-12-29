#![feature(const_trait_impl, default_field_values, deref_patterns, error_reporter, integer_casts, iter_order_by, lock_value_accessors, nonpoison_mutex, sync_nonpoison, type_changing_struct_update)]

use core::iter;
use std::process::ExitCode;

use camino::{Utf8Path, Utf8PathBuf};
use clap::Parser;
use futures::StreamExt as _;
use rasm_cli::{Invocation, application};
use rasm_mcp::Hub;
use rasm_mcp::routing::Settings;
use rmcp::model::MetaObject;

use crate::tools::Derang;

// --- [MODULES] -------------------------------------------------------------------------

mod adapter;
mod dap;
mod errors;
mod session;
mod tools;
mod uxp;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Parser)]
#[command(about, version)]
struct Arguments {
    #[arg(long, default_value = ".", value_parser = |given: &str| Utf8Path::new(given).canonicalize_utf8(), value_hint = clap::ValueHint::DirPath)]
    #[arg(help = "Folder whose project environment resolves adapters")]
    folder: Utf8PathBuf,
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() -> ExitCode {
    application::<Arguments>([module_path!(), rasm_mcp::telemetry::TARGET]).run(async |Invocation { args: Arguments { folder }, .. }, mut signals| {
        let instructions = "program takes the index shown by read threads and defaults to the program that stopped; thread defaults to its stopped thread";
        let tool_metadata = MetaObject(iter::once(("anthropic/alwaysLoad".to_owned(), true.into())).collect());
        let settings = Settings { instructions: Some(instructions.to_owned()), tool_metadata: Some(tool_metadata), .. };
        Hub::routed(rasm_mcp::implementation!(), settings, async |routers| Derang::build(&routers, folder)).await?.stdio(signals.next()).await
    })
}
