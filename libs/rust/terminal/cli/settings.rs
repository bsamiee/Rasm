use camino::Utf8PathBuf;
use clap::Args;
use clap_builder::ValueHint;
#[cfg(feature = "command")]
use rasm_telemetry::process::Variable;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Args, Debug)]
#[group(skip)]
pub struct Layers {
    #[cfg_attr(feature = "command", arg(add = Variable::Prefixed))]
    #[arg(long, global = true, value_name = "PATH", value_hint = ValueHint::FilePath)]
    #[arg(help = "Settings file layered over earlier ones and field defaults")]
    pub settings: Vec<Utf8PathBuf>,
}
