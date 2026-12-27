use core::iter;
use std::borrow::Cow;
use std::collections::BTreeSet;
use std::env;
use std::path::{Path, PathBuf};

use bstr::{BStr, ByteSlice as _};
use gix_hash::ObjectId;
use gix_url::{Scheme, Url};
use itertools::Itertools as _;
use rasm_settings::{Document, Documents};
use rasm_worktrees::{GitError, Remote, Snapshot, TreeChanges, Worktree};
use serde_json::json;
use xxhash_rust::xxh3::Xxh3Default;

use crate::SERVICE;
use crate::account::{self, Account, Settings};
use crate::commands::CommandError;
use crate::config::{Config, MAX_NAME_LENGTH, NAME_PREFIX, ProjectName, SettingsError};
use crate::errors::AppError;
use crate::paths::Paths;
use crate::runner::{REMOTE_HOME, step_fingerprint};
use crate::transport::{TransferError, shell_quote};

// --- [VALUES] --------------------------------------------------------------------------

const OVERRIDES: &str = concat!(env!("CARGO_PKG_NAME"), ".toml");

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub(crate) struct Workspace {
    pub(crate) worktree: Worktree,
    pub(crate) commit: Option<ObjectId>,
    pub(crate) directory: Option<PathBuf>,
}

impl Workspace {
    pub(crate) fn open(paths: &Paths, revision: Option<&str>) -> Result<(Self, Definition), AppError> {
        let folder = current_directory()?;
        let checkout = Self::discover(&folder)?.ok_or(CommandError::NoWorktree(folder))?;
        let resolve = |name: &str| Ok::<_, AppError>(checkout.worktree.resolve(name)?.ok_or_else(|| CommandError::NoCommit { revision: name.to_owned() })?);
        let workspace = Self { commit: revision.map(resolve).transpose()?, ..checkout };
        let project = workspace.load_with(account::load(paths)?)?;
        Ok((workspace, project))
    }

    pub(crate) fn discover(folder: &Path) -> Result<Option<Self>, GitError> {
        Ok(Worktree::discover(folder)?.map(|worktree| {
            let directory = folder.strip_prefix(&worktree.root).ok().filter(|path| !path.is_empty()).map(Path::to_owned);
            Self { worktree, commit: None, directory }
        }))
    }

    pub(crate) fn key(&self) -> String { self.worktree.root.display().to_string() }

    pub(crate) fn head(&self) -> Result<ObjectId, GitError> { self.commit.map_or_else(|| self.worktree.head().map(|(head, _)| head), Ok) }

    pub(crate) fn snapshot(&self) -> Result<Snapshot<'_>, GitError> { Snapshot::capture(&self.worktree, SERVICE, self.commit) }

    pub(crate) fn load_with(&self, account: Account<'_>) -> Result<Definition, AppError> { self.resolve(account, self.configuration()?.unwrap_or_default()) }

    pub(crate) fn configured(&self, account: Account<'_>) -> Result<Option<Definition>, AppError> { self.configuration()?.map(|config| self.resolve(account, config)).transpose() }

    fn configuration(&self) -> Result<Option<Config>, AppError> {
        let root = &self.worktree.root;
        let profile = root.join(".cache").join(SERVICE).join("profile.toml");
        let path = root.join(OVERRIDES);
        let committed = self.commit.map(|commit| self.worktree.blob(commit, Path::new(OVERRIDES))).transpose()?.flatten();
        let overrides = committed.map_or_else(|| Document::read_optional(&path), |bytes| Document::from_bytes(path.clone(), bytes).map(Some));
        Ok(Documents::load([Document::read_optional(&profile), overrides]).map_err(SettingsError::Documents)?)
    }

    fn resolve(&self, account: Account<'_>, config: Config) -> Result<Definition, AppError> {
        let remote = self.worktree.remote(config.sync.remote.as_deref().map(BStr::new))?;
        let stated = config.project.as_ref().map_or_else(|| repository_name(&self.worktree, remote.as_ref()).map(Cow::Owned), |project| Ok(Cow::Borrowed(&project.name)))?;
        let (name, settings) = account.for_project(&stated, config.sandbox.machine);
        let revision = self.commit.map(|id| id.to_string());
        Ok(Definition { name, checkout: format!("{REMOTE_HOME}/{stated}"), base: format!("{NAME_PREFIX}{stated}"), remote, revision, config, settings })
    }
}

#[derive(Debug)]
pub(crate) struct Definition {
    pub(crate) name: String,
    pub(crate) checkout: String,
    base: String,
    pub(crate) remote: Option<Remote>,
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

    pub(crate) fn base_name(&self) -> &str { &self.base }

    pub(crate) fn base_digest(&self, worktree: &Worktree, commit: ObjectId) -> Result<String, GitError> {
        let Config { setup, service, run, base, sync, .. } = &self.config;
        let shared = self.config.shared_ensure().collect_vec();
        let recipe = json!([setup, shared, service, run.env, run.github_token, base.environment, base.warm, sync.history, sync.remote, base.stale_inputs]);
        let files = worktree.changes(None, commit, Some(&base.stale_inputs))?;
        Ok(digest(&recipe.to_string(), &files))
    }

    pub(crate) fn step_digests(&self, workspace: &Workspace, tree: ObjectId) -> Result<BTreeSet<String>, GitError> {
        let checkout = workspace.key();
        let fingerprint = step_fingerprint(&self.config);
        let setup = self.config.setup.iter().map(|step| ("setup", step, &[][..], None));
        let ensure = self.config.ensure.iter().map(|step| ("ensure", step, step.key_files.as_slice(), step.key_checkout.then_some(checkout.as_str())));
        setup
            .chain(ensure)
            .map(|(phase, step, paths, scope)| {
                let key = json!([phase, fingerprint(step), scope]).to_string();
                workspace.worktree.changes(None, tree, Some(paths)).map(|files| digest(&key, &files))
            })
            .collect()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn current_directory() -> Result<PathBuf, TransferError> { fs_err::canonicalize(".").map_err(TransferError::io("reading the current directory")) }

pub(crate) fn forwarded_remote(remote: &Remote) -> Option<(&BStr, Vec<u8>)> {
    let url = remote.url.as_ref()?;
    url.host()?;
    let address = is_github(url).then(|| github_url(repository_path(url))).flatten().or_else(|| {
        let http = matches!(url.scheme, Scheme::Http | Scheme::Https);
        (http || url.scheme == Scheme::Ssh).then_some(())?;
        let mut endpoint = url.clone();
        endpoint.password = None;
        http.then(|| endpoint.user = None);
        let mut address = Vec::from(endpoint.to_bstring());
        http.then(|| address.truncate(without_query_or_fragment(&address).len()));
        Some(address)
    })?;
    address.find_byteset(b"\n\0").is_none().then_some((remote.name.as_bstr(), address))
}

fn is_github(url: &Url) -> bool {
    url.port.is_none_or(|port| url.scheme.default_port() == Some(port))
        && matches!(url.scheme, Scheme::Http | Scheme::Https | Scheme::Ssh | Scheme::Git)
        && url.host().is_some_and(|host| host.eq_ignore_ascii_case("github.com") || host.eq_ignore_ascii_case("www.github.com"))
}

fn github_url(path: &[u8]) -> Option<Vec<u8>> {
    let [owner, name] = path.split(|&byte| byte == b'/').filter(|part| !part.is_empty()).collect_array()?;
    let name = name.strip_suffix(b".git").unwrap_or(name);
    let valid = |part: &[u8]| !part.is_empty() && !part.starts_with(b".") && part.iter().all(|byte| byte.is_ascii_alphanumeric() || b"-_.".contains(byte));
    (valid(owner) && valid(name)).then(|| [b"https://github.com/", owner, b"/", name, b".git"].concat())
}

fn repository_path(url: &Url) -> &[u8] {
    let original = url.original_path().as_bytes();
    match url.scheme {
        Scheme::Http | Scheme::Https => without_query_or_fragment(original),
        _ => original,
    }
}

fn without_query_or_fragment(address: &[u8]) -> &[u8] { &address[..address.find_byteset(b"?#").unwrap_or(address.len())] }

fn repository_name(worktree: &Worktree, remote: Option<&Remote>) -> Result<ProjectName, AppError> {
    let hosted = remote.and_then(|remote| remote.url.as_ref()).and_then(|url| {
        let host = url.host_unbracketed()?;
        let port = url.port.filter(|&port| Some(port) != url.scheme.default_port());
        let path = url.path_query_fragment().path.as_bytes();
        let original = repository_path(url);
        let separators = |value: &[u8]| value.find_iter(b"/").count();
        let encoded = (separators(original) != separators(path)).then_some(original);
        let github = is_github(url);
        let user = url.user().filter(|_| !github && url.scheme == Scheme::Ssh && !path.starts_with(b"/"));
        let path = path.strip_prefix(b"/").filter(|_| github).unwrap_or(path);
        Some((host, port, path, user, encoded))
    });
    let common;
    let (host, port, path, user, encoded) = match hosted {
        Some(hosted) => hosted,
        None => {
            common = fs_err::canonicalize(worktree.repo.to_thread_local().common_dir()).map_err(TransferError::io("resolving the common Git directory"))?;
            ("", None, common.as_os_str().as_encoded_bytes(), None, None)
        }
    };
    let path = path.strip_suffix(b"/").unwrap_or(path);
    let path = path.strip_suffix(b".git").unwrap_or(path);
    let host = host.to_ascii_lowercase();
    let port = port.map_or(u32::MAX, u32::from).to_le_bytes();
    let identity = iter::chain([host.as_bytes(), port.as_slice()], user.map(str::as_bytes)).chain([path]).chain(encoded);
    let suffix = crate::runner::content_hash(&bstr::join([0], identity));
    let stem = path.rsplit(|&byte| byte == b'/').find(|part| !part.is_empty()).unwrap_or_default();
    let words = stem.split(|byte| !byte.is_ascii_alphanumeric()).filter(|word| !word.is_empty());
    let label: String = bstr::join(b"-", words).iter().take(MAX_NAME_LENGTH - suffix.len() - 1).map(|byte| char::from(byte.to_ascii_lowercase())).collect();
    let name = [label.trim_end_matches('-'), &suffix].into_iter().filter(|part| !part.is_empty()).join("-");
    Ok(ProjectName::try_new(name).map_err(SettingsError::from)?)
}

fn digest(text: &str, changes: &TreeChanges) -> String {
    let mut hasher = Xxh3Default::new();
    hasher.update(text.as_bytes());
    hasher.update(changes.bytes());
    format!("{:016x}", hasher.digest())
}
