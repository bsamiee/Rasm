use std::fs::File;
use std::io;
use std::path::Path;

use tempfile::NamedTempFile;

use super::access::create_parent;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Publication {
    Create,
    Replace,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn write_atomic(path: &Path, publication: Publication, write: impl FnOnce(&mut File) -> io::Result<()>) -> io::Result<()> {
    let mut pending = NamedTempFile::new_in(create_parent(path)?)?;
    write(pending.as_file_mut())?;
    match publication {
        Publication::Create => pending.persist_noclobber(path),
        Publication::Replace => pending.persist(path),
    }
    .map(drop)
    .map_err(io::Error::from)
}
