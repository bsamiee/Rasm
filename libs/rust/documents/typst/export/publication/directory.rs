use std::ffi::OsStr;
use std::io::{self, Write as _};
use std::path::Path;

use cap_fs_ext::{DirExt as _, FollowSymlinks, MetadataExt as _, OpenOptionsFollowExt as _};
use cap_std::fs::{Dir, Metadata, OpenOptions};
use cap_tempfile::TempFile;
use typst::syntax::VirtualPath;
use xxhash_rust::xxh3::{Xxh3Default, xxh3_128};

use super::{Commit, File, FileReceipt, Receipt, Retirement, Sink};

// --- [OPERATIONS] ----------------------------------------------------------------------

impl Sink for Dir {
    type File = FileReceipt;
    type Directory = (u64, u64);

    fn write(&self, File { path, bytes }: &File, previous: Option<&FileReceipt>, created: &mut dyn FnMut(VirtualPath, Self::Directory)) -> io::Result<Commit<FileReceipt>> {
        at_path(path, |parent, name| {
            let directory = directory(self, parent, Some(created))?;
            let digest = xxh3_128(bytes);
            let replace = || {
                let mut pending = TempFile::new(&directory)?;
                pending.write_all(bytes)?;
                let receipt = FileReceipt { identity: identity(&pending.as_file().metadata()?), digest };
                pending.replace(name).map(|()| Commit::Written(receipt))
            };
            match previous {
                Some(receipt) => match receipt.matches(&directory, name) {
                    Ok(true) if receipt.digest == digest => Ok(Commit::Reused(*receipt)),
                    Ok(false) => Err(io::ErrorKind::AlreadyExists.into()),
                    Err(source) if source.kind() != io::ErrorKind::NotFound => Err(source),
                    _ => replace(),
                },
                None => replace(),
            }
        })
    }

    fn retire(&self, path: &VirtualPath, receipt: &Receipt<FileReceipt, Self::Directory>) -> io::Result<Retirement> {
        match at_path(path, |parent, name| {
            let directory = directory(self, parent, None)?;
            match receipt {
                Receipt::File(receipt) if receipt.matches(&directory, name)? => directory.remove_file(name).map(|()| Retirement::Removed),
                Receipt::Directory(expected)
                    if {
                        let metadata = directory.symlink_metadata(name)?;
                        metadata.is_dir() && identity(&metadata) == *expected
                    } =>
                    directory.remove_dir(name).map(|()| Retirement::Removed),
                Receipt::File(_) | Receipt::Directory(_) => Ok(Retirement::Modified),
            }
        }) {
            Err(source) if matches!(source.kind(), io::ErrorKind::NotFound | io::ErrorKind::NotADirectory) => Ok(Retirement::Missing),
            outcome => outcome,
        }
    }
}

impl FileReceipt {
    fn matches(self, directory: &Dir, name: &OsStr) -> io::Result<bool> {
        let owns = |metadata: Metadata| metadata.is_file() && identity(&metadata) == self.identity;
        Ok(owns(directory.symlink_metadata(name)?) && {
            let mut file = directory.open_with(name, OpenOptions::new().read(true).follow(FollowSymlinks::No))?;
            let mut hash = Xxh3Default::new();
            owns(file.metadata()?) && io::copy(&mut file, &mut hash).map(|_| hash.digest128() == self.digest)? && owns(directory.symlink_metadata(name)?)
        })
    }
}

fn at_path<T>(path: &VirtualPath, operate: impl FnOnce(&Path, &OsStr) -> io::Result<T>) -> io::Result<T> {
    let target = path.realize(Path::new("")).map_err(io::Error::other)?;
    let (parent, name) = target.parent().zip(target.file_name()).ok_or(io::ErrorKind::InvalidInput)?;
    operate(parent, name)
}

fn directory(root: &Dir, path: &Path, mut created: Option<&mut dyn FnMut(VirtualPath, (u64, u64))>) -> io::Result<Dir> {
    path.ancestors().collect::<Vec<_>>().into_iter().rev().filter_map(|path| path.file_name().map(|name| (path, name))).try_fold(root.try_clone()?, |parent, (path, name)| {
        match parent.open_dir_nofollow(name) {
            Err(missing)
                if missing.kind() == io::ErrorKind::NotFound
                    && let Some(record) = created.as_deref_mut() =>
                match parent.create_dir(name) {
                    Ok(()) => {
                        let directory = parent.open_dir_nofollow(name)?;
                        record(VirtualPath::virtualize(Path::new(""), path).map_err(io::Error::other)?, identity(&directory.dir_metadata()?));
                        Ok(directory)
                    }
                    Err(source) if source.kind() == io::ErrorKind::AlreadyExists => parent.open_dir_nofollow(name),
                    Err(source) => Err(source),
                },
            result => result,
        }
    })
}

fn identity(metadata: &Metadata) -> (u64, u64) { (metadata.dev(), metadata.ino()) }
