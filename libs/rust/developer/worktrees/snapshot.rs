use std::io::{BufWriter, ErrorKind, Read as _, Write as _};
use std::path::Path;

use bstr::{BString, ByteSlice as _};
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
    pub mut(self) branch: Option<BString>,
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
    let read = |path: &Path| rasm_files::optional(fs_err::read(path)).map(Option::unwrap_or_default).map_err(GitError::io("reading Git exclusions"));
    Ok([global.map(|path| root.join(path)).as_deref().map(read).transpose()?.unwrap_or_default(), read(&repo.common_dir().join("info/exclude"))?])
}

fn capture_index(worktree: &Worktree, base: &Commit<'_>) -> Result<(ObjectId, Vec<u8>), GitError> {
    let repo = base.repo();
    let scratch = tempfile::tempdir_in(repo.git_dir()).map_err(GitError::io("creating a private Git index directory"))?;
    let index = scratch.path().join("index");
    copy_index(repo, &worktree.index, &index)?;
    let with_index = |args: &[&str]| run(git(worktree, &["--no-optional-locks", "-c", "core.splitIndex=false"]).env("GIT_INDEX_FILE", &index).args(args));
    let added = with_index(&["diff", "--cached", "--name-only", "--no-renames", "--diff-filter=A", "-z", &base.id.to_string(), "--"])?;
    with_index(&["add", "-A"])?;
    Ok((ObjectId::from_hex(with_index(&["write-tree"])?.trim())?, added))
}

fn copy_index(repo: &Repository, original: &Path, index: &Path) -> Result<(), GitError> {
    let copy_failed = |source| GitError::io("copying the Git index")(source);
    let source = rasm_files::optional(fs_err::File::open(original)).map_err(copy_failed)?;
    source
        .map(|mut source| {
            let modified = source.metadata().and_then(|info| info.modified()).map_err(copy_failed)?;
            let mut bytes = Vec::new();
            source.read_to_end(&mut bytes).map_err(copy_failed)?;
            let shared = {
                let (state, _) = gix_index::State::from_bytes(&bytes, modified.into(), repo.object_hash(), gix_index::decode::Options::default())?;
                state.link().map(|link| link.shared_index_checksum).filter(|id| !id.is_null())
            };
            fs_err::write(index, bytes).map_err(copy_failed)?;
            shared.map(|id| merge_shared_index(repo.git_dir(), original, index, id)).transpose()?;
            fs_err::OpenOptions::new().write(true).open(index).and_then(|file| file.set_modified(modified)).map_err(copy_failed)
        })
        .transpose()
        .map(drop)
}

fn merge_shared_index(git_dir: &Path, original: &Path, index: &Path, id: ObjectId) -> Result<(), GitError> {
    let name = format!("sharedindex.{id}");
    let shared = index.with_file_name(&name);
    let copy = |path| fs_err::copy(path, &shared);
    copy(git_dir.join(&name))
        .or_else(|source| match source.kind() {
            ErrorKind::NotFound => copy(original.with_file_name(name)),
            _ => Err(source),
        })
        .map_err(GitError::io("copying the shared Git index"))?;
    let merged = gix_index::File::at(index, id.kind(), false, gix_index::decode::Options::default())?;
    let mut output = BufWriter::new(fs_err::File::create(index).map_err(GitError::io("replacing the private split index"))?);
    merged.write_to(&mut output, gix_index::write::Options::default())?;
    output.flush().map_err(GitError::io("writing the merged private index"))
}

fn record(worktree: &Worktree, base: &Commit<'_>, namespace: &str, tree: ObjectId) -> Result<ObjectId, GitError> {
    let email = format!("{namespace}@localhost");
    let author = SignatureRef { name: namespace.into(), email: email.as_str().into(), time: base.committer()?.time };
    let commit = base.repo().new_commit_as(author, author, format!("{namespace} snapshot\n"), tree, [base.id])?.id;
    run(&mut git(worktree, &["update-ref", "--no-deref", &format!("refs/worktree/{namespace}/wip"), &commit.to_string()])).map(|_| commit)
}
