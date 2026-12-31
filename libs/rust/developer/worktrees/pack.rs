use core::iter;
use std::collections::BTreeSet;

use gix_hash::{ObjectId, oid};
use gix_ref::{Category, Reference};
use itertools::Itertools as _;
use tempfile::NamedTempFile;

use crate::command::pipe;
use crate::{GitError, Remote, Snapshot, Worktree};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, PartialOrd, Ord, serde::Deserialize, serde::Serialize, strum::Display)]
#[serde(rename_all = "lowercase")]
#[strum(serialize_all = "lowercase")]
pub enum History {
    #[default]
    Head,
    Full,
}

#[derive(Debug)]
pub struct Pack<'tree> {
    worktree: &'tree Worktree,
    head: ObjectId,
    history: History,

    pub mut(self) tips: Vec<ObjectId>,
    pub mut(self) references: Vec<Reference>,
    pub mut(self) shallow: Vec<ObjectId>,
}

impl<'tree> Pack<'tree> {
    pub fn new(snapshot: &Snapshot<'tree>, history: History, remote: Option<&Remote>, fallbacks: &[&str], include: &[Category<'_>]) -> Result<Self, GitError> {
        let worktree = snapshot.worktree;
        let ((default_tip, references), boundary) = match history {
            History::Head => ((None, Vec::new()), None),
            History::Full => (worktree.remote_refs(remote, fallbacks, include)?, worktree.repo.to_thread_local().shallow_commits()?),
        };
        let shallow = boundary.iter().flat_map(|ids| ids.iter().copied()).collect();
        let tips = iter::chain([snapshot.commit, snapshot.head], default_tip).unique().collect();
        Ok(Self { worktree, head: snapshot.head, history, tips, references, shallow })
    }

    pub fn write(&self, known: Option<(History, &[ObjectId])>, include_refs: bool) -> Result<Option<NamedTempFile>, GitError> {
        let held: BTreeSet<_> = known.filter(|&(mode, _)| mode >= self.history).into_iter().flat_map(|(_, ids)| ids.iter().copied()).collect();
        let refs = (include_refs || held.is_empty()).then_some(&self.references).into_iter().flatten().filter_map(|reference| reference.target.try_id().map(oid::to_owned));
        let wanted: BTreeSet<_> = self.tips.iter().copied().chain(refs).collect();
        (!wanted.is_subset(&held)).then(|| self.thin_pack(&wanted, &held)).transpose()
    }

    fn thin_pack(&self, wanted: &BTreeSet<ObjectId>, held: &BTreeSet<ObjectId>) -> Result<NamedTempFile, GitError> {
        let worktree = self.worktree;
        let repo = worktree.repo.to_thread_local();
        let shallow = self.history == History::Head;
        let present: BTreeSet<_> = held
            .iter()
            .copied()
            .filter(|id| id.kind() == repo.object_hash())
            .map(|id| repo.try_find_header(id).map(|header| header.filter(|header| !shallow || header.kind().is_commit()).map(|_| id)))
            .process_results(|ids| ids.flatten().collect())?;
        let boundary = shallow.then(|| iter::once(&self.head).chain(&present)).into_iter().flatten().map(|id| ("--shallow ", id));
        let revs = boundary
            .chain(wanted.difference(&present).map(|id| ("", id)))
            .chain(present.iter().map(|id| ("^", id)))
            .format_with("", |(prefix, id), write| write(&format_args!("{prefix}{id}\n")))
            .to_string();
        let file = NamedTempFile::with_suffix_in(".pack", worktree.repo.git_dir()).map_err(GitError::io("writing the pack"))?;
        let stdout = file.reopen().map_err(GitError::io("opening the pack"))?;
        pipe(&mut worktree.git(&["pack-objects", "--stdout", "--revs", "--thin", "--shallow", "--delta-base-offset", "-q"]), revs.as_bytes(), stdout.into()).map(|_| file)
    }
}
