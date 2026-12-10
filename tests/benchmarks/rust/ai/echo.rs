use clap::Parser;
use rasm_bench::must;
use rasm_bench_ai::serve_echo;

// --- [MODELS] ---------------------------------------------------------------------------

#[derive(Debug, Parser)]
struct Options {
    tag: String,
}

// --- [COMPOSITION] ----------------------------------------------------------------------

#[tokio::main(flavor = "current_thread")]
async fn main() { must(serve_echo(Options::parse().tag).await); }
