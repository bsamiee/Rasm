use core::ops::Range;
use std::io::{self, Write as _};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use annotate_snippets::{AnnotationKind, Element, Level, Renderer, Snippet};
use rasm_files::{Publication, optional, write_atomic};
use serde_core::de::DeserializeOwned;
use serde_core::{Deserialize, Serialize};
use toml::de::{DeTable, Deserializer};

use crate::errors::DocumentError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Debug)]
pub struct Document {
    pub path: PathBuf,
    pub text: Arc<str>,
}

impl Document {
    pub fn read(path: PathBuf) -> io::Result<Self> { fs_err::read_to_string(&path).map(|text| Self { path, text: text.into() }) }

    pub fn read_optional(path: &Path) -> io::Result<Option<Self>> { optional(Self::read(path.to_owned())) }

    pub fn from_bytes(path: PathBuf, bytes: Vec<u8>) -> io::Result<Self> {
        let text = String::from_utf8(bytes).map_err(|error| io::Error::new(io::ErrorKind::InvalidData, error))?;
        Ok(Self { path, text: text.into() })
    }

    pub fn load<T>(path: &Path) -> Result<Option<T>, DocumentError>
    where T: DeserializeOwned {
        Self::read_optional(path)?.map(|document| document.decode()).transpose()
    }

    pub fn load_or_create<T>(path: &Path, initial: impl FnOnce() -> T) -> Result<T, DocumentError>
    where T: DeserializeOwned + Serialize {
        Self::load(path)?.map_or_else(
            || {
                let value = initial();
                Self::write(path, Publication::Create, &value).map(|()| value).or_else(|error| match &error {
                    DocumentError::Write { source, .. } if source.kind() == io::ErrorKind::AlreadyExists => Self::read(path.to_owned())?.decode(),
                    DocumentError::File(_) | DocumentError::Write { .. } | DocumentError::Encode { .. } | DocumentError::Parse { .. } | DocumentError::Decode { .. } => Err(error),
                })
            },
            Ok,
        )
    }

    #[cfg(feature = "async")]
    pub async fn read_async(path: PathBuf) -> io::Result<Self> { fs_err::tokio::read_to_string(&path).await.map(|text| Self { path, text: text.into() }) }

    pub fn decode<'text, T>(&'text self) -> Result<T, DocumentError>
    where T: Deserialize<'text> {
        let table = DeTable::parse(&self.text).map_err(|source| DocumentError::parse(self, source))?;
        serde_path_to_error::deserialize(Deserializer::from(table)).map_err(|source| DocumentError::Decode { origin: Some(self.at(source.inner().span())), source: Box::new(source) })
    }

    pub fn write(path: &Path, publication: Publication, value: &impl Serialize) -> Result<(), DocumentError> {
        let text = toml::to_string(value).map_err(|source| DocumentError::Encode { path: path.to_owned(), source })?;
        write_atomic(path, publication, |file| file.write_all(text.as_bytes())).map_err(|source| DocumentError::Write { path: path.to_owned(), source })
    }

    pub(super) fn at(&self, span: Option<Range<usize>>) -> Origin { Origin { document: self.clone(), span } }
}

#[derive(Debug)]
pub struct Origin {
    pub document: Document,
    pub span: Option<Range<usize>>,
}

impl Origin {
    #[must_use]
    pub fn excerpt(&self, title: &str) -> String {
        let path = self.document.path.display().to_string();
        let text = &*self.document.text;
        Renderer::plain().render(&[Level::ERROR.no_name().primary_title(title).element(match &self.span {
            Some(span) if span.start <= span.end && span.end <= text.len() =>
                Element::from(Snippet::source(text).path(&*path).annotation(AnnotationKind::Primary.span(text.floor_char_boundary(span.start)..text.ceil_char_boundary(span.end)))),
            Some(_) | None => Element::from(annotate_snippets::Origin::path(&*path)),
        })])
    }
}
