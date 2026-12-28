use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use bstr::BString;
use itertools::Itertools as _;
use rasm_boat::access::HostedPort;
use rasm_worktrees::{Patch, PatchOutcome};
use serde::Serialize;

use super::{Ran, Run};
use crate::SERVICE;
use crate::cli::ServeArgs;
use crate::commands::session::Connection;
use crate::errors::AppError;
use crate::output::{Named, Seconds};
use crate::runner::{Finished, Resources};
use crate::runs::{Execution, Outcome};
use crate::state::Member;
use crate::stream::Stream;
use crate::sync::{self, PackRoute};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Serialize, strum::IntoStaticStr)]
#[serde(tag = "status", rename_all = "lowercase")]
#[strum(serialize_all = "lowercase")]
pub(super) enum CopyBack {
    None,
    Failed {
        error: String,
    },
    #[serde(untagged)]
    Returned {
        #[serde(flatten)]
        changes: PatchOutcome,
        route: PackRoute,
    },
}

impl CopyBack {
    pub(super) fn external(stream: &mut Stream, path: &Path, outcome: Result<PatchOutcome, AppError>) -> Self {
        match outcome {
            Ok(changes) => {
                match &changes {
                    PatchOutcome::Conflict { patch, reason, .. } => stream.note(format_args!("CONFLICT: {} changed locally, conflicting edits kept at {} ({reason})", path.display(), patch.display())),
                    PatchOutcome::Applied { .. } | PatchOutcome::Kept { .. } => stream.note(format_args!("received changes to {}", path.display())),
                }
                Self::Returned { changes, route: PackRoute::Ssh }
            }
            Err(error) => {
                stream.note(format_args!("could not retrieve changes to {}: {error}", path.display()));
                Self::Failed { error: error.message().to_owned() }
            }
        }
    }

    pub(super) const fn unapplied(&self, committed: bool) -> bool {
        match self {
            Self::Returned { changes: PatchOutcome::Kept { .. }, .. } => !committed,
            Self::Returned { changes: PatchOutcome::Conflict { .. }, .. } | Self::Failed { .. } => true,
            Self::None | Self::Returned { changes: PatchOutcome::Applied { .. }, .. } => false,
        }
    }

    pub(super) fn status(&self) -> &'static str {
        match self {
            Self::Returned { changes, .. } => changes.into(),
            Self::None | Self::Failed { .. } => self.into(),
        }
    }
}

#[derive(Serialize)]
struct Report<'run> {
    #[serde(flatten)]
    execution: &'run Execution,
    #[serde(skip_serializing_if = "Option::is_none")]
    commit: Option<&'run Option<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    scratch: Option<&'run Path>,
    exit_code: u8,
    command_exit_code: Option<i32>,
    seconds: Seconds,
    base_warning: Option<&'run str>,
    #[serde(flatten)]
    outcome: &'run Outcome,
    #[serde(flatten)]
    mirrored: &'run sync::Outcome<Option<Finished>>,
    copy_back: &'run CopyBack,
    #[serde(skip_serializing_if = "BTreeMap::is_empty")]
    external: &'run BTreeMap<PathBuf, CopyBack>,
    #[serde(flatten)]
    serve: Option<&'run ServeArgs>,
    #[serde(skip_serializing_if = "Option::is_none")]
    exposed: Option<&'run [HostedPort]>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn copied_back(run: &mut Run<'_>, connection: &Connection<'_>, ran: &Ran) -> CopyBack {
    run.stream.close();
    match (ran.mirrored.end.as_ref(), ran.outcome.cancelled) {
        _ if run.record.caller.scratch.is_some() => CopyBack::None,
        (Some(Finished { exit_code, patch_bytes: bytes @ 1.., resources, .. }), false) => {
            let killed = match (*exit_code, resources.oom_kills_since_last_run) {
                (129..=192, _) => Some(format!("signal {}", exit_code - 128)),
                (_, Some(kills @ 1..)) => Some(format!("{kills} out-of-memory kills")),
                _ => None,
            };
            let retained = core::fmt::from_fn(|formatter| match killed.as_deref() {
                Some(how) => write!(formatter, "was killed ({how})"),
                None => formatter.write_str("ran on a commit"),
            });
            let applied = |stream: &mut Stream, files: &[BString]| (!files.is_empty()).then(|| stream.note(format_args!("applied the command's changes locally: {}", files.iter().format(", "))));
            Patch::new(&connection.pool.workspace.worktree, SERVICE)
                .map_err(AppError::from)
                .and_then(|patch| {
                    let host = connection.pool.host(&connection.taken.target, &connection.taken.member, None);
                    let (route, fallback) = sync::fetch_patch(&host, ran.mirrored.nonce, *bytes, &patch.file)?;
                    fallback.iter().for_each(|reason| run.stream.note(format_args!("the signed download of the command's changes failed ({reason}); fetched them over SSH instead")));
                    let changes = match (&run.record.commit, &killed) {
                        (None, None) => patch.apply(),
                        _ => patch.retain(),
                    }?;
                    Ok((changes, route))
                })
                .inspect(|(changes, _)| match changes {
                    PatchOutcome::Applied { files } => _ = applied(&mut run.stream, files),
                    PatchOutcome::Conflict { files, applied: written, patch, reason } => {
                        applied(&mut run.stream, written);
                        run.stream.note(format_args!(
                            "CONFLICT: the command changed {} but the local copy changed too; those files were left as they are and the patch is kept at {} ({reason})",
                            files.iter().format(", "),
                            patch.display()
                        ));
                    }
                    PatchOutcome::Kept { files, patch } =>
                        run.stream.note(format_args!("the command {retained}, so its changes to {} were not applied; they are kept at {}", files.iter().format(", "), patch.display())),
                })
                .map_or_else(
                    |error| {
                        run.stream.note(format_args!("warning: could not bring the command's changes back: {error}"));
                        CopyBack::Failed { error: error.message().to_owned() }
                    },
                    |(changes, route)| CopyBack::Returned { changes, route },
                )
        }
        (Some(Finished { tree, .. }), false) if tree == "-" && !run.record.caller.beside => {
            let error = "the runner could not record the command's changes";
            run.stream.note(format_args!("warning: {error}"));
            CopyBack::Failed { error: error.to_owned() }
        }
        _ => CopyBack::None,
    }
}

pub(super) fn report(run: &mut Run<'_>, member: &Member, ran: &Ran, exit_code: u8, copy_back: &CopyBack) {
    let (seconds, status, execution) = (Seconds::since(run.began), run.record.exit_code, &run.record.execution);
    match run.ctx.out {
        crate::output::Output::Text => {
            let status = core::fmt::from_fn(|out| match (status, ran.outcome.cancelled) {
                (Some(code), false) => write!(out, "exit {code}"),
                (Some(code), true) => write!(out, "cancelled (command exit {code})"),
                (None, _) => out.write_str("cancelled"),
            });
            ran.mirrored.upload_fallback.iter().for_each(|reason| run.stream.note(format_args!("the signed upload failed ({reason}); the pack went over SSH instead")));
            run.stream.note(format_args!("{} {status} in {seconds} ({})", Named::from(member), details(execution, ran).format(", ")));
        }
        crate::output::Output::Json | crate::output::Output::Frames => run.stream.result(Report {
            execution,
            commit: run.serve.is_none().then_some(&run.record.commit),
            scratch: run.record.caller.scratch.as_deref(),
            exit_code,
            command_exit_code: status,
            seconds,
            base_warning: run.base_warning.as_deref(),
            outcome: &ran.outcome,
            mirrored: &ran.mirrored,
            copy_back,
            external: &ran.external,
            serve: run.serve.as_ref(),
            exposed: run.serve.as_ref().map(|_| run.exposed.as_slice()),
        }),
    }
}

fn details(execution: &Execution, ran: &Ran) -> impl Iterator<Item = String> {
    let Ran { outcome, mirrored: sync::Outcome { pack_route, .. }, .. } = ran;
    let Resources { memory_peak_bytes, memory_total_bytes, oom_kills_since_last_run, disk_free_bytes, .. } = outcome.resources;
    let gigabytes = |bytes: u64| bytes as f64 / 1.0e9;
    let started = execution.sandbox.as_ref().is_some_and(|sandbox| sandbox.start.member);
    let waited = execution.phases.waited;
    [
        (waited >= Seconds::from(1.0)).then(|| format!("waited {waited} for a sandbox")),
        outcome.prep_seconds.map(|prep| format!("prep {prep}")),
        outcome.cpu_steal_percent.map(|percent| format!("{percent}% CPU steal")),
        memory_peak_bytes.zip(memory_total_bytes).map(|(peak, total)| format!("mem peak {:.1}/{:.1} GB", gigabytes(peak), gigabytes(total))),
        oom_kills_since_last_run.filter(|&kills| kills > 0).map(|kills| format!("{kills} OOM kills since last run")),
        disk_free_bytes.map(|free| format!("disk {:.1} GB free", gigabytes(free))),
        started.then(|| "started the sandbox".to_owned()),
        outcome.retried.then(|| "ran again after a lost connection".to_owned()),
        (*pack_route == PackRoute::SignedUrl).then(|| "pack sent by signed upload".to_owned()),
        outcome.failed_step.as_ref().map(|step| format!("the {step} step failed, so the command did not run")),
        outcome.served.as_ref().filter(|served| served.capped).map(|_| "stopped by the time cap".to_owned()),
    ]
    .into_iter()
    .flatten()
}
