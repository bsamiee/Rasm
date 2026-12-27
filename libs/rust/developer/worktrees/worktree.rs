use core::iter;
use std::fs::File;
use std::path::{Path, PathBuf};

use bstr::{BStr, BString, ByteSlice as _};
use gix::config::tree::User;
use gix::remote::Direction;
use gix::{Repository, ThreadSafeRepository};
use gix_config::Source;
use gix_hash::ObjectId;
use gix_ref::{Category, FullName, Reference, Target};
use gix_url::Url;
use itertools::Itertools as _;

use crate::GitError;
use crate::command::{attempt, git, run, text};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Worktree {
    pub mut(self) root: PathBuf,
    pub(super) index: PathBuf,
    pub mut(self) repo: ThreadSafeRepository,
}

impl Worktree {
    pub fn discover(directory: &Path) -> Result<Option<Self>, GitError> {
        gix::discover_with_environment_overrides(directory).map_or_else(|error| error.is_not_found().then_some(None).ok_or(GitError::Repository(error)), Self::open)
    }

    pub fn open(mut repo: Repository) -> Result<Option<Self>, GitError> {
        repo.make_paths_absolute()?;
        let root = repo.workdir().map(fs_err::canonicalize).transpose().map_err(GitError::io("resolving the Git worktree"))?;
        Ok(root.map(|root| Self { root, index: repo.index_path(), repo: repo.into_sync() }))
    }

    pub fn head(&self) -> Result<(ObjectId, Option<BString>), GitError> {
        let repo = self.repo.to_thread_local();
        let (id, name) = match repo.head() {
            Ok(head) => {
                let name = head.referent_name().map(|name| name.as_bstr().to_owned());
                (head.try_into_peeled_id()?.map(gix::Id::detach), name)
            }
            Err(_) => (self.resolve("HEAD")?, attempt(run(&mut git(self, &["symbolic-ref", "-q", "HEAD"])))?.continue_value().map(|name| BString::from(name.strip_suffix(b"\n").unwrap_or(&name)))),
        };
        let branch = name.as_ref().and_then(|name| name.strip_prefix(Category::LocalBranch.prefix().as_bytes())).map(BString::from);
        Ok((id.ok_or_else(|| GitError::NoCommit(self.root.clone()))?, branch))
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

    pub fn remote(&self, name: Option<&BStr>) -> Result<Option<Remote>, GitError> {
        let repo = self.repo.to_thread_local();
        name.map(ToOwned::to_owned)
            .or_else(|| repo.remote_default_name(Direction::Fetch))
            .map(|name| {
                let found = repo.try_find_remote_without_url_rewrite(name.as_bstr()).ok_or_else(|| gix_error::message!("no configured Git remote named {name:?}").not_found_error())??;
                Ok(Remote { name, url: found.url(Direction::Fetch).cloned() })
            })
            .transpose()
    }

    pub fn default_branch_tip(&self, remote: &Remote, fallbacks: &[&str]) -> Result<Option<ObjectId>, GitError> { self.remote_refs(Some(remote), fallbacks, &[]).map(|(tip, _)| tip) }

    pub(super) fn remote_refs(&self, remote: Option<&Remote>, fallbacks: &[&str], additional: &[Category<'_>]) -> Result<(Option<ObjectId>, Vec<Reference>), GitError> {
        let names = remote
            .into_iter()
            .flat_map(|remote| {
                let prefix = [Category::RemoteBranch.prefix().as_bytes(), remote.name.as_bytes(), b"/"].concat();
                iter::chain(["HEAD"], fallbacks.iter().copied()).map(move |branch| BString::from([prefix.as_slice(), branch.as_bytes()].concat()))
            })
            .collect_vec();
        let prefixes = additional.iter().map(Category::prefix).collect_vec();
        let patterns = names.iter().map(|name| name.as_bstr()).chain(prefixes.iter().copied()).map(|pattern| gix_path::from_byte_slice(pattern)).collect::<Result<Vec<_>, _>>()?;
        let list = || run(git(self, &["for-each-ref", "--format=%(objectname) %(refname) %(symref)", "--"]).args(&patterns));
        let output = (!patterns.is_empty()).then(list).transpose()?.unwrap_or_default();
        let rows = output.lines().filter_map(|line| line.splitn(3, |&byte| byte == b' ').collect_array::<3>());
        let find = |name: &BString| rows.clone().find(|[_, reference, _]| *reference == name.as_bytes());
        let symbolic = names.first().and_then(find).filter(|[_, _, target]| named_target(target).is_some());
        let head = symbolic.or_else(|| names.iter().skip(1).find_map(find));
        let default_tip = head.map(|[id, _, _]| ObjectId::from_hex(id)).transpose()?;
        let extras = rows.filter(|[_, name, _]| prefixes.iter().any(|prefix| name.starts_with(prefix.as_bytes())));
        let references = iter::chain(head, extras)
            .flat_map(|row @ [id, _, target]| iter::chain([row], named_target(target).map(|name| [id, name, &[]])))
            .unique_by(|[_, name, _]| *name)
            .map(|[id, name, target]| {
                let reference = |value: &[u8]| FullName::try_from(value.as_bstr()).map_err(gix_error::Error::from_error);
                let target = match named_target(target) {
                    Some(symbol) => Target::Symbolic(reference(symbol)?),
                    None => Target::Object(ObjectId::from_hex(id)?),
                };
                Ok::<_, GitError>(Reference { name: reference(name)?, target, peeled: None })
            })
            .collect::<Result<_, _>>()?;
        Ok((default_tip, references))
    }

    pub fn has_commit(&self, id: ObjectId) -> Result<bool, GitError> { Ok(self.repo.to_thread_local().try_find_header(id)?.is_some_and(|header| header.kind().is_commit())) }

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

#[derive(Debug)]
pub struct Remote {
    pub mut(self) name: BString,
    pub mut(self) url: Option<Url>,
}

#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct TreeChanges(Vec<u8>);

impl TreeChanges {
    #[must_use]
    pub fn bytes(&self) -> &[u8] { &self.0 }

    pub fn paths(&self) -> impl Iterator<Item = &[u8]> { self.0.split(|&byte| byte == 0).skip(1).step_by(2) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn named_target(name: &[u8]) -> Option<&[u8]> { name.starts_with(b"refs/").then_some(name) }
