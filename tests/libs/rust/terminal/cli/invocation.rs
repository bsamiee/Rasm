use std::ffi::OsString;

use camino::Utf8PathBuf;
use serde::{Deserialize, Serialize};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Deserialize, Serialize)]
pub struct Report {
    pub required: String,
    pub tags: Vec<String>,

    pub layers: Vec<Utf8PathBuf>,
    pub settings: Vec<(Option<String>, Option<String>)>,
    pub export: Vec<(Option<String>, Option<String>)>,

    pub log: Option<Utf8PathBuf>,
    pub image: Option<Utf8PathBuf>,
    pub cache: Option<Utf8PathBuf>,
    pub state: Option<Utf8PathBuf>,
    pub runtime: Option<Utf8PathBuf>,
}

impl Report {
    #[must_use]
    pub fn variables(rows: Vec<(OsString, OsString)>) -> Vec<(Option<String>, Option<String>)> { rows.into_iter().map(|(name, value)| (name.into_string().ok(), value.into_string().ok())).collect() }
}
