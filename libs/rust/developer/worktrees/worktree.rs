use core::iter;
use std::fs::File;
use std::path::{Path, PathBuf};

use bstr::{BString, ByteSlice as _};
use gix::ThreadSafeRepository;
use gix::config::tree::User;
use gix::remote::Direction;
use gix_config::Source;
use gix_hash::ObjectId;
use gix_ref::Category;
use gix_url::Url;
use itertools::Itertools as _;

use crate::GitError;
use crate::command::{attempt, git, run, text};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Worktree {
    pub mut(self) root: PathBuf,
    pub(super) index: PathBuf,
    pub(super) repo: ThreadSafeRepository,
}

impl Worktree {
    pub fn discover(directory: &Path) -> Result<Option<Self>, GitError> {
        match gix::discover_with_environment_overrides(directory) {
            Err(error) => error.is_not_found().then_some(None).ok_or(GitError::Repository(error)),
            Ok(mut repo) => {
                repo.make_paths_absolute()?;
                let root = repo.workdir().map(fs_err::canonicalize).transpose().map_err(GitError::io("resolving the Git worktree"))?;
                Ok(root.map(|root| Self { root, index: repo.index_path(), repo: repo.into_sync() }))
            }
        }
    }

    pub fn head(&self) -> Result<(ObjectId, Option<String>), GitError> {
        let bytes = run(&mut git(self, &["rev-parse", "HEAD^{commit}", "--symbolic-full-name", "HEAD"])).map_err(|error| match error {
            GitError::Rejected { stderr, .. } => GitError::NoCommit { root: self.root.clone(), stderr },
            error => error,
        })?;
        let mut lines = bytes.lines();
        let head = ObjectId::from_hex(lines.next().unwrap_or_default())?;
        Ok((head, lines.next().and_then(|name| name.strip_prefix(Category::LocalBranch.prefix().as_bytes())).map(text)))
    }

    pub fn resolve(&self, revision: &str) -> Result<Option<ObjectId>, GitError> {
        let result = attempt(run(&mut git(self, &["rev-parse", "-q", "--verify", "--end-of-options", &format!("{revision}^{{commit}}")])))?;
        Ok(result.continue_value().map(|id| ObjectId::from_hex(id.trim())).transpose()?)
    }

    pub fn blob(&self, commit: ObjectId, path: &Path) -> Result<Option<Vec<u8>>, GitError> {
        let repo = self.repo.to_thread_local();
        let entry = repo.find_commit(commit)?.tree()?.lookup_entry_by_path(path)?;
        Ok(entry.map(|entry| repo.find_blob(entry.object_id()).map(|mut blob| blob.take_data())).transpose()?)
    }

    #[must_use]
    pub fn identity(&self) -> [Option<String>; 2] {
        let repo = self.repo.to_thread_local();
        let config = repo.config_snapshot();
        [User::NAME, User::EMAIL].map(|key| config.plumbing().string_filter(key, |meta| meta.source <= Source::Worktree).map(|value| text(&value)).filter(|value| !value.is_empty()))
    }

    pub fn remote_url(&self, remote: &str) -> Result<Option<Url>, GitError> {
        let repo = self.repo.to_thread_local();
        Ok(repo.try_find_remote(remote).transpose()?.and_then(|remote| remote.url(Direction::Fetch).cloned()))
    }

    pub fn default_branch(&self, remote: &str, fallbacks: &[&str]) -> Result<Option<(ObjectId, BString)>, GitError> { self.remote_refs(remote, fallbacks, false).map(|(branch, _)| branch) }

    pub(super) fn remote_refs(&self, remote: &str, fallbacks: &[&str], include_tags: bool) -> Result<(Option<(ObjectId, BString)>, Vec<(ObjectId, BString)>), GitError> {
        let names = iter::chain(["HEAD"], fallbacks.iter().copied()).map(|branch| format!("{}{remote}/{branch}", Category::RemoteBranch.prefix())).collect_vec();
        let tag_prefix = Category::Tag.prefix();
        let output = run(git(self, &["for-each-ref", "--format=%(objectname) %(refname) %(symref)", "--"]).args(&names).args(include_tags.then(|| tag_prefix.to_string())))?;
        let rows = output.lines().filter_map(|line| line.splitn(3, |&byte| byte == b' ').collect_array::<3>());
        let decode = |id, name: &[u8]| ObjectId::from_hex(id).map(|id| (id, BString::from(name)));
        let find = |name: &String| rows.clone().find(|[_, branch, _]| *branch == name.as_bytes());
        let symbolic = names.first().and_then(find).filter(|[_, _, target]| !target.is_empty()).map(|[id, _, target]| decode(id, target));
        let fallback = || names.iter().skip(1).find_map(find).map(|[id, name, _]| decode(id, name));
        let branch = symbolic.or_else(fallback).transpose()?;
        let tags = rows.filter(|[_, name, _]| name.starts_with(tag_prefix.as_bytes())).map(|[id, name, _]| decode(id, name)).collect::<Result<_, _>>()?;
        Ok((branch, tags))
    }

    pub fn has_commit(&self, id: ObjectId) -> Result<bool, GitError> { Ok(self.repo.to_thread_local().try_find_header(id)?.is_some_and(|header| header.kind().is_commit())) }

    pub fn is_ancestor(&self, ancestor: ObjectId, descendant: ObjectId) -> Result<bool, GitError> { Ok(self.repo.to_thread_local().is_ancestor(ancestor, descendant)?) }

    pub fn ahead(&self, tip: ObjectId, base: ObjectId) -> Result<usize, GitError> { Ok(self.repo.to_thread_local().ahead_behind_counts(tip, base)?.ahead) }

    pub fn tracked_matches(&self, commit: ObjectId) -> Result<bool, GitError> {
        Ok(attempt(run(&mut git(self, &["--no-optional-locks", "diff", "--quiet", "--end-of-options", &commit.to_string(), "--"])))?.is_continue())
    }

    pub fn changes(&self, from: Option<ObjectId>, to: ObjectId, pathspecs: Option<&[String]>) -> Result<TreeChanges, GitError> {
        let from = from.unwrap_or_else(|| to.kind().empty_tree());
        match pathspecs {
            Some([]) => Ok(TreeChanges::default()),
            paths => run(git(self, &["diff-tree", "-r", "-z", "--raw", "--no-renames", "--end-of-options", &from.to_string(), &to.to_string(), "--"]).args(paths.unwrap_or_default())).map(TreeChanges),
        }
    }

    pub(super) fn lock(&self, namespace: &str) -> Result<File, GitError> {
        let path = self.repo.git_dir().join(format!("{namespace}-sync.lock"));
        rasm_files::lock(&path).map_err(GitError::io(format!("locking {}", path.display())))
    }
}

#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct TreeChanges(Vec<u8>);

impl TreeChanges {
    #[must_use]
    pub fn bytes(&self) -> &[u8] { &self.0 }

    pub fn paths(&self) -> impl Iterator<Item = &[u8]> { self.0.split(|&byte| byte == 0).skip(1).step_by(2) }
}
