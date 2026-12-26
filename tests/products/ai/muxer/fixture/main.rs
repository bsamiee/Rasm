#![feature(error_reporter)]

use std::process::ExitCode;

use rasm_cli::command::InvocationError;
use rasm_cli::{Invocation, application};

use self::tools::Arguments;

// --- [MODULES] -------------------------------------------------------------------------

mod tools;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() -> ExitCode { application::<Arguments>([module_path!()]).run(async |Invocation { args, .. }, signals| Ok::<_, InvocationError>(args.serve(signals).await)) }
