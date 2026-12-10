use clap::Parser as _;
use rasm_bench::{NativeOptions, must, request_interactive_qos};
use rasm_bench_documents::{Profile, pdf, typst, workbooks};

// --- [COMPOSITION] --------------------------------------------------------------------

fn main() {
    let options = NativeOptions::parse();
    must(request_interactive_qos());
    let mut reports = Vec::new();
    let mut profile = Profile::Counters { options: &options, reports: &mut reports };
    pdf::benchmarks(&mut profile);
    typst::benchmarks(&mut profile);
    workbooks::benchmarks(&mut profile);
    must(options.write(&reports));
}
