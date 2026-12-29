use rasm_boat::Client;
use rasm_boat::account::Environment;

use super::CommandError;
use super::session::Connection;
use crate::errors::AppError;
use crate::pool::Pool;
use crate::provider::ObservedEnvironment;
use crate::state::ProjectState;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn expected_version(pool: &Pool<'_>) -> Result<Option<u64>, AppError> {
    let read = |name: &String| {
        let version = lookup(&pool.provider, name)?.latest_version();
        let known = pool.store.load()?.environment_versions.get(name).copied();
        (known != Some(version)).then(|| pool.store.update(|held| held.environment_versions.insert(name.clone(), version))).transpose()?;
        Ok::<_, AppError>(version)
    };
    pool.project.config.sandbox.environment.as_ref().map(read).transpose()
}

fn lookup(client: &Client, name: &str) -> Result<Environment, AppError> { client.environment(name)?.ok_or_else(|| CommandError::NoEnvironment { environment: name.to_owned() }.into()) }

pub(super) fn renewed(connection: &Connection<'_>, state: &ProjectState) -> Option<String> {
    let (member, id) = (&connection.taken.member, connection.taken.target.alias.as_str());
    let Pool { provider, store, project, .. } = connection.pool;
    let pin = member.environment.as_ref()?;
    let expected = project.config.sandbox.environment.as_deref();
    let latest = expected.and_then(|name| state.environment_versions.get(name).copied());
    let warning = pin.warning(expected, latest)?;
    let replace = || format!("{warning}; a sandbox keeps the environment it was created with, so `{} rm {}` and the next command replace it", env!("CARGO_PKG_NAME"), member.name);
    let upgrade = |name| {
        let environment = lookup(provider, name)?;
        let same = pin.pin.environment_id.as_deref().is_none_or(|prior| prior == environment.id);
        same.then(|| {
            provider.upgrade_environment(&environment.id, Some(&[id]))?.confirmed()?;
            let current = ObservedEnvironment::from(&provider.require(id)?);
            let message = current.pin.version.map_or_else(|| format!("updated environment {name}"), |number| format!("moved to version {number} of environment {name}"));
            store.member(id, |held| held.environment = Some(current))?;
            Ok::<_, AppError>(message)
        })
        .transpose()
    };
    let renewed = expected
        .filter(|&name| pin.matches(Some(name), None))
        .and_then(|name| upgrade(name).unwrap_or_else(|error| Some(format!("could not move to the newest version of environment {name}: {error}"))));
    Some(renewed.unwrap_or_else(replace))
}
