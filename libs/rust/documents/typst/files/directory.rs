use core::iter;
use std::io;
use std::path::{Path, PathBuf, absolute};

use cap_std::ambient_authority;
use cap_std::fs::{Dir, DirEntry};
use ecow::eco_format;
use typst::foundations::Bytes;
use typst_kit::files::FsRoot;
use typst_library::diag::{FileError, FileResult};
use typst_syntax::VirtualPath;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
pub struct Root {
    pub mut(self) path: FsRoot,
    pub mut(self) directory: Dir,
}

impl Root {
    pub fn open(path: FsRoot) -> FileResult<Self> {
        let path = match path {
            root if root.path().is_absolute() => root,
            relative => FsRoot::new(absolute(relative.path()).map_err(|error| FileError::from_io(error, relative.path()))?),
        };
        let directory = Dir::open_ambient_dir(path.path(), ambient_authority()).map_err(|error| FileError::from_io(error, path.path()))?;
        Ok(Self { path, directory })
    }

    pub(super) fn subdirectory(&self, path: &VirtualPath) -> FileResult<Self> {
        let directory = self.at(path, |directory, relative| directory.open_dir(relative))?;
        Ok(Self { path: FsRoot::new(self.path.resolve(path)?), directory })
    }

    pub fn read(&self, path: &VirtualPath) -> FileResult<Bytes> { self.at(path, |directory, relative| directory.read(relative)).map(Bytes::new) }

    pub fn resolve(&self, path: &VirtualPath) -> FileResult<PathBuf> { self.at(path, |directory, relative| directory.canonicalize(relative)).map(|real| self.path.path().join(real)) }

    pub fn paths(&self) -> FileResult<impl Iterator<Item = FileResult<VirtualPath>> + '_> {
        let root = self.path.path();
        let inspect = move |parent: &Path, entry: io::Result<DirEntry>| -> FileResult<_> {
            let entry = entry.map_err(|error| FileError::from_io(error, &root.join(parent)))?;
            let path = parent.join(entry.file_name());
            let children = entry.file_type().and_then(|kind| kind.is_dir().then(|| entry.open_dir()?.entries()).transpose()).map_err(|error| FileError::from_io(error, &root.join(&path)))?;
            Ok((path, children))
        };
        let contents = self.directory.entries().map_err(|error| FileError::from_io(error, root))?;
        let mut directories = vec![(PathBuf::new(), contents)];
        Ok(iter::from_fn(move || {
            let (parent, entries) = directories.last_mut()?;
            Some(match entries.next().map(|entry| inspect(parent, entry)) {
                None => {
                    drop(directories.pop());
                    None
                }
                Some(Err(error)) => Some(Err(error)),
                Some(Ok((path, Some(children)))) => {
                    directories.push((path, children));
                    None
                }
                Some(Ok((path, None))) => Some(VirtualPath::virtualize(Path::new(""), &path).map_err(|error| FileError::Other(Some(eco_format!("{}: {error}", root.join(&path).display()))))),
            })
        })
        .flatten())
    }

    pub(super) fn at<T>(&self, path: &VirtualPath, operation: impl FnOnce(&Dir, &Path) -> io::Result<T>) -> FileResult<T> {
        let relative = path.realize(Path::new("."))?;
        operation(&self.directory, &relative).map_err(|error| match error.kind() {
            io::ErrorKind::IsADirectory => FileError::IsDirectory,
            _ => FileError::from_io(error, &self.path.path().join(relative)),
        })
    }
}
