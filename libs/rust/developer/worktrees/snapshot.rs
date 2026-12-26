use std::io::{self, BufWriter, Write as _};
use std::path::Path;

use bstr::ByteSlice as _;
use gix::config::tree::Core;
use gix::{Commit, Repository};
use gix_actor::SignatureRef;
use gix_hash::ObjectId;
use gix_path::env;

use crate::command::{git, run};
use crate::{GitError, Worktree};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
pub struct Snapshot<'tree> {
    pub mut(self) worktree: &'tree Worktree,
    pub mut(self) head: ObjectId,
    pub mut(self) branch: Option<String>,
    pub mut(self) tree: ObjectId,
    pub mut(self) commit: ObjectId,
    added: Vec<u8>,
    excludes: [Vec<u8>; 2],
}

impl<'tree> Snapshot<'tree> {
    pub fn capture(worktree: &'tree Worktree, namespace: &str, revision: Option<ObjectId>) -> Result<Self, GitError> {
        let repo = worktree.repo.to_thread_local();
        let live = revision.is_none();
        let _lock = live.then(|| worktree.lock(namespace)).transpose()?;
        let (head, branch) = revision.map_or_else(|| worktree.head(), |head| Ok((head, None)))?;
        let base = repo.find_commit(head)?;
        let committed_tree = base.tree_id()?.detach();
        let (tree, added) = live.then(|| capture_index(worktree, &base)).transpose()?.unwrap_or((committed_tree, Vec::new()));
        let excludes = live.then(|| exclusions(&repo, &worktree.root)).transpose()?.unwrap_or_default();
        let commit = (tree != committed_tree).then(|| record(worktree, &base, namespace, tree)).transpose()?.unwrap_or(head);
        Ok(Self { worktree, head, branch, tree, commit, added, excludes })
    }

    pub fn staged_additions(&self) -> impl Iterator<Item = &[u8]> { self.added.split(|&byte| byte == 0).filter(|path| !path.is_empty()) }

    pub fn excludes(&self) -> impl Iterator<Item = &[u8]> {
        self.excludes.iter().flat_map(|bytes| bytes.strip_prefix(b"\xEF\xBB\xBF").unwrap_or(bytes).lines()).filter(|line| !line.is_empty() && !line.starts_with(b"#"))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn exclusions(repo: &Repository, root: &Path) -> Result<[Vec<u8>; 2], GitError> {
    let global = repo.config_snapshot().trusted_path(Core::EXCLUDES_FILE)?.or_else(|| env::xdg_config("ignore", &mut |key| env::var(key).filter(|path| !path.is_empty())));
    let read = |path: &Path| rasm_files::read_optional(path).map(Option::unwrap_or_default).map_err(GitError::io("reading Git exclusions"));
    Ok([global.map(|path| root.join(path)).as_deref().map(read).transpose()?.unwrap_or_default(), read(&repo.common_dir().join("info/exclude"))?])
}

fn capture_index(worktree: &Worktree, base: &Commit<'_>) -> Result<(ObjectId, Vec<u8>), GitError> {
    let repo = base.repo();
    let scratch = tempfile::tempdir_in(repo.git_dir()).map_err(GitError::io("creating a private Git index directory"))?;
    let index = scratch.path().join("index");
    let file = fs_err::File::create(&index).map_err(GitError::io("creating the private Git index"))?;
    let mut target = BufWriter::new(&file);
    let modified = match gix_index::File::at_or_default(&worktree.index, repo.object_hash(), false, gix_index::decode::Options::default()) {
        Ok(source) => {
            source.write_to(&mut target, gix_index::write::Options::default())?;
            source.timestamp().into()
        }
        Err(error) => {
            error.downcast_any_ref::<gix_index::file::init::OpenError>().is_some_and(|err| err.source.kind() == io::ErrorKind::NotFound).ok_or(error)?;
            let mut source = fs_err::File::open(&worktree.index).map_err(GitError::io("opening the alternate Git index"))?;
            io::copy(&mut source, &mut target).and_then(|_| source.metadata()?.modified()).map_err(GitError::io("copying the alternate Git index"))?
        }
    };
    target.flush().and_then(|()| file.set_modified(modified)).map_err(GitError::io("writing the private Git index"))?;
    let with_index = |args: &[&str]| run(git(worktree, &["--no-optional-locks", "-c", "core.splitIndex=false"]).env("GIT_INDEX_FILE", &index).args(args));
    let added = with_index(&["diff", "--name-only", "--no-renames", "--diff-filter=A", "-z", &base.id.to_string(), "--"])?;
    with_index(&["add", "-A"])?;
    Ok((ObjectId::from_hex(with_index(&["write-tree"])?.trim())?, added))
}

fn record(worktree: &Worktree, base: &Commit<'_>, namespace: &str, tree: ObjectId) -> Result<ObjectId, GitError> {
    let email = format!("{namespace}@localhost");
    let author = SignatureRef { name: namespace.into(), email: email.as_str().into(), time: base.committer()?.time };
    let commit = base.repo().new_commit_as(author, author, format!("{namespace} snapshot\n"), tree, [base.id])?.id;
    run(&mut git(worktree, &["update-ref", "--no-deref", &format!("refs/worktree/{namespace}/wip"), &commit.to_string()])).map(|_| commit)
}
