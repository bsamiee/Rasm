use core::fmt;
use std::ffi::OsStr;
use std::io::{self, Write as _};
use std::path::Path;
use std::sync::nonpoison::Mutex;

use cap_fs_ext::{FollowSymlinks, MetadataExt as _, OpenOptionsFollowExt as _};
use cap_std::fs::{Dir, Metadata, OpenOptions};
use cap_tempfile::TempFile;
use indexmap::IndexMap;
use indexmap::map::Entry;
use rayon::iter::{Either, IntoParallelIterator, IntoParallelRefIterator as _, ParallelIterator as _};
use rustc_hash::{FxBuildHasher, FxHashSet};
use serde::{Deserialize, Serialize};
use typst::foundations::Bytes;
use typst::syntax::VirtualPath;
use typst_bundle::VirtualFs;
use validated::Validated;
use xxhash_rust::xxh3::{Xxh3Default, xxh3_128};

use crate::TypstError;

use super::{File, Plan};

// --- [TYPES] ---------------------------------------------------------------------------

pub trait Sink: Sync {
    type Receipt: Send + Sync;

    fn write(&self, path: &VirtualPath, bytes: Bytes) -> io::Result<Self::Receipt>;
    fn retire(&self, path: &VirtualPath, receipt: &Self::Receipt) -> io::Result<Retirement>;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Retirement {
    Removed,
    Missing,
    Modified,
}

pub struct Publication<S: Sink> {
    pub mut(self) sink: S,
    files: IndexMap<VirtualPath, (Option<u128>, S::Receipt), FxBuildHasher>,
}

#[derive(Debug, Default)]
pub struct Report {
    pub written: Vec<VirtualPath>,
    pub retired: Vec<(VirtualPath, Retirement)>,
    pub errors: Vec<TypstError>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct FileReceipt {
    identity: (u64, u64),
    digest: u128,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

impl<S: Sink> Publication<S> {
    #[must_use]
    pub fn new(sink: S) -> Self { Self::resume(sink, []) }

    #[must_use]
    pub fn resume(sink: S, receipts: impl IntoIterator<Item = (VirtualPath, S::Receipt)>) -> Self {
        Self { sink, files: receipts.into_iter().map(|(path, receipt)| (path, (None, receipt))).collect() }
    }

    pub fn receipts(&self) -> impl ExactSizeIterator<Item = (&VirtualPath, &S::Receipt)> { self.files.iter().map(|(path, (_, receipt))| (path, receipt)) }

    pub fn invalidate(&mut self, path: &VirtualPath) {
        self.files.get_mut(path).into_iter().for_each(|(fingerprint, _)| *fingerprint = None);
    }

    pub fn retire(&mut self, path: &VirtualPath) -> Result<Option<Retirement>, TypstError> {
        let Some((index, path, (_, receipt))) = self.files.get_full(path) else { return Ok(None) };
        retire_file(&self.sink, path, receipt).inspect(|_| drop(self.files.shift_remove_index(index))).map(Some)
    }

    #[must_use]
    pub fn publish(&mut self, plan: &Plan<'_>) -> Report {
        let report = self.update(plan);
        match report.errors.as_slice() {
            [] if self.files.len() > plan.entries.len() => {
                let planned = plan.entries.iter().map(|entry| &entry.path).collect::<FxHashSet<_>>();
                let (errors, retired): (Vec<_>, Vec<_>) = self.files.par_iter()
                    .filter_map(|(path, (_, receipt))| {
                        (!planned.contains(path)).then(|| retire_file(&self.sink, path, receipt).map(|state| (path.clone(), state)))
                    })
                    .partition_map(Either::from);
                let removed = retired.iter().map(|(path, _)| path).collect::<FxHashSet<_>>();
                self.files.retain(|path, _| !removed.contains(path));
                Report { retired, errors, ..report }
            }
            _ => report,
        }
    }

    #[must_use]
    pub fn update(&mut self, plan: &Plan<'_>) -> Report {
        let (errors, completed): (Vec<_>, Vec<_>) = plan
            .entries
            .par_iter()
            .filter_map(|entry| {
                let fingerprint = entry.fingerprint();
                let published = self.files.get(&entry.path).and_then(|(fingerprint, _)| *fingerprint);
                (published != Some(fingerprint)).then(|| {
                    write_file(&self.sink, entry.render()?).map(|(path, receipt)| (path, (Some(fingerprint), receipt)))
                })
            })
            .partition_map(Either::from);
        let written = completed
            .into_iter()
            .map(|(path, receipt)| {
                self.files.insert(path.clone(), receipt);
                path
            })
            .collect();

        Report { written, errors, ..Report::default() }
    }
}

impl<S: Sink> fmt::Debug for Publication<S> {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result { formatter.debug_struct("Publication").field("paths", &self.files.keys()).finish_non_exhaustive() }
}

#[must_use]
pub fn write<I: IntoParallelIterator<Item = Result<File, TypstError>>>(sink: &impl Sink, files: I) -> Validated<(), TypstError> {
    files.into_par_iter().map(|file| write_file(sink, file?).map(drop)).collect()
}

fn write_file<S: Sink>(sink: &S, File { path, bytes }: File) -> Result<(VirtualPath, S::Receipt), TypstError> {
    match sink.write(&path, bytes) {
        Ok(receipt) => Ok((path, receipt)),
        Err(source) => Err(TypstError::Write { path, source }),
    }
}

fn retire_file<S: Sink>(sink: &S, path: &VirtualPath, receipt: &S::Receipt) -> Result<Retirement, TypstError> {
    sink.retire(path, receipt).map_err(|source| TypstError::Remove { path: path.clone(), source })
}

// --- [DIRECTORIES] ---------------------------------------------------------------------

impl Sink for Dir {
    type Receipt = FileReceipt;

    fn write(&self, path: &VirtualPath, bytes: Bytes) -> io::Result<Self::Receipt> {
        at_path(path, |parent, name| {
            self.create_dir_all(parent)?;
            let directory = self.open_dir(parent)?;
            let mut pending = TempFile::new(&directory)?;
            pending.write_all(&bytes)?;
            let receipt = FileReceipt { identity: file_identity(&pending.as_file().metadata()?), digest: xxh3_128(&bytes) };
            pending.replace(name).map(|()| receipt)
        })
    }

    fn retire(&self, path: &VirtualPath, receipt: &Self::Receipt) -> io::Result<Retirement> {
        match at_path(path, |parent, name| {
            let directory = self.open_dir(parent)?;
            let owns = |metadata: Metadata| metadata.is_file() && file_identity(&metadata) == receipt.identity;
            let true = owns(directory.symlink_metadata(name)?) else { return Ok(Retirement::Modified) };
            let mut file = directory.open_with(name, OpenOptions::new().read(true).follow(FollowSymlinks::No))?;
            let mut hash = Xxh3Default::new();
            let unchanged = owns(file.metadata()?)
                && io::copy(&mut file, &mut hash).map(|_| hash.digest128() == receipt.digest)?
                && owns(directory.symlink_metadata(name)?);
            match unchanged {
                true => directory.remove_file(name).map(|()| Retirement::Removed),
                false => Ok(Retirement::Modified),
            }
        }) {
            Err(source) if matches!(source.kind(), io::ErrorKind::NotFound | io::ErrorKind::NotADirectory) => Ok(Retirement::Missing),
            outcome => outcome,
        }
    }
}

fn at_path<T>(path: &VirtualPath, operate: impl FnOnce(&Path, &OsStr) -> io::Result<T>) -> io::Result<T> {
    let target = path.realize(Path::new(".")).map_err(io::Error::other)?;
    let (parent, name) = target.parent().zip(target.file_name()).ok_or(io::ErrorKind::InvalidInput)?;
    operate(parent, name)
}

fn file_identity(metadata: &Metadata) -> (u64, u64) { (metadata.dev(), metadata.ino()) }

// --- [MEMORY] --------------------------------------------------------------------------

impl Sink for Mutex<VirtualFs> {
    type Receipt = Bytes;

    fn write(&self, path: &VirtualPath, bytes: Bytes) -> io::Result<Self::Receipt> {
        self.lock().insert(path.clone(), bytes.clone());
        Ok(bytes)
    }

    fn retire(&self, path: &VirtualPath, receipt: &Self::Receipt) -> io::Result<Retirement> {
        Ok(match self.lock().entry(path.clone()) {
            Entry::Occupied(entry) if entry.get().as_slice() == receipt.as_slice() => {
                entry.swap_remove();
                Retirement::Removed
            }
            Entry::Occupied(_) => Retirement::Modified,
            Entry::Vacant(_) => Retirement::Missing,
        })
    }
}
