use std::fs::File;
use std::io::{self, Write as _};
use std::path::Path;

use tempfile::NamedTempFile;

use crate::create_parent;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Publication {
    Create,
    Replace,
}

impl Publication {
    pub fn write(self, path: &Path, bytes: &[u8]) -> io::Result<()> { self.write_with(path, |file| file.write_all(bytes)) }

    pub fn write_with<T>(self, path: &Path, write: impl FnOnce(&mut File) -> io::Result<T>) -> io::Result<T> {
        let mut pending = NamedTempFile::new_in(create_parent(path)?)?;
        let value = write(pending.as_file_mut())?;
        match self {
            Self::Create => pending.persist_noclobber(path),
            Self::Replace => pending.persist(path),
        }
        .map(|_| value)
        .map_err(io::Error::from)
    }
}
