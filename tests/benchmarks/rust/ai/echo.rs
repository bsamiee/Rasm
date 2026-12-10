#![feature(default_field_values)]

use core::error::Error;
use std::sync::Arc;

use clap::Parser;
use rasm_bench::must;
use rmcp::ServiceExt as _;

// --- [MODELS] ---------------------------------------------------------------------------

#[derive(Debug, Parser)]
struct Options {
    tag: String,
}

// --- [OPERATIONS] -----------------------------------------------------------------------

async fn serve(tag: String) -> Result<(), Box<dyn Error + Send + Sync>> {
    let hub = server::hub(Arc::from(""), Some(Arc::from(tag))).await?;
    let running = Box::pin(hub.connection().serve(rmcp::transport::stdio())).await?;
    running.waiting().await?;
    hub.drain().await;
    Ok(())
}

// --- [COMPOSITION] ----------------------------------------------------------------------

mod server;

#[tokio::main(flavor = "current_thread")]
async fn main() { must(serve(Options::parse().tag).await); }
