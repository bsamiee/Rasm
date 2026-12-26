use std::io;
use std::path::Path;

use bstr::ByteSlice as _;
use gix::Commit;
use gix::config::tree::Core;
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
        match revision {
            Some(head) => Ok(Self { worktree, head, branch: None, tree: repo.find_commit(head)?.tree_id()?.detach(), commit: head, added: Vec::new(), excludes: [Vec::new(), Vec::new()] }),
            None => {
                let _lock = worktree.lock(namespace)?;
                let (head, branch) = worktree.head()?;
                let base = repo.find_commit(head)?;
                let (tree, added) = capture_index(worktree, head)?;
                let mut configured = |key: &str| env::var(key).filter(|path| !path.is_empty());
                let global = repo.config_snapshot().trusted_path(Core::EXCLUDES_FILE)?.or_else(|| env::xdg_config("ignore", &mut configured));
                let read = |path: &Path| rasm_files::read_optional(path).map(Option::unwrap_or_default).map_err(GitError::io("reading Git exclusions"));
                let excludes = [global.map(|path| worktree.root.join(path)).as_deref().map(read).transpose()?.unwrap_or_default(), read(&repo.common_dir().join("info/exclude"))?];
                let commit = (tree != base.tree_id()?.detach()).then(|| record(worktree, &base, namespace, tree)).transpose()?.unwrap_or(head);
                Ok(Self { worktree, head, branch, tree, commit, added, excludes })
            }
        }
    }

    pub fn added(&self) -> impl Iterator<Item = &[u8]> { self.added.split(|&byte| byte == 0).filter(|path| !path.is_empty()) }

    pub fn excludes(&self) -> impl Iterator<Item = &[u8]> {
        self.excludes.iter().flat_map(|bytes| bytes.strip_prefix(b"\xEF\xBB\xBF").unwrap_or(bytes).lines()).filter(|line| !line.is_empty() && !line.starts_with(b"#"))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn capture_index(worktree: &Worktree, head: ObjectId) -> Result<(ObjectId, Vec<u8>), GitError> {
    let scratch = tempfile::tempdir_in(worktree.repo.git_dir()).map_err(GitError::io("creating a private Git index directory"))?;
    let index = scratch.path().join("index");
    let copy = |source: fs_err::File| {
        let target = fs_err::File::create(&index)?;
        io::copy(&mut source.file(), &mut target.file())?;
        target.set_modified(source.metadata()?.modified()?)
    };
    fs_err::File::open(&worktree.index).map_or_else(|error| (error.kind() == io::ErrorKind::NotFound).ok_or(error), copy).map_err(GitError::io("copying the Git index"))?;
    let with_index = |args: &[&str]| run(git(worktree, &["--no-optional-locks", "-c", "core.splitIndex=false"]).env("GIT_INDEX_FILE", &index).args(args));
    let added = with_index(&["diff", "--name-only", "--no-renames", "--diff-filter=A", "-z", &head.to_string(), "--"])?;
    with_index(&["add", "-A"])?;
    Ok((ObjectId::from_hex(with_index(&["write-tree"])?.trim())?, added))
}

fn record(worktree: &Worktree, base: &Commit<'_>, namespace: &str, tree: ObjectId) -> Result<ObjectId, GitError> {
    let email = format!("{namespace}@localhost");
    let author = SignatureRef { name: namespace.into(), email: email.as_str().into(), time: base.committer()?.time };
    let commit = base.repo().new_commit_as(author, author, format!("{namespace} snapshot\n"), tree, [base.id])?.id;
    run(&mut git(worktree, &["update-ref", "--no-deref", &format!("refs/worktree/{namespace}/wip"), &commit.to_string()])).map(|_| commit)
}
