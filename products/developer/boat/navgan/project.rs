use core::cell::OnceCell;
use core::convert::identity;
use core::iter;
use std::borrow::Cow;
use std::collections::BTreeSet;
use std::env;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};

use itertools::Itertools as _;
use rasm_settings::{Document, DocumentError};
use rasm_worktrees::{GitError, TreeChanges, Worktree, blob, changes, empty_tree, root};
use xxhash_rust::xxh3::Xxh3Default;

use crate::account::{self, Account, Settings};
use crate::base::Recipe;
use crate::config::{Config, SettingsError};
use crate::errors::AppError;
use crate::paths::Paths;
use crate::runner::REMOTE_HOME;
use crate::sync::TokenSource;
use crate::transport::{TransferError, shell_quote};

// --- [VALUES] --------------------------------------------------------------------------

pub(crate) const DEFINITION: &str = "boatparty.toml";

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub(crate) struct Workspace {
    pub(crate) root: PathBuf,
}

impl Workspace {
    pub(crate) fn current() -> Result<Self, AppError> {
        let folder = current_directory()?;
        Self::containing(&folder)?.ok_or_else(|| GitError::NoWorktree(folder).into())
    }

    pub(crate) fn defined(folder: &Path) -> Result<Option<Self>, AppError> {
        let declared = |dir: &Path| match fs_err::metadata(dir.join(DEFINITION)) {
            Err(error) if error.kind() == ErrorKind::NotFound => Ok(false),
            metadata => metadata.map(|entry| entry.is_file()).map_err(TransferError::io("locating the project definition")),
        };
        let candidate = folder.ancestors().map(declared).process_results(|mut entries| entries.any(identity))?;
        match candidate.then(|| Self::containing(folder)).transpose()?.flatten() {
            Some(workspace) if declared(&workspace.root)? => Ok(Some(workspace)),
            Some(_) | None => Ok(None),
        }
    }

    fn containing(folder: &Path) -> Result<Option<Self>, AppError> {
        let resolved = root(folder)?.map(fs_err::canonicalize).transpose().map_err(TransferError::io("resolving the Git root"))?;
        Ok(resolved.map(|root| Self { root }))
    }

    pub(crate) fn key(&self) -> String { self.root.display().to_string() }

    pub(crate) fn load_project(&self, paths: &Paths) -> Result<Definition, SettingsError> { self.load_with(account::load(paths)?) }

    pub(crate) fn load_with(&self, account: Account) -> Result<Definition, SettingsError> { Definition::load(&self.root, None, account) }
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
    fn load(root: &Path, committed: Option<Vec<u8>>, account: Account) -> Result<Self, SettingsError> {
        let path = root.join(DEFINITION);
        let config = match committed {
            Some(bytes) => Document { path, text: String::from_utf8(bytes).map_err(|source| DocumentError::File(std::io::Error::new(ErrorKind::InvalidData, source)))?.into() },
            None => Document::read(path).map_err(DocumentError::from)?,
        }
        .decode::<Config>()?;
        let stated = &config.project.name;
        let (name, settings) = account.for_project(stated, config.sandbox.machine)?;
        Ok(Self { name, checkout: format!("{REMOTE_HOME}/{stated}"), revision: None, config, settings })
    }

    pub(crate) fn committed(paths: &Paths, info: &Worktree) -> Result<Self, AppError> { Self::at(paths, &info.root, &info.head) }

    pub(crate) fn at(paths: &Paths, root: &Path, revision: &str) -> Result<Self, AppError> {
        let content = blob(root, revision, Path::new(DEFINITION))?;
        Ok(Self { revision: content.as_ref().map(|_| revision.to_owned()), ..Self::load(root, content, account::load(paths)?)? })
    }

    pub(crate) const fn run_token_source(&self) -> TokenSource { if self.config.run.github_token { TokenSource::Gh } else { TokenSource::None } }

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

    pub(crate) fn base_recipe(&self, root: &Path, commit: &str, head: &str) -> Result<Recipe, GitError> {
        let settings = [format!("warm\0{}", self.config.base.warm.iter().format("")), format!("history\0{}", self.config.sync.history)];
        let text = self.step_sources().map(|(source, _)| source).chain(settings).join("\0\0");
        let inputs = self.config.base.stale_inputs.as_slice();
        let files = inputs.first().map(|_| changes(root, &empty_tree(root)?, commit, Some(inputs))).transpose()?;
        Ok(Recipe { digest: digest(&text, files.as_ref()), head: head.to_owned() })
    }

    pub(crate) fn step_digests(&self, root: &Path, commit: &str) -> Result<BTreeSet<String>, GitError> {
        let empty = OnceCell::new();
        self.step_sources()
            .map(|(text, paths)| {
                let files = paths.first().map(|_| changes(root, empty.get_or_try_init(|| empty_tree(root))?, commit, Some(paths))).transpose()?;
                Ok(digest(&text, files.as_ref()))
            })
            .collect()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn current_directory() -> Result<PathBuf, TransferError> { fs_err::canonicalize(".").map_err(TransferError::io("reading the current directory")) }

fn digest(text: &str, changes: Option<&TreeChanges>) -> String {
    let mut hasher = Xxh3Default::new();
    hasher.update(text.as_bytes());
    changes.into_iter().for_each(|changes| hasher.update(changes.bytes()));
    format!("{:016x}", hasher.digest())
}
