use rasm_boat::{Environment, Provider};

use super::CommandError;
use super::session::Connection;
use crate::errors::AppError;
use crate::pool::Pool;
use crate::provider;
use crate::state::ProjectState;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn expected_version(pool: &Pool<'_>) -> Result<Option<u64>, AppError> {
    let read = |name: &String| {
        let version = lookup(&pool.provider, name)?.version;
        let known = pool.store.load()?.environment_versions.get(name).copied();
        (known != Some(version)).then(|| pool.store.update(|held| held.environment_versions.insert(name.clone(), version))).transpose()?;
        Ok::<_, AppError>(version)
    };
    pool.project.config.sandbox.environment.as_ref().map(read).transpose()
}

fn lookup(provider: &Provider, name: &str) -> Result<Environment, AppError> {
    provider.environments()?.into_iter().find(|environment| environment.name == name).ok_or_else(|| CommandError::NoEnvironment { environment: name.to_owned() }.into())
}

pub(super) fn renewed(connection: &Connection<'_>, state: &ProjectState) -> Option<String> {
    let (member, id) = (&connection.taken.member, connection.taken.target.alias());
    let Pool { provider, store, project, .. } = connection.pool;
    let pin = member.environment.as_ref()?;
    let expected = project.config.sandbox.environment.as_deref();
    let latest = expected.and_then(|name| state.environment_versions.get(name).copied());
    let warning = provider::environment_warning(pin, expected, latest)?;
    let upgrade = |name| {
        let environment = lookup(provider, name)?;
        provider.upgrade_environment(&environment.id, id)?;
        let current = provider.get(id)?.environment;
        store.member(id, |held| held.environment = Some(current))?;
        Ok::<_, AppError>(environment.version)
    };
    Some(match expected {
        Some(name) if pin.name.as_deref() == Some(name) =>
            upgrade(name).map_or_else(|error| format!("could not move to the newest version of environment {name}: {error}"), |version| format!("moved to version {version} of environment {name}")),
        Some(_) | None => format!("{warning}; a sandbox keeps the environment it was created with, so `{} rm {}` and the next command replace it", env!("CARGO_PKG_NAME"), member.name),
    })
}
