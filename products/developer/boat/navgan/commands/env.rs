use rasm_boat::{Environment, Provider};

use super::CommandError;
use crate::errors::AppError;
use crate::pool::Pool;
use crate::state::{Member, ProjectState, Store};
use crate::{Context, provider};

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
    provider.environments()?.into_iter().find(|environment| environment.name == name).ok_or_else(|| CommandError::NoEnvironment(name.to_owned()).into())
}

pub(super) fn renewed(ctx: &Context, project: &str, expected: Option<&str>, pool: &ProjectState, member: &Member) -> Option<String> {
    let pin = member.environment.as_ref()?;
    let latest = expected.and_then(|name| pool.environment_versions.get(name).copied());
    let warning = provider::environment_warning(pin, expected, latest)?;
    Some(match expected.filter(|name| pin.name.as_deref() == Some(*name)) {
        Some(name) => upgrade(ctx, project, name, member.id.as_deref().unwrap_or_default())
            .map_or_else(|error| format!("could not move to the newest version of environment {name}: {error}"), |version| format!("moved to version {version} of environment {name}")),
        None => format!("{warning}; a sandbox keeps the environment it was created with, so `{} rm {}` and the next command replace it", env!("CARGO_PKG_NAME"), member.name),
    })
}

fn upgrade(ctx: &Context, project: &str, name: &str, id: &str) -> Result<u64, AppError> {
    let provider = provider::connect()?;
    let environment = lookup(&provider, name)?;
    provider.upgrade_environment(&environment.id, id)?;
    let pin = provider.get(id)?.environment;
    Store::new(&ctx.paths, project).member(id, |member| member.environment = Some(pin))?;
    Ok(environment.version)
}
