use std::env;
use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::process::Stdio;

use bstr::ByteSlice as _;
use itertools::Itertools as _;

use crate::GitError;
use crate::command::{capture, command, read_text, run, text};
use crate::revisions::branch_candidates;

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
        let query = ["rev-parse", "--path-format=absolute", "--show-toplevel", "--git-dir", "--git-path", "index", "--git-path", "info/exclude", "HEAD^{commit}", "--symbolic-full-name", "HEAD"];
        let output = capture(&mut command(directory, &query), &[], Stdio::piped())?;
        let fields = output.stdout.lines().collect_vec();
        match (output.status.success(), fields.as_slice()) {
            (true, &[root, git_dir, index, exclude, head, name]) => Ok(Self {
                root: root.to_path_lossy().into_owned(),
                git_dir: git_dir.to_path_lossy().into_owned(),
                index: index.to_path_lossy().into_owned(),
                exclude: exclude.to_path_lossy().into_owned(),
                head: text(head),
                branch: name.strip_prefix(b"refs/heads/").map(text),
            }),
            (_, [root, _, ..]) => Err(GitError::NoCommit(root.to_path_lossy().into_owned())),
            _ => Err(GitError::NoWorktree(directory.to_owned())),
        }
    }

    #[must_use]
    pub fn at_commit(self, head: String) -> Self { Self { head, branch: None, ..self } }

    pub fn references(&self, prefixes: &[&str]) -> Result<Vec<Reference>, GitError> {
        let args = ["for-each-ref", "--format=%(objectname) %(refname) %(symref)", "--"].into_iter().chain(prefixes.iter().copied()).collect_vec();
        let listing = run(command(&self.root, &args), &[], Stdio::piped())?;
        Ok(String::from_utf8_lossy(&listing)
            .lines()
            .filter_map(|line| {
                let [object, name, symbolic] = line.splitn(3, ' ').collect_array()?;
                Some(Reference { object: object.to_owned(), name: name.to_owned(), symbolic: (!symbolic.is_empty()).then(|| symbolic.to_owned()) })
            })
            .collect())
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Reference {
    pub object: String,
    pub name: String,
    pub symbolic: Option<String>,
}

impl Reference {
    #[must_use]
    pub fn is_tag(&self) -> bool { self.name.starts_with("refs/tags/") }

    #[must_use]
    pub fn default_remote<'references>(references: &'references [Self], remote: &str, fallbacks: &[&str]) -> Option<&'references Self> {
        let head = format!("refs/remotes/{remote}/HEAD");
        let symbolic = references.iter().find(|reference| reference.name == head).and_then(|reference| reference.symbolic.as_deref());
        branch_candidates(remote, symbolic, fallbacks).find_map(|name| references.iter().find(|reference| reference.name == name))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn root(directory: &Path) -> Result<Option<PathBuf>, GitError> {
    let output = capture(&mut command(directory, &["rev-parse", "--show-toplevel"]), &[], Stdio::piped())?;
    Ok(output.status.success().then(|| output.stdout.strip_suffix(b"\n").unwrap_or(&output.stdout).to_path_lossy().into_owned()))
}

pub fn blob(root: &Path, revision: &str, path: &Path) -> Result<Option<Vec<u8>>, GitError> {
    let mut object = OsString::from(revision);
    object.push(":");
    object.push(path);
    let mut read = command(root, &["cat-file", "--", "blob"]);
    read.arg(object);
    capture(&mut read, &[], Stdio::piped()).map(|output| output.status.success().then_some(output.stdout))
}

pub fn remote_url(root: &Path, remote: &str) -> Result<Option<String>, GitError> { read_text(root, &["remote", "get-url", "--", remote]) }

#[must_use]
pub fn identity(root: &Path) -> [Option<String>; 2] {
    let mut config = command(root, &["config", "get", "--null", "--all", "--show-names", "--regexp", r"^user\.(name|email)$"]);
    env::vars_os()
        .map(|(name, _)| name)
        .filter(|name| ["GIT_CONFIG_COUNT", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_KEY_", "GIT_CONFIG_VALUE_"].iter().any(|injected| name.to_string_lossy().starts_with(injected)))
        .for_each(|name| _ = config.env_remove(name));
    let values = run(config, &[], Stdio::piped()).unwrap_or_default();
    [b"user.name".as_slice(), b"user.email"].map(|expected| {
        values
            .split(|byte| *byte == 0)
            .rev()
            .find_map(|row| {
                let [name, value] = row.splitn(2, |byte| *byte == b'\n').collect_array()?;
                (name == expected).then(|| text(value))
            })
            .filter(|value| !value.is_empty())
    })
}
