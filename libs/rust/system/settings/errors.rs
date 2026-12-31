use std::io;
use std::path::PathBuf;

use toml::{de, ser};

use crate::document::{Document, Origin};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum DocumentError {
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

    #[error("cannot encode settings for {}", path.display())]
    Encode { path: PathBuf, source: ser::Error },
    #[error("cannot write settings to {}", path.display())]
    Write { path: PathBuf, source: io::Error },
}

impl DocumentError {
    pub(super) fn parse(document: &Document, mut source: de::Error) -> Self {
        source.set_input(None);
        Self::Parse { origin: document.at(source.span()), source: Box::new(source) }
    }

    #[must_use]
    pub fn io_kind(&self) -> Option<io::ErrorKind> {
        match self {
            Self::File(source) | Self::Write { source, .. } => Some(source.kind()),
            Self::Parse { .. } | Self::Decode { .. } | Self::Encode { .. } => None,
        }
    }
}

impl From<DocumentError> for sysexits::ExitCode {
    fn from(value: DocumentError) -> Self { value.io_kind().map_or(Self::Config, Self::from) }
}
