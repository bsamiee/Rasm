use std::io;
use std::path::PathBuf;

use toml::{de, ser};

use crate::document::{Document, Origin};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum LoadError {
    #[error(transparent)]
    File(#[from] io::Error),
    #[error("{}", origin.excerpt("cannot parse settings"))]
    Parse { origin: Origin, source: Box<de::Error> },
    #[error("{}", {
        let title = format!("cannot decode settings key `{}`", source.path());
        match origin {
            Some(site) => site.excerpt(&title),
            None => title,
        }
    })]
    Decode { origin: Option<Origin>, source: Box<serde_path_to_error::Error<de::Error>> },
}

impl LoadError {
    pub(super) fn parse(document: &Document, mut source: de::Error) -> Self {
        source.set_input(None);
        Self::Parse { origin: document.at(source.span()), source: Box::new(source) }
    }
}

#[derive(Debug, thiserror::Error)]
pub enum WriteError {
    #[error("cannot encode settings for {}", path.display())]
    Encode { path: PathBuf, source: ser::Error },
    #[error("cannot write settings to {}", path.display())]
    File { path: PathBuf, source: io::Error },
}
