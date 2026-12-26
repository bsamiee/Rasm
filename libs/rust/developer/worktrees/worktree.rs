use std::env;
use std::ffi::{OsStr, OsString};
use std::fs::File;
use std::path::{Path, PathBuf};

use bstr::ByteSlice as _;
use itertools::Itertools as _;

use crate::GitError;
use crate::command::{capture, git, query, run, text};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Worktree {
    pub mut(self) root: PathBuf,
    pub mut(self) head: String,
    pub mut(self) branch: Option<String>,
    pub(crate) git_dir: PathBuf,
    pub(crate) index: PathBuf,
    pub(crate) exclude: PathBuf,
}

impl Worktree {
    pub fn read(directory: &Path) -> Result<Self, GitError> {
        let args = ["rev-parse", "--path-format=absolute", "--show-toplevel", "--git-dir", "--git-path", "index", "--git-path", "info/exclude", "HEAD^{commit}", "--symbolic-full-name", "HEAD"];
        let output = capture(&mut git(directory, &args))?;
        match (output.status.success(), output.stdout.lines().collect_vec().as_slice()) {
            (true, &[root, git_dir, index, exclude, head, name]) => {
                let [root, git_dir, index, exclude] = [root, git_dir, index, exclude].map(|path| path.to_path_lossy().into_owned());
                Ok(Self { root, head: text(head), branch: name.strip_prefix(b"refs/heads/").map(text), git_dir, index, exclude })
            }
            (_, [root, _, ..]) => Err(GitError::NoCommit { root: root.to_path_lossy().into_owned(), stderr: text(&output.stderr) }),
            _ => Err(GitError::NoWorktree(directory.to_owned())),
        }
    }

    #[must_use]
    pub fn at_commit(self, head: String) -> Self { Self { head, branch: None, ..self } }

    pub(super) fn lock(&self, namespace: &str) -> Result<File, GitError> {
        let path = self.git_dir.join(format!("{namespace}-sync.lock"));
        rasm_files::lock(&path).map_err(GitError::io(format!("locking {}", path.display())))
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Reference<'list> {
    pub object: &'list str,
    pub name: &'list [u8],
    pub symbolic: Option<&'list [u8]>,
}

#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct References(Vec<u8>);

impl References {
    pub fn read(root: &Path, prefixes: impl IntoIterator<Item = impl AsRef<OsStr>>) -> Result<Self, GitError> {
        run(git(root, &["for-each-ref", "--format=%(objectname) %(refname) %(symref)", "--"]).args(prefixes)).map(Self)
    }

    pub fn remote(root: &Path, remote: &str, tags: bool) -> Result<Self, GitError> { Self::read(root, core::iter::once(format!("refs/remotes/{remote}")).chain(tags.then(|| "refs/tags".to_owned()))) }

    pub fn entries(&self) -> impl Iterator<Item = Reference<'_>> + Clone {
        self.0.lines().filter_map(|line| {
            let [object, name, symbolic] = line.splitn(3, |&byte| byte == b' ').collect_array()?;
            match str::from_utf8(object) {
                Ok(object) => Some(Reference { object, name, symbolic: (!symbolic.is_empty()).then_some(symbolic) }),
                Err(core::str::Utf8Error { .. }) => None,
            }
        })
    }

    pub fn tags(&self) -> impl Iterator<Item = Reference<'_>> + Clone { self.entries().filter(|entry| entry.name.starts_with(b"refs/tags/")) }

    #[must_use]
    pub fn default_branch(&self, remote: &str, fallbacks: &[&str]) -> Option<Reference<'_>> {
        let find = |branch: &str| {
            let name = format!("refs/remotes/{remote}/{branch}");
            self.entries().find(|entry| entry.name == name.as_bytes())
        };
        find("HEAD").and_then(|head| Some(Reference { name: head.symbolic?, symbolic: None, ..head })).or_else(|| fallbacks.iter().find_map(|branch| find(branch)))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn root(directory: &Path) -> Result<Option<PathBuf>, GitError> {
    let output = capture(&mut git(directory, &["rev-parse", "--show-toplevel"]))?;
    Ok(output.status.success().then(|| output.stdout.strip_suffix(b"\n").unwrap_or(&output.stdout).to_path_lossy().into_owned()))
}

pub fn blob(root: &Path, revision: &str, path: &Path) -> Result<Option<Vec<u8>>, GitError> {
    let object = [OsStr::new(revision), OsStr::new(":"), path.as_os_str()].into_iter().collect::<OsString>();
    match run(git(root, &["cat-file", "--", "blob"]).arg(object)) {
        Ok(content) => Ok(Some(content)),
        Err(GitError::Rejected { .. }) if run(git(root, &["--literal-pathspecs", "ls-tree", "-z", revision, "--"]).arg(path))?.is_empty() => Ok(None),
        Err(failure) => Err(failure),
    }
}

pub fn remote_url(root: &Path, remote: &str) -> Result<Option<String>, GitError> { query(root, &["remote", "get-url", "--", remote]) }

pub fn identity(root: &Path) -> Result<[Option<String>; 2], GitError> {
    let mut config = git(root, &["config", "get", "--null", "--all", "--show-names", "--regexp", r"^user\.(name|email)$"]);
    env::vars_os()
        .map(|(name, _)| name)
        .filter(|name| ["GIT_CONFIG_COUNT", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_KEY_", "GIT_CONFIG_VALUE_"].iter().any(|injected| name.as_encoded_bytes().starts_with(injected.as_bytes())))
        .for_each(|name| _ = config.env_remove(name));
    let values = match run(&mut config) {
        Err(GitError::Rejected { status, .. }) if status.code() == Some(1) => Vec::new(),
        values => values?,
    };
    Ok([b"user.name".as_slice(), b"user.email"]
        .map(|expected| values.split(|&byte| byte == 0).rev().find_map(|row| row.strip_prefix(expected)?.strip_prefix(b"\n").map(text)).filter(|value| !value.is_empty())))
}
