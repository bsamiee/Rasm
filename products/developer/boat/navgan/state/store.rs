use std::fs::File;
use std::io::{self, Write as _};
use std::path::{Path, PathBuf};

use rasm_files::{Publication, lock, optional, try_lock, write_atomic};

use super::{Member, ProjectState};
use crate::paths::Paths;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, thiserror::Error, strum::IntoStaticStr)]
pub(crate) enum StateError {
    #[strum(serialize = "io")]
    #[error("cannot use {}", path.display())]
    Io { path: PathBuf, source: io::Error },
    #[strum(serialize = "config")]
    #[error("{} is not valid", path.display())]
    Invalid { path: PathBuf, source: serde_json::Error },
    #[strum(serialize = "config")]
    #[error("{} is not valid at {}", path.display(), source.path())]
    Decode { path: PathBuf, source: serde_path_to_error::Error<serde_json::Error> },
}

impl StateError {
    fn at(path: &Path) -> impl FnOnce(io::Error) -> Self { move |source| Self::Io { path: path.to_owned(), source } }
}

#[derive(Debug, Clone)]
pub(crate) struct Store {
    document: PathBuf,
}

impl Store {
    pub(crate) fn new(paths: &Paths, project: &str) -> Self { Self { document: paths.state.join(project).join("state.json") } }

    pub(crate) fn affiliated(paths: &Paths, workspace: &str) -> Result<Vec<(String, Self)>, StateError> {
        let entries = optional(fs_err::read_dir(&paths.state)).map_err(StateError::at(&paths.state))?;
        let held = |member: &Member| {
            member.affinity.as_deref() == Some(workspace)
                || member.last_workspace.as_deref() == Some(workspace) && !member.busy()
                || member.live_leases().any(|lease| lease.workspace.as_deref() == Some(workspace))
        };
        let attached = |project: String| {
            let store = Self::new(paths, &project);
            let owns = store.load()?.pool().any(held);
            Ok(owns.then_some((project, store)))
        };
        let select = |entry: io::Result<fs_err::DirEntry>| {
            let entry = entry.map_err(StateError::at(&paths.state))?;
            let directory = entry.file_type().map_err(StateError::at(&entry.path()))?.is_dir();
            entry.file_name().into_string().ok().filter(|_| directory).map(attached).transpose().map(Option::flatten)
        };
        entries.into_iter().flatten().map(select).filter_map(Result::transpose).collect()
    }

    pub(crate) fn load(&self) -> Result<ProjectState, StateError> { self.read().map(|(state, _)| state) }

    fn read(&self) -> Result<(ProjectState, Option<Vec<u8>>), StateError> {
        let bytes = optional(fs_err::read(&self.document)).map_err(StateError::at(&self.document))?;
        let state = bytes.as_deref().map(crate::output::decode).transpose().map_err(|source| StateError::Decode { path: self.document.clone(), source })?;
        Ok((state.unwrap_or_default(), bytes))
    }

    pub(crate) fn update<R>(&self, change: impl FnOnce(&mut ProjectState) -> R) -> Result<R, StateError> { self.try_update(|state| Ok(change(state))) }

    pub(crate) fn try_update<R, E>(&self, change: impl FnOnce(&mut ProjectState) -> Result<R, E>) -> Result<R, E>
    where E: From<StateError> {
        let lock_path = self.document.with_extension("lock");
        let _exclusive = lock(&lock_path).map_err(StateError::at(&lock_path))?;
        let (mut state, previous) = self.read()?;
        let result = change(&mut state)?;
        let bytes = serde_json::to_vec(&state).map_err(|source| StateError::Invalid { path: self.document.clone(), source })?;
        let changed = previous.as_ref().map_or_else(|| state != ProjectState::default(), |previous| previous != &bytes);
        changed.then(|| write_atomic(&self.document, Publication::Replace, |file| file.write_all(&bytes))).transpose().map_err(StateError::at(&self.document))?;
        Ok(result)
    }

    pub(crate) fn member<R>(&self, key: &str, change: impl FnOnce(&mut Member) -> R) -> Result<Option<R>, StateError> { self.update(|state| state.find_mut(key).map(change)) }

    pub(crate) fn try_lock(&self, name: &str) -> Result<Option<File>, StateError> {
        let path = self.document.with_file_name(name).with_added_extension("lock");
        try_lock(&path).map_err(StateError::at(&path))
    }
}
