use std::ffi::OsStr;
use std::io;
#[cfg(unix)]
use std::os::unix::fs::MetadataExt as _;
use std::path::{Path, PathBuf};
#[cfg(feature = "identity")]
use std::sync::Arc;

#[cfg(feature = "identity")]
use file_id::FileId;
#[cfg(feature = "identity")]
use jiff::Timestamp;

// --- [TYPES] ---------------------------------------------------------------------------

#[cfg(feature = "identity")]
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
pub struct Binary {
    pub path: PathBuf,
    pub id: FileId,
    pub modified: Timestamp,
}

#[cfg(feature = "identity")]
impl Binary {
    pub fn identify(path: PathBuf) -> io::Result<Self> {
        let metadata = fs_err::metadata(&path)?;
        let modified = Timestamp::try_from(metadata.modified()?).map_err(io::Error::other)?;
        let id = cfg_select! {
            unix => FileId::new_inode(metadata.dev(), metadata.ino()),
            windows => file_id::get_file_id(&path)?,
        };
        Ok(Self { path, id, modified })
    }

    pub async fn read(path: PathBuf) -> io::Result<Self> { crate::blocking(move || Self::identify(path)).await.map_err(io::Error::other)? }

    pub async fn resolve(program: PathBuf, search: Option<Arc<OsStr>>, directory: Arc<Path>) -> Result<Self, ResolveError> {
        crate::blocking(move || {
            let path = which::which_in(&program, search, directory).map_err(|source| ResolveError::Missing { program, source })?;
            Self::identify(path).map_err(ResolveError::from)
        })
        .await
        .map_err(io::Error::other)?
    }
}

#[cfg(feature = "identity")]
#[derive(Debug, thiserror::Error)]
pub enum ResolveError {
    #[error("cannot find {} on PATH", program.display())]
    Missing { program: PathBuf, source: which::Error },
    #[error(transparent)]
    Io(#[from] io::Error),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[cfg(unix)]
pub fn paths_excluding<'search>(search: &'search OsStr, directory: &'search Path, name: &'search OsStr, executable: &Path) -> io::Result<impl Iterator<Item = PathBuf> + use<'search>> {
    let own = fs_err::metadata(executable)?;
    let identity = (own.dev(), own.ino());
    Ok(std::env::split_paths(search).filter(move |folder| !fs_err::metadata(directory.join(folder).join(name)).is_ok_and(|found| (found.dev(), found.ino()) == identity)))
}
