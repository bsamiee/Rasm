use core::cmp::Reverse;
use core::convert::Infallible;
use core::iter;
use std::ffi::OsStr;
use std::io::{self, Write as _};
use std::path::Path;
use std::sync::nonpoison::Mutex;

use cap_fs_ext::{DirExt as _, FollowSymlinks, MetadataExt as _, OpenOptionsFollowExt as _};
use cap_std::fs::{Dir, Metadata, OpenOptions};
use cap_tempfile::TempFile;
use indexmap::IndexMap;
use indexmap::map::Entry;
use itertools::Itertools as _;
use rayon::iter::{Either, ParallelIterator as _};
use rustc_hash::{FxBuildHasher, FxHashSet};
use serde::{Deserialize, Serialize};
use typst::foundations::Bytes;
use typst::syntax::VirtualPath;
use typst_bundle::VirtualFs;
use xxhash_rust::xxh3::{Xxh3Default, xxh3_128};

use crate::TypstError;

use super::{File, Plan};

// --- [TYPES] ---------------------------------------------------------------------------

pub trait Sink: Sync {
    type File: Send + Sync;
    type Directory: Send + Sync;

    const HIERARCHICAL: bool = true;

    fn write(
        &self, path: &VirtualPath, bytes: Bytes, previous: Option<&Self::File>,
        created: &mut dyn FnMut(VirtualPath, Self::Directory),
    ) -> io::Result<Commit<Self::File>>;
    fn retire(&self, path: &VirtualPath, receipt: &Receipt<Self::File, Self::Directory>) -> io::Result<Retirement>;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum Receipt<F, D> {
    File(F),
    Directory(D),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Commit<F> {
    Written(F),
    Reused(F),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Retirement {
    Removed,
    Missing,
    Modified,
}

pub struct Publication<S: Sink> {
    pub mut(self) sink: S,
    owned: IndexMap<VirtualPath, (Receipt<S::File, S::Directory>, Option<u128>), FxBuildHasher>,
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

struct Write<F, D> {
    created: Vec<(VirtualPath, D)>,
    output: Result<(VirtualPath, Commit<F>, u128), TypstError>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

impl<S: Sink> Publication<S> {
    #[must_use]
    pub fn new(sink: S) -> Self { Self::resume(sink, []) }

    #[must_use]
    pub fn resume(sink: S, receipts: impl IntoIterator<Item = (VirtualPath, Receipt<S::File, S::Directory>)>) -> Self {
        Self { sink, owned: receipts.into_iter().map(|(path, receipt)| (path, (receipt, None))).collect() }
    }

    pub fn receipts(&self) -> impl ExactSizeIterator<Item = (&VirtualPath, &Receipt<S::File, S::Directory>)> {
        self.owned.iter().map(|(path, (receipt, _))| (path, receipt))
    }

    pub fn invalidate(&mut self, path: &VirtualPath) {
        self.owned.get_mut(path).into_iter().for_each(|(_, fingerprint)| *fingerprint = None);
    }

    pub fn retire(&mut self, path: &VirtualPath) -> Result<Option<Retirement>, TypstError> {
        self.owned.get(path).map(|(receipt, _)| self.retire_receipt(path, receipt)).transpose()
            .inspect(|retired| retired.iter().for_each(|_| drop(self.owned.shift_remove(path))))
    }

    #[must_use]
    pub fn publish(&mut self, plan: &Plan<'_>) -> Report { self.apply(plan, true) }

    #[must_use]
    pub fn update(&mut self, plan: &Plan<'_>) -> Report { self.apply(plan, false) }

    fn apply(&mut self, plan: &Plan<'_>, reconcile: bool) -> Report {
        let mut report = Report::default();
        let mut directories = FxHashSet::default();
        let conflicts = S::HIERARCHICAL.then(|| {
            plan.entries.keys().flat_map(|path| {
                parents(path).map(move |parent| (path, parent))
            }).flat_map(|(path, parent)| {
                match plan.entries.contains_key(&parent) {
                    true => Some([path.clone(), parent]),
                    false => {
                        directories.insert(parent);
                        None
                    }
                }.into_iter().flatten()
            }).collect::<FxHashSet<_>>()
        });
        let (direct, pending): (Vec<_>, Vec<_>) = plan.entries()
            .filter_map(|entry| {
                let fingerprint = match conflicts.as_ref() {
                    Some(_) if entry.path.is_root() => Err(write_error(entry.path, io::ErrorKind::InvalidInput.into())),
                    Some(conflicts) if conflicts.contains(entry.path) => Err(write_error(entry.path, io::ErrorKind::AlreadyExists.into())),
                    _ => entry.fingerprint(),
                };
                match fingerprint {
                    Ok(fingerprint) if self.owned.get(entry.path).and_then(|(_, previous)| *previous) == Some(fingerprint) => None,
                    result => Some(result.map(|fingerprint| (entry, fingerprint))),
                }
            })
            .partition_map(|entry| match entry {
                Ok((entry, fingerprint)) => match (reconcile && S::HIERARCHICAL).then(|| self.blocker(entry.path)).flatten() {
                    Some(blocker) => Either::Right((entry, fingerprint, blocker)),
                    None => Either::Left(self.write(entry.render(), fingerprint)),
                },
                Err(error) => Either::Left(Write { created: Vec::new(), output: Err(error) }),
            });
        direct.into_iter().for_each(|outcome| self.record(outcome, &mut report));

        let collapses = pending.iter().filter_map(|(entry, _, blocker)| (entry.path == blocker).then_some(entry.path)).collect::<FxHashSet<_>>();
        let mut descendants = match collapses.is_empty() {
            true => Default::default(),
            false => self.owned.keys().filter_map(|path| {
                parents(path).find(|parent| collapses.contains(parent)).map(|parent| (parent, path.clone()))
            }).into_group_map(),
        };
        let order = !pending.is_empty() && !report.written.is_empty();
        pending.into_iter().for_each(|(entry, fingerprint, blocker)| {
            let file = entry.render().and_then(|file| {
                let mut children = descendants.remove(&blocker).unwrap_or_default();
                children.sort_by_key(|path| Reverse(depth(path)));
                self.retire_blockers(children.iter().chain([&blocker]), &blocker == entry.path, &mut report).map(|()| file)
            });
            self.record(self.write(file, fingerprint), &mut report);
        });
        order.then(|| report.written.sort_by_key(|path| plan.entries.get_index_of(path)));
        (reconcile && report.errors.is_empty() && self.owned.len() > plan.entries.len()).then(|| self.prune(plan, &directories, &mut report));
        report
    }

    fn blocker(&self, path: &VirtualPath) -> Option<VirtualPath> {
        match self.owned.get(path) {
            Some((Receipt::Directory(_), _)) => Some(path.clone()),
            _ => parents(path).find(|parent| matches!(self.owned.get(parent), Some((Receipt::File(_), _)))),
        }
    }

    fn retire_blockers<'path>(
        &mut self, mut paths: impl Iterator<Item = &'path VirtualPath>, collapse: bool, report: &mut Report,
    ) -> Result<(), TypstError> {
        paths.try_for_each(|path| {
            let receipt = self.owned.get(path).filter(|(receipt, _)| collapse || matches!(receipt, Receipt::File(_)));
            let outcome = receipt.map(|(receipt, _)| self.retire_receipt(path, receipt)).transpose()?;
            match outcome {
                Some(Retirement::Modified) => Err(TypstError::Remove { path: path.clone(), source: io::ErrorKind::AlreadyExists.into() }),
                Some(state) => {
                    self.owned.swap_remove(path);
                    report.retired.push((path.clone(), state));
                    Ok(())
                }
                None => Ok(()),
            }
        })
    }

    fn write(&self, file: Result<File, TypstError>, fingerprint: u128) -> Write<S::File, S::Directory> {
        let mut created = Vec::new();
        let output = file.and_then(|File { path, bytes }| {
            let record = &mut |path, identity| created.push((path, identity));
            match self.owned.get(&path) {
                Some((Receipt::File(receipt), _)) => self.sink.write(&path, bytes, Some(receipt), record),
                Some((Receipt::Directory(_), _)) => Err(io::ErrorKind::AlreadyExists.into()),
                None => self.sink.write(&path, bytes, None, record),
            }
                .map_err(|source| write_error(&path, source))
                .map(|receipt| (path, receipt, fingerprint))
        });
        Write { created, output }
    }

    fn record(&mut self, Write { created, output }: Write<S::File, S::Directory>, report: &mut Report) {
        self.owned.extend(created.into_iter().map(|(path, identity)| (path, (Receipt::Directory(identity), None))));
        match output {
            Ok((path, commit, fingerprint)) => {
                let receipt = match commit {
                    Commit::Written(receipt) => {
                        report.written.push(path.clone());
                        receipt
                    }
                    Commit::Reused(receipt) => receipt,
                };
                self.owned.insert(path, (Receipt::File(receipt), Some(fingerprint)));
            }
            Err(error) => report.errors.push(error),
        }
    }

    fn prune(&mut self, plan: &Plan<'_>, directories: &FxHashSet<VirtualPath>, report: &mut Report) {
        let mut stale = self.owned.iter().filter_map(|(path, (receipt, _))| match receipt {
            Receipt::File(_) => (!plan.entries.contains_key(path)).then_some((path, receipt)),
            Receipt::Directory(_) => (!directories.contains(path)).then_some((path, receipt)),
        }).collect::<Vec<_>>();
        stale.sort_by_key(|(path, _)| Reverse(depth(path)));
        let retired = stale.into_iter().filter_map(|(path, receipt)| match self.retire_receipt(path, receipt) {
            Ok(state) => Some((path.clone(), state)),
            Err(TypstError::Remove { source, .. }) if source.kind() == io::ErrorKind::DirectoryNotEmpty => None,
            Err(error) => {
                report.errors.push(error);
                None
            }
        }).collect::<Vec<_>>();
        let removed = retired.iter().map(|(path, _)| path).collect::<FxHashSet<_>>();
        self.owned.retain(|path, _| !removed.contains(path));
        report.retired.extend(retired);
    }

    fn retire_receipt(&self, path: &VirtualPath, receipt: &Receipt<S::File, S::Directory>) -> Result<Retirement, TypstError> {
        self.sink.retire(path, receipt).map_err(|source| TypstError::Remove { path: path.clone(), source })
    }
}

impl<S: Sink> core::fmt::Debug for Publication<S> {
    fn fmt(&self, formatter: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        formatter.debug_struct("Publication").field("paths", &self.owned.keys()).finish_non_exhaustive()
    }
}

fn parents(path: &VirtualPath) -> impl Iterator<Item = VirtualPath> { iter::successors(path.parent(), VirtualPath::parent).take_while(|path| !path.is_root()) }

fn depth(path: &VirtualPath) -> usize { path.get_without_slash().matches('/').count() }

fn write_error(path: &VirtualPath, source: io::Error) -> TypstError { TypstError::Write { path: path.clone(), source } }

// --- [DIRECTORIES] ---------------------------------------------------------------------

impl Sink for Dir {
    type File = FileReceipt;
    type Directory = (u64, u64);

    fn write(
        &self, path: &VirtualPath, bytes: Bytes, previous: Option<&FileReceipt>,
        created: &mut dyn FnMut(VirtualPath, Self::Directory),
    ) -> io::Result<Commit<FileReceipt>> {
        at_path(path, |parent, name| {
            let directory = directory(self, parent, Some(created))?;
            let digest = xxh3_128(&bytes);
            let replace = || {
                let mut pending = TempFile::new(&directory)?;
                pending.write_all(&bytes)?;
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
                Receipt::Directory(expected) if {
                    let metadata = directory.symlink_metadata(name)?;
                    metadata.is_dir() && identity(&metadata) == *expected
                } => directory.remove_dir(name).map(|()| Retirement::Removed),
                _ => Ok(Retirement::Modified),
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

fn directory(root: &Dir, path: &Path, mut created: Option<&mut dyn FnMut(VirtualPath, (u64, u64))>) -> io::Result<Dir> {
    path.ancestors().collect::<Vec<_>>().into_iter().rev().filter_map(|path| path.file_name().map(|name| (path, name)))
        .try_fold(root.try_clone()?, |parent, (path, name)| {
            match parent.open_dir_nofollow(name) {
                Err(source) if source.kind() == io::ErrorKind::NotFound && let Some(record) = created.as_deref_mut() => {
                    let made = match parent.create_dir(name) {
                        Ok(()) => Ok(true),
                        Err(source) if source.kind() == io::ErrorKind::AlreadyExists => Ok(false),
                        Err(source) => Err(source),
                    }?;
                    let directory = parent.open_dir_nofollow(name)?;
                    made.then(|| Ok::<_, io::Error>((VirtualPath::virtualize(Path::new(""), path).map_err(io::Error::other)?, identity(&directory.dir_metadata()?))))
                        .transpose()?.into_iter().for_each(|(path, identity)| record(path, identity));
                    Ok(directory)
                }
                result => result,
            }
        })
}

fn at_path<T>(path: &VirtualPath, operate: impl FnOnce(&Path, &OsStr) -> io::Result<T>) -> io::Result<T> {
    let target = path.realize(Path::new("")).map_err(io::Error::other)?;
    let (parent, name) = target.parent().zip(target.file_name()).ok_or(io::ErrorKind::InvalidInput)?;
    operate(parent, name)
}

fn identity(metadata: &Metadata) -> (u64, u64) { (metadata.dev(), metadata.ino()) }

// --- [MEMORY] --------------------------------------------------------------------------

impl Sink for Mutex<VirtualFs> {
    type File = Bytes;
    type Directory = Infallible;

    const HIERARCHICAL: bool = false;

    fn write(&self, path: &VirtualPath, bytes: Bytes, previous: Option<&Bytes>, _: &mut dyn FnMut(VirtualPath, Infallible)) -> io::Result<Commit<Bytes>> {
        match self.lock().entry(path.clone()) {
            Entry::Occupied(entry) if previous.is_some_and(|prior| prior.as_slice() != entry.get().as_slice()) => Err(io::ErrorKind::AlreadyExists.into()),
            Entry::Occupied(entry) if previous.is_some() && entry.get().as_slice() == bytes.as_slice() => Ok(Commit::Reused(bytes)),
            entry => {
                entry.insert_entry(bytes.clone());
                Ok(Commit::Written(bytes))
            }
        }
    }

    fn retire(&self, path: &VirtualPath, receipt: &Receipt<Bytes, Infallible>) -> io::Result<Retirement> {
        let receipt = match receipt {
            Receipt::File(receipt) => receipt,
            Receipt::Directory(never) => match *never {},
        };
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
