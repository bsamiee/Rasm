use core::cmp::Reverse;
use core::iter;
use std::io;

use indexmap::IndexMap;
use itertools::Itertools as _;
use rayon::iter::{Either, ParallelIterator as _};
use rustc_hash::{FxBuildHasher, FxHashSet};
use serde::{Deserialize, Serialize};
use typst::syntax::VirtualPath;

use super::{File, Operation, Plan};
use crate::TypstError;

// --- [MODULES] -------------------------------------------------------------------------

mod directory;
mod memory;

// --- [TYPES] ---------------------------------------------------------------------------

pub trait Sink: Sync {
    type File: Send + Sync;
    type Directory: Send + Sync;

    const HIERARCHICAL: bool = true;

    fn write(&self, file: &File, previous: Option<&Self::File>, created: &mut dyn FnMut(VirtualPath, Self::Directory)) -> io::Result<Commit<Self::File>>;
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

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct FileReceipt {
    identity: (u64, u64),
    digest: u128,
}

#[derive(Debug, Default)]
pub struct Report {
    pub written: Vec<VirtualPath>,
    pub retired: Vec<(VirtualPath, Retirement)>,
    pub errors: Vec<TypstError>,
}

struct Write<F, D> {
    created: Vec<(VirtualPath, D)>,
    output: Result<(VirtualPath, Commit<F>, u128), TypstError>,
}

pub struct Publication<S: Sink> {
    pub mut(self) sink: S,
    owned: IndexMap<VirtualPath, (Receipt<S::File, S::Directory>, Option<u128>), FxBuildHasher>,
}

impl<S: Sink> Publication<S> {
    #[must_use]
    pub fn new(sink: S) -> Self { Self::resume(sink, []) }

    #[must_use]
    pub fn resume(sink: S, receipts: impl IntoIterator<Item = (VirtualPath, Receipt<S::File, S::Directory>)>) -> Self {
        Self { sink, owned: receipts.into_iter().map(|(path, receipt)| (path, (receipt, None))).collect() }
    }

    // --- [RECEIPTS]

    pub fn receipts(&self) -> impl ExactSizeIterator<Item = (&VirtualPath, &Receipt<S::File, S::Directory>)> { self.owned.iter().map(|(path, (receipt, _))| (path, receipt)) }

    pub fn invalidate(&mut self, path: &VirtualPath) {
        match self.owned.get_mut(path) {
            Some((Receipt::File(_), fingerprint)) => *fingerprint = None,
            _ if S::HIERARCHICAL => self.owned.iter_mut().filter(|(child, _)| path.is_root() || parents(child).any(|parent| parent == *path)).for_each(|(_, (_, fingerprint))| *fingerprint = None),
            Some((Receipt::Directory(_), _)) | None => {}
        }
    }

    // --- [PUBLICATION]

    #[must_use]
    pub fn publish(&mut self, plan: &Plan<'_>) -> Report { self.apply(plan, true) }

    #[must_use]
    pub fn update(&mut self, plan: &Plan<'_>) -> Report { self.apply(plan, false) }

    fn apply(&mut self, plan: &Plan<'_>, reconcile: bool) -> Report {
        let mut report = Report::default();
        let mut directories = FxHashSet::default();
        let mut conflicts = FxHashSet::<&VirtualPath>::default();
        plan.entries.keys().filter(|_| S::HIERARCHICAL).for_each(|path| {
            parents(path).for_each(|parent| match plan.entries.get_key_value(&parent) {
                Some((other, _)) => conflicts.extend([path, other]),
                None => {
                    directories.insert(parent);
                }
            });
        });
        let obstruction = |path: &VirtualPath| match self.owned.get(path) {
            Some((Receipt::Directory(_), _)) => Some(path.clone()),
            Some((Receipt::File(_), _)) | None => parents(path).find(|parent| matches!(self.owned.get(parent), Some((Receipt::File(_), _)))),
        };
        let (direct, pending): (Vec<_>, Vec<_>) = plan
            .entries()
            .filter_map(|entry| {
                let result = match entry.path {
                    path if S::HIERARCHICAL && path.is_root() => Err(write_error(entry.path, io::ErrorKind::InvalidInput.into())),
                    path if conflicts.contains(path) => Err(write_error(entry.path, io::ErrorKind::AlreadyExists.into())),
                    _ => entry.fingerprint(),
                };
                match result {
                    Ok(fingerprint) if self.owned.get(entry.path).and_then(|(_, previous)| *previous) == Some(fingerprint) => None,
                    pending => Some(pending.map(|fingerprint| (entry, fingerprint))),
                }
            })
            .partition_map(|candidate| {
                let blocker = match &candidate {
                    Ok((entry, _)) if S::HIERARCHICAL => obstruction(entry.path),
                    _ => None,
                };
                match (candidate, blocker) {
                    (Ok((entry, fingerprint)), Some(path)) if reconcile => Either::Right((entry, fingerprint, path)),
                    (Ok((entry, _)), Some(_)) => Either::Left(self.write(Err(write_error(entry.path, io::ErrorKind::AlreadyExists.into())))),
                    (result, _) => Either::Left(self.write(result.and_then(|(entry, fingerprint)| Ok((entry.render()?, fingerprint))))),
                }
            });
        direct.into_iter().for_each(|outcome| self.record(outcome, &mut report));

        let collapses = pending.iter().filter_map(|(entry, _, blocker)| (entry.path == blocker).then_some(entry.path)).collect::<FxHashSet<_>>();
        let mut descendants = (!collapses.is_empty())
            .then_some(self.owned.keys())
            .into_iter()
            .flatten()
            .filter_map(|path| parents(path).find(|parent| collapses.contains(parent)).map(|parent| (parent, path.clone())))
            .into_group_map();
        let order = !pending.is_empty() && !report.written.is_empty();
        pending.into_iter().for_each(|(entry, fingerprint, blocker)| {
            let file = entry.render().and_then(|file| {
                let mut children = descendants.remove(&blocker).unwrap_or_default();
                children.sort_by_cached_key(|path| Reverse(depth(path)));
                self.retire_blockers(iter::chain(&children, [&blocker]), &blocker == entry.path, &mut report).map(|()| file)
            });
            self.record(self.write(file.map(|file| (file, fingerprint))), &mut report);
        });
        order.then(|| report.written.sort_by_key(|path| plan.entries.get_index_of(path)));
        (reconcile && report.errors.is_empty() && self.owned.len() > plan.entries.len()).then(|| self.prune(plan, &directories, &mut report));
        report
    }

    fn write(&self, file: Result<(File, u128), TypstError>) -> Write<S::File, S::Directory> {
        let mut created = Vec::new();
        let output = file.and_then(|(file, fingerprint)| {
            let record = &mut |path, identity| created.push((path, identity));
            let previous = self.owned.get(&file.path).and_then(|(receipt, _)| match receipt {
                Receipt::File(receipt) => Some(receipt),
                Receipt::Directory(_) => None,
            });
            self.sink.write(&file, previous, record).map_err(|source| write_error(&file.path, source)).map(|receipt| (file.path, receipt, fingerprint))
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
            Err(error) => report.errors.push(match error {
                TypstError::Publish { operation, path, source } => {
                    self.owned.get_mut(&path).into_iter().for_each(|(_, fingerprint)| *fingerprint = None);
                    TypstError::Publish { operation, path, source }
                }
                other => other,
            }),
        }
    }

    // --- [RETIREMENT]

    pub fn retire(&mut self, path: &VirtualPath) -> Result<Option<Retirement>, TypstError> {
        self.owned.get(path).map(|(receipt, _)| self.retire_receipt(path, receipt)).transpose().inspect(|retired| retired.iter().for_each(|_| drop(self.owned.shift_remove(path))))
    }

    fn retire_blockers<'path>(&mut self, mut paths: impl Iterator<Item = &'path VirtualPath>, collapse: bool, report: &mut Report) -> Result<(), TypstError> {
        paths.try_for_each(|path| {
            let receipt = self.owned.get(path).filter(|(receipt, _)| collapse || matches!(receipt, Receipt::File(_)));
            let outcome = receipt.map(|(receipt, _)| self.retire_receipt(path, receipt)).transpose()?;
            match outcome {
                Some(Retirement::Modified) => Err(TypstError::Publish { operation: Operation::Remove, path: path.clone(), source: io::ErrorKind::AlreadyExists.into() }),
                Some(state @ (Retirement::Removed | Retirement::Missing)) => {
                    self.owned.swap_remove(path);
                    report.retired.push((path.clone(), state));
                    Ok(())
                }
                None => Ok(()),
            }
        })
    }

    fn prune(&mut self, plan: &Plan<'_>, directories: &FxHashSet<VirtualPath>, report: &mut Report) {
        let mut stale = self
            .owned
            .iter()
            .filter_map(|(path, (receipt, _))| match receipt {
                Receipt::File(_) => (!plan.entries.contains_key(path)).then_some((path, receipt)),
                Receipt::Directory(_) => (!directories.contains(path)).then_some((path, receipt)),
            })
            .collect::<Vec<_>>();
        stale.sort_by_cached_key(|(path, _)| Reverse(depth(path)));
        let retired = stale
            .into_iter()
            .filter_map(|(path, receipt)| match self.sink.retire(path, receipt) {
                Ok(outcome) => Some((path.clone(), outcome)),
                Err(source) if source.kind() == io::ErrorKind::DirectoryNotEmpty => None,
                Err(source) => {
                    report.errors.push(TypstError::Publish { operation: Operation::Remove, path: path.clone(), source });
                    None
                }
            })
            .collect::<Vec<_>>();
        let removed = retired.iter().map(|(path, _)| path).collect::<FxHashSet<_>>();
        self.owned.retain(|path, _| !removed.contains(path));
        report.retired.extend(retired);
    }

    fn retire_receipt(&self, path: &VirtualPath, receipt: &Receipt<S::File, S::Directory>) -> Result<Retirement, TypstError> {
        self.sink.retire(path, receipt).map_err(|source| TypstError::Publish { operation: Operation::Remove, path: path.clone(), source })
    }
}

impl<S: Sink> core::fmt::Debug for Publication<S> {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result { f.debug_struct("Publication").field("paths", &self.owned.keys()).finish_non_exhaustive() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn parents(path: &VirtualPath) -> impl Iterator<Item = VirtualPath> { iter::successors(path.parent(), VirtualPath::parent).take_while(|path| !path.is_root()) }

fn depth(path: &VirtualPath) -> usize { path.get_without_slash().matches('/').count() }

fn write_error(path: &VirtualPath, source: io::Error) -> TypstError { TypstError::Publish { operation: Operation::Write, path: path.clone(), source } }
