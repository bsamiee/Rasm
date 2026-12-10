use clap::ValueEnum;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, Debug, ValueEnum)]
pub(crate) enum Corpus {
    Ascii,
    Unicode,
}
