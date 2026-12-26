use core::cell::OnceCell;
use std::borrow::Cow;
use std::collections::BTreeSet;
use std::path::{Path, PathBuf};
use std::{env, io};

use itertools::Itertools as _;
use rasm_settings::Document;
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
    pub(crate) fn current() -> Result<Self, AppError> { Self::containing(&env::current_dir().map_err(TransferError::io("reading the current directory"))?) }

    pub(crate) fn defined() -> Option<Self> {
        let folder = env::current_dir().ok()?;
        folder.ancestors().any(|above| above.join(DEFINITION).is_file()).then(|| Self::containing(&folder))?.ok().filter(|workspace| workspace.root.join(DEFINITION).is_file())
    }

    fn containing(folder: &Path) -> Result<Self, AppError> {
        let resolved = root(folder)?.and_then(|path| fs_err::canonicalize(path).ok()).ok_or_else(|| GitError::NoWorktree(folder.to_owned()))?;
        Ok(Self { root: resolved })
    }

    pub(crate) fn key(&self) -> String { self.root.display().to_string() }

    pub(crate) fn load_project(&self, paths: &Paths) -> Result<Definition, SettingsError> { Definition::from_document(&document(&self.root, None)?, account::load(paths)?) }

    pub(crate) fn load_with(&self, account: Account) -> Result<Definition, SettingsError> { Definition::from_document(&document(&self.root, None)?, account) }
}

#[derive(Debug, Clone)]
pub(crate) struct Definition {
    pub(crate) name: String,
    pub(crate) checkout: String,
    pub(crate) config: Config,
    pub(crate) settings: Settings,
}

impl Definition {
    fn from_document(document: &Document, account: Account) -> Result<Self, SettingsError> {
        let config = document.decode::<Config>()?;
        let stated = &config.project.name;
        let (name, settings) = account.for_project(stated, config.sandbox.machine)?;
        Ok(Self { name, checkout: format!("{REMOTE_HOME}/{stated}"), config, settings })
    }

    pub(crate) fn committed(paths: &Paths, info: &Worktree) -> Result<Self, AppError> {
        let committed = blob(&info.root, &info.head, Path::new(DEFINITION))?.map(|bytes| String::from_utf8_lossy(&bytes).trim().to_owned());
        Ok(Self::from_document(&document(&info.root, committed)?, account::load(paths)?)?)
    }

    pub(crate) fn run_token_source(&self) -> TokenSource { self.config.run.github_token.then_some(TokenSource::Gh).unwrap_or(TokenSource::None) }

    pub(crate) fn passed_env(&self) -> Vec<(String, String)> {
        env::vars_os()
            .filter_map(|(name, value)| Some((name.into_string().ok()?, value.into_string().ok()?)))
            .filter(|(name, _)| !name.starts_with("BOATPARTY") && self.config.run.passes(name) && exported(name))
            .sorted()
            .collect()
    }

    pub(crate) fn routed_command(&self, words: &[String]) -> String {
        self.config.run.script.as_deref().map(|script| Cow::Borrowed(script.trim())).into_iter().chain(words.iter().map(|word| shell_quote(word))).join(" ")
    }

    pub(crate) fn base_name(&self) -> String { format!("bp-{}", self.config.project.name) }

    fn step_sources(&self) -> impl Iterator<Item = (String, &[String])> {
        let setup = self.config.setup.iter().map(|step| ("setup", step, None));
        let ensure = self.config.ensure.iter().map(|step| ("ensure", step, Some(step.key_files.as_slice())));
        setup.chain(ensure).map(|(phase, step, keys)| {
            let paths = keys.map(|paths| paths.join("\n"));
            let text = [phase, &step.name].into_iter().chain(paths.as_deref()).chain([step.check.as_deref().unwrap_or_default(), &step.run]).join("\0");
            (text, keys.unwrap_or_default())
        })
    }

    pub(crate) fn base_recipe(&self, root: &Path, commit: &str, head: &str) -> Result<Recipe, GitError> {
        let settings = [format!("warm\0{}", self.config.base.warm.as_deref().unwrap_or_default()), format!("history\0{}", self.config.sync.history)];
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

fn document(root: &Path, committed: Option<String>) -> Result<Document, SettingsError> {
    let path = root.join(DEFINITION);
    match committed {
        Some(text) => Ok(Document { path, text: text.into() }),
        None => match Document::read(path.clone()) {
            Err(source) if source.kind() == io::ErrorKind::NotFound => Err(SettingsError::Missing(path)),
            read => Ok(read?),
        },
    }
}

fn exported(name: &str) -> bool {
    match name.as_bytes() {
        [b'a'..=b'z' | b'A'..=b'Z' | b'_', rest @ ..] => rest.iter().all(|byte| byte.is_ascii_alphanumeric() || *byte == b'_'),
        _ => false,
    }
}

fn digest(text: &str, changes: Option<&TreeChanges>) -> String {
    let mut hasher = Xxh3Default::new();
    hasher.update(text.as_bytes());
    changes.into_iter().for_each(|changes| hasher.update(changes.bytes()));
    format!("{:016x}", hasher.digest())
}
