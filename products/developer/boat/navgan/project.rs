use core::iter;
use std::borrow::Cow;
use std::collections::BTreeSet;
use std::env;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};

use gix_hash::ObjectId;
use itertools::Itertools as _;
use rasm_settings::{Document, DocumentError};
use rasm_worktrees::{GitError, Snapshot, TreeChanges, Worktree};
use xxhash_rust::xxh3::Xxh3Default;

use crate::SERVICE;
use crate::account::{self, Account, Settings};
use crate::commands::CommandError;
use crate::config::{Config, SettingsError};
use crate::errors::AppError;
use crate::paths::Paths;
use crate::runner::REMOTE_HOME;
use crate::transport::{TransferError, shell_quote};

// --- [VALUES] --------------------------------------------------------------------------

pub(crate) const DEFINITION: &str = concat!(env!("CARGO_PKG_NAME"), ".toml");

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub(crate) struct Workspace {
    pub(crate) worktree: Worktree,
    pub(crate) commit: Option<ObjectId>,
}

impl Workspace {
    pub(crate) fn open(paths: &Paths, revision: Option<&str>) -> Result<(Self, Definition), AppError> {
        let folder = current_directory()?;
        let worktree = Worktree::discover(&folder)?.ok_or(CommandError::NoWorktree(folder))?;
        let resolve = |name: &str| Ok::<_, AppError>(worktree.resolve(name)?.ok_or_else(|| CommandError::NoCommit { revision: name.to_owned() })?);
        let commit = revision.map(resolve).transpose()?;
        let workspace = Self { worktree, commit };
        let project = workspace.load_with(account::load(paths)?)?;
        Ok((workspace, project))
    }

    pub(crate) fn defined(folder: &Path) -> Result<Option<Self>, AppError> {
        let declared = |worktree: Worktree| {
            let file = fs_err::metadata(worktree.root.join(DEFINITION)).map(|info| info.is_file()).or_else(|error| (error.kind() == ErrorKind::NotFound).then_some(false).ok_or(error));
            Ok::<_, AppError>(file.map_err(TransferError::io("locating the project definition"))?.then_some(Self { worktree, commit: None }))
        };
        Worktree::discover(folder)?.map_or(Ok(None), declared)
    }

    pub(crate) fn key(&self) -> String { self.worktree.root.display().to_string() }

    pub(crate) fn head(&self) -> Result<ObjectId, GitError> { self.commit.map_or_else(|| self.worktree.head().map(|(head, _)| head), Ok) }

    pub(crate) fn snapshot(&self) -> Result<Snapshot<'_>, GitError> { Snapshot::capture(&self.worktree, SERVICE, self.commit) }

    pub(crate) fn load_with(&self, account: Account) -> Result<Definition, AppError> {
        let committed = self.commit.map(|id| self.worktree.blob(id, Path::new(DEFINITION))).transpose()?.flatten();
        let revision = committed.as_ref().and(self.commit).map(|id| id.to_string());
        let path = self.worktree.root.join(DEFINITION);
        let document = match committed {
            Some(bytes) => String::from_utf8(bytes).map(|text| Document { path, text: text.into() }).map_err(|source| std::io::Error::new(ErrorKind::InvalidData, source)),
            None => Document::read(path),
        };
        let config = document.map_err(DocumentError::from).and_then(|document| document.decode::<Config>()).map_err(SettingsError::from)?;
        let stated = &config.project.name;
        let (name, settings) = account.for_project(stated, config.sandbox.machine)?;
        Ok(Definition { name, checkout: format!("{REMOTE_HOME}/{stated}"), revision, config, settings })
    }
}

#[derive(Debug, Clone)]
pub(crate) struct Definition {
    pub(crate) name: String,
    pub(crate) checkout: String,
    pub(crate) revision: Option<String>,
    pub(crate) config: Config,
    pub(crate) settings: Settings,
}

impl Definition {
    pub(crate) fn passed_env(&self) -> Vec<(String, String)> {
        env::vars_os().filter_map(|(name, value)| Some((name.into_string().ok()?, value.into_string().ok()?))).filter(|(name, _)| self.config.run.passes(name)).sorted().collect()
    }

    pub(crate) fn routed_command(&self, words: &[String]) -> String {
        iter::chain(self.config.run.script.as_deref().map(|script| Cow::Borrowed(script.trim())), words.iter().map(|word| shell_quote(word))).join(" ")
    }

    pub(crate) fn base_name(&self) -> String { format!("bp-{}", self.config.project.name) }

    fn step_sources(&self) -> impl Iterator<Item = (String, &[String])> {
        let setup = self.config.setup.iter().map(|step| ("setup", step, None));
        let ensure = self.config.ensure.iter().map(|step| ("ensure", step, Some(step.key_files.as_slice())));
        setup.chain(ensure).map(|(phase, step, keys)| {
            let files = keys.iter().format_with("", |paths, out| out(&format_args!("\0{}", paths.iter().format("\n"))));
            let text = format!("{phase}\0{}{files}\0{}\0{}", step.name, step.check.iter().format(""), step.run);
            (text, keys.unwrap_or_default())
        })
    }

    pub(crate) fn base_digest(&self, worktree: &Worktree, commit: ObjectId) -> Result<String, GitError> {
        let settings = [format!("warm\0{}", self.config.base.warm.iter().format("")), format!("history\0{}", self.config.sync.history)];
        let text = self.step_sources().map(|(source, _)| source).chain(settings).join("\0\0");
        let files = worktree.changes(None, commit, Some(&self.config.base.stale_inputs))?;
        Ok(digest(&text, &files))
    }

    pub(crate) fn step_digests(&self, worktree: &Worktree, tree: ObjectId) -> Result<BTreeSet<String>, GitError> {
        self.step_sources().map(|(text, paths)| worktree.changes(None, tree, Some(paths)).map(|files| digest(&text, &files))).collect()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn current_directory() -> Result<PathBuf, TransferError> { fs_err::canonicalize(".").map_err(TransferError::io("reading the current directory")) }

fn digest(text: &str, changes: &TreeChanges) -> String {
    let mut hasher = Xxh3Default::new();
    hasher.update(text.as_bytes());
    hasher.update(changes.bytes());
    format!("{:016x}", hasher.digest())
}
