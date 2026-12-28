use core::mem::DropGuard;
use core::ops::ControlFlow;
use core::time::Duration;
use std::ffi::OsStr;
use std::fs::{File, Metadata};
use std::io::{self, Seek as _};
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};

use bytesize::ByteSize;
use camino::Utf8Path;
use itertools::Itertools as _;
use rasm_boat::SandboxClient;
use rasm_files::optional;
use rasm_ssh::{Multiplexing, Target};
use rasm_worktrees::{Patch, PatchOutcome, Worktree};
use serde::Serialize;
use serde_with::{DisplayFromStr, serde_as};
use tokio::time::Instant;
use uuid::Uuid;
use walkdir::WalkDir;

use super::CommandError;
use super::session::with_session;
use crate::cli::FetchArgs;
use crate::errors::AppError;
use crate::output::{self, Named, Seconds};
use crate::pool::Pool;
use crate::runner::{EXIT_MISSING, REMOTE_STATE_DIR, signed_download};
use crate::sync::PackRoute;
use crate::transport::{self, TransferError, shell_quote, text};
use crate::{Context, SERVICE};

// --- [VALUES] --------------------------------------------------------------------------

const FOLDER_LIMIT: u64 = 64 << 20;

// --- [TYPES] ---------------------------------------------------------------------------

pub(super) struct Operand<'transfer> {
    target: &'transfer Target,
    pub(super) path: &'transfer Path,
    parent: &'transfer Path,
    repo: String,
    script: String,
}

impl Drop for Operand<'_> {
    fn drop(&mut self) { transport::run_quiet(self.target, &format!("rm -rf -- {}", self.repo)).err().into_iter().for_each(output::note); }
}

#[derive(Serialize)]
struct Copied<'copy> {
    member: Named<'copy>,
    remote_path: &'copy Utf8Path,
    #[serde(flatten)]
    fetched: &'copy Fetched,
    seconds: Seconds,
}

#[serde_as]
#[derive(Serialize)]
struct Fetched {
    local_path: String,
    kind: EntryKind,
    files: u64,
    bytes: u64,
    archive_bytes: u64,
    route: PackRoute,
    #[serde_as(as = "Option<DisplayFromStr>")]
    download_fallback: Option<AppError>,
}

#[derive(Serialize)]
#[serde(rename_all = "lowercase")]
enum EntryKind {
    Directory,
    File,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn run(ctx: &Context, args: &FetchArgs) -> Result<u8, AppError> {
    let began = Instant::now();
    let (interrupted, copied) = with_session(&Pool::open(ctx)?, args.member.as_deref(), format_args!("fetch {}", args.path), |held, _| {
        let remote = Utf8Path::new(&held.pool.project.checkout).join(&args.path);
        let fetched = transfer(&held.taken.target, held.pool.sandbox(&held.taken.member).as_ref(), &remote, &args.dest, args.merge)?.ok_or_else(|| CommandError::NoSource { path: remote.clone() })?;
        Ok((remote, fetched, held.taken.member.clone()))
    })?;
    match interrupted {
        Some(status) => Ok(status),
        None => {
            let (remote, fetched, member) = copied?;
            let seconds = Seconds::since(began);
            let member = Named::from(&member);
            let document = Copied { member, remote_path: &remote, fetched: &fetched, seconds };
            let Fetched { local_path, files, bytes, route, download_fallback, .. } = &fetched;
            ctx.out.report(document, || {
                download_fallback.iter().for_each(|reason| output::note(format_args!("the signed download failed ({reason}); fetched over SSH instead")));
                let unit = match files {
                    1 => "file",
                    _ => "files",
                };
                let via = match route {
                    PackRoute::SignedUrl => " by signed download",
                    PackRoute::None | PackRoute::Ssh => "",
                };
                output::text(format_args!("fetched {remote} from {member} to {local_path}: {files} {unit}, {bytes} bytes, {seconds}{via}"));
            });
            Ok(0)
        }
    }
}

pub(super) fn send<'transfer>(target: &'transfer Target, paths: &'transfer [PathBuf], nonce: Uuid) -> Result<Vec<Operand<'transfer>>, AppError> {
    paths
        .iter()
        .filter_map(|path| Some((path, path.parent()?, path.file_name()?)))
        .enumerate()
        .map(|(index, (path, parent, name))| {
            let invalid = || CommandError::SendFailed { local: path.clone() };
            let folder = shell_quote(Utf8Path::from_path(parent).ok_or_else(invalid)?.as_str());
            let operand = shell_quote(name.to_str().ok_or_else(invalid)?);
            let make = format!("{{ mkdir -p -- {folder} 2>/dev/null || {{ sudo -n mkdir -p -- {folder} && sudo -n chown -- \"$(id -u):$(id -g)\" {folder}; }}; }}");
            let repo = format!("{REMOTE_STATE_DIR}/in/{}.{index}", nonce.simple());
            let stage = format!(
                "cd {folder} && export GIT_DIR={repo} GIT_WORK_TREE=. GIT_LITERAL_PATHSPECS=1 && \
             {{ if [ -e {operand} ] || [ -L {operand} ]; then git add -fA -- {operand}; else git rm -qrf --cached --ignore-unmatch -- {operand}; fi; }}"
            );
            let before = format!("git init -q --bare {repo} && {stage} && git write-tree > {repo}/before");
            let script = format!("{stage} && git diff --cached --binary --no-renames --no-ext-diff --no-textconv --no-color \"$(cat {repo}/before)\" -- {operand}");
            let pending = Operand { target, path, parent, repo, script };
            let sent = match optional(fs_err::metadata(path)).map_err(TransferError::io("reading the transfer source"))? {
                Some(entry) if entry.is_file() || fits(path)? => upload(target, parent, name, &format!("{make} && tar -xzf - -C {folder} && {before}")).map_err(AppError::from),
                Some(_) => Err(CommandError::DirectoryTooLarge { local: path.clone(), limit: ByteSize(FOLDER_LIMIT) }.into()),
                None => Ok(transport::run_quiet(target, &format!("{make} && {before}"))?.status.success()),
            }?;
            sent.then_some(pending).ok_or_else(|| invalid().into())
        })
        .collect()
}

impl Operand<'_> {
    pub(super) fn changes(&self, worktree: &Worktree) -> Result<Option<PatchOutcome>, AppError> {
        let patch = Patch::new(worktree, SERVICE)?.in_directory(self.parent);
        let file = patch.file.as_file().try_clone().map_err(TransferError::io("opening the path patch"))?;
        let delta = transport::run(self.target, &self.script, file.into(), &[], "receiving path changes", Duration::MAX)?;
        succeeded(delta, || format!("reading changes to {}", self.path.display()))?;
        let size = patch.file.as_file().metadata().map_err(TransferError::io("reading the patch size"))?.len();
        Ok((size > 0).then(|| patch.apply()).transpose()?)
    }
}

pub(super) fn scratch<'target>(target: &'target Target, path: &Path, nonce: Uuid) -> Result<DropGuard<String, impl FnOnce(String) + 'target>, AppError> {
    fs_err::metadata(path).map_err(TransferError::io("reading the scratch directory"))?.is_dir().ok_or_else(|| CommandError::NoFolder { parent: path.to_owned() })?;
    fits(path)?.ok_or_else(|| CommandError::DirectoryTooLarge { local: path.to_owned(), limit: ByteSize(FOLDER_LIMIT) })?;
    let folder = format!("{REMOTE_STATE_DIR}/in/{}.scratch", nonce.simple());
    let staged = DropGuard::new(folder, move |remote| {
        transport::run_quiet(target, &format!("rm -rf -- {remote}")).err().into_iter().for_each(output::note);
    });
    upload(target, path, OsStr::new("."), &format!("mkdir -p -- {0} && tar -xzf - -C {0}", *staged))?.ok_or_else(|| CommandError::SendFailed { local: path.to_owned() })?;
    Ok(staged)
}

fn fits(path: &Path) -> Result<bool, TransferError> {
    file_sizes(path, true)
        .try_fold(FOLDER_LIMIT, |left, size| match size {
            Ok(size) => left.checked_sub(size).map_or(ControlFlow::Break(Ok(false)), ControlFlow::Continue),
            Err(error) => ControlFlow::Break(Err(error)),
        })
        .break_value()
        .unwrap_or(Ok(true))
        .map_err(TransferError::io("reading the transfer size"))
}

fn upload(target: &Target, parent: &Path, name: &OsStr, unpack: &str) -> Result<bool, TransferError> {
    let packing = || TransferError::io("packing with tar");
    let (input, output) = io::pipe().map_err(TransferError::io("connecting tar to SSH"))?;
    let mut pack = Command::new("tar").args(["-czhf", "-", "--"]).arg(name).current_dir(parent).stdin(Stdio::null()).stdout(output).stderr(Stdio::null()).spawn().map_err(packing())?;
    let unpacked = target.script(Multiplexing::Shared, unpack).stdin(input).output();
    let packed = pack.wait().map_err(packing())?;
    Ok(unpacked.map_err(TransferError::io("unpacking on the sandbox"))?.status.success() && packed.success())
}

fn transfer(target: &Target, sandbox: Option<&SandboxClient>, source: &Utf8Path, dest: &Path, merge: bool) -> Result<Option<Fetched>, AppError> {
    let inspect = || TransferError::io("reading the fetch destination");
    let directory = optional(fs_err::metadata(dest)).map_err(inspect())?.filter(Metadata::is_dir).map(|_| dest);
    let parent = directory.or_else(|| dest.parent().filter(|parent| !parent.is_empty())).unwrap_or_else(|| Path::new("."));
    (directory.is_some() || optional(fs_err::metadata(parent)).map_err(inspect())?.is_some_and(|metadata| metadata.is_dir())).ok_or_else(|| CommandError::NoFolder { parent: parent.to_owned() })?;
    let mut archive = tempfile::tempfile_in(parent).map_err(TransferError::io("opening the archive"))?;
    receive(target, sandbox, source, &mut archive)?
        .map(|(route, download_fallback)| {
            let staging = tempfile::Builder::new().prefix(".fetch-").tempdir_in(parent).map_err(TransferError::io("creating the staging folder"))?;
            let archive_bytes = archive.metadata().map_err(TransferError::io("reading the archive size"))?.len();
            archive.rewind().map_err(TransferError::io("rewinding the archive"))?;
            let tar = Command::new("tar").args(["-xzf", "-", "-C"]).arg(staging.path()).stdin(archive).output().map_err(TransferError::io("unpacking with tar"))?;
            succeeded(tar, || format!("unpacking {source}"))?;
            let entry = fs_err::read_dir(staging.path())
                .and_then(|mut entries| entries.next().transpose())
                .map_err(TransferError::io("reading the staging folder"))?
                .ok_or_else(|| CommandError::NoSource { path: source.to_owned() })?;
            let local = directory.map_or_else(|| dest.to_owned(), |folder| folder.join(entry.file_name()));
            let kind = match entry.file_type().map_err(inspect())? {
                staged if staged.is_dir() => EntryKind::Directory,
                _ => EntryKind::File,
            };
            let entry = entry.path();
            let (files, bytes) = file_sizes(&entry, false)
                .try_fold((0, 0_u64), |(files, bytes), size| Ok::<_, io::Error>((files + 1, bytes.saturating_add(size?))))
                .map_err(TransferError::io("reading the fetched copy"))?;
            let publish_error = |error| AppError::from(TransferError::io(format!("moving the fetched copy to {}", local.display()))(error));
            match (&kind, optional(fs_err::symlink_metadata(&local)).map_err(inspect())?) {
                (EntryKind::Directory, Some(held)) if merge && held.is_dir() => merge_directory(&entry, &local).map_err(publish_error),
                (EntryKind::File, Some(held)) if !held.is_dir() => fs_err::rename(&entry, &local).map_err(publish_error),
                (EntryKind::Directory | EntryKind::File, None) => fs_err::rename(&entry, &local).map_err(publish_error),
                (EntryKind::Directory | EntryKind::File, Some(_)) => Err(CommandError::Exists { destination: local.clone() }.into()),
            }?;
            Ok(Fetched { local_path: fs_err::canonicalize(&local).map_err(inspect())?.display().to_string(), kind, files, bytes, archive_bytes, route, download_fallback })
        })
        .transpose()
}

fn receive(target: &Target, sandbox: Option<&SandboxClient>, source: &Utf8Path, output: &mut File) -> Result<Option<(PackRoute, Option<AppError>)>, AppError> {
    let remote = sandbox.map(|_| format!("{REMOTE_STATE_DIR}/out/fetch-{}.tgz", Uuid::new_v4().simple()));
    let quoted = remote.as_deref().map(shell_quote);
    let (operand, prepare, size, capture) = match quoted.as_deref() {
        Some(path) => (path, "trap 'code=$?; [ \"$code\" -eq 0 ] || rm -f -- \"$a\"' EXIT; mkdir -p -- \"${a%/*}\" && ", " && wc -c < \"$a\"", Stdio::piped()),
        None => ("-", "", "", output.try_clone().map_err(TransferError::io("opening the archive stream"))?.into()),
    };
    let script = format!(
        "p={}; a={operand}; [ -e \"$p\" ] || exit {EXIT_MISSING}; \
         [ ! -d \"$p\" ] || {{ cd \"$p\" && p=$PWD; }} || exit 4; \
         [ ! \"$p\" -ef / ] || {{ echo 'refusing to fetch /' >&2; exit 4; }}; \
         {prepare}d=${{p%/*}} && tar -C \"${{d:-/}}\" -czhf \"$a\" -- \"${{p##*/}}\"{size}",
        shell_quote(source.as_str()),
    );
    let packed = transport::run(target, &script, capture, &[], "packing on the sandbox", Duration::MAX);
    let missing = packed.as_ref().is_ok_and(|reply| reply.status.code() == Some(EXIT_MISSING));
    let remove_archive = |path: &str| {
        transport::run_quiet(target, &format!("rm -f -- {path}"))
            .map_err(AppError::from)
            .and_then(|ran| succeeded(ran, || format!("removing the archive for {source}")).map_err(AppError::from))
            .err()
            .into_iter()
            .for_each(output::note);
    };
    let cleanup = quoted.as_deref().filter(|_| !missing).map(|path| DropGuard::new(path, remove_archive));
    let download = |size_reply: &Output, (archive, path): (&str, &str)| {
        let expected = u64::from_ascii_bytes(size_reply.stdout.trim_ascii()).unwrap_or_else(|error| {
            tracing::warn!(error = %std::error::Report::new(&error), "could not read the archive size");
            0
        });
        match signed_download(sandbox, archive, output, expected) {
            Some(Ok(())) => Ok((PackRoute::SignedUrl, None)),
            refused => {
                output.set_len(0).and_then(|()| output.rewind()).map_err(TransferError::io("resetting the archive"))?;
                let stdout = output.try_clone().map_err(TransferError::io("opening the archive stream"))?.into();
                let stream = format!("cat -- {path}; code=$?; rm -f -- {path} && exit \"$code\"");
                let received = transport::run(target, &stream, stdout, &[], "reading the archive", Duration::MAX)?;
                succeeded(received, || format!("reading {source}"))?;
                _ = cleanup.map(DropGuard::dismiss);
                Ok((PackRoute::Ssh, refused.and_then(Result::err)))
            }
        }
    };
    let packed = packed?;
    (!missing)
        .then(|| {
            let ready = succeeded(packed, || format!("packing {source} on the sandbox"))?;
            remote.as_deref().zip(quoted.as_deref()).map_or_else(|| Ok((PackRoute::Ssh, None)), |archive| download(&ready, archive))
        })
        .transpose()
}

fn merge_directory(entry: &Path, local: &Path) -> io::Result<()> {
    fs_err::read_dir(entry)?.try_for_each(|child| {
        let child = child?;
        let dest = local.join(child.file_name());
        match child.file_type()? {
            folder if folder.is_dir() && optional(fs_err::symlink_metadata(&dest))?.is_some_and(|held| held.is_dir()) => merge_directory(&child.path(), &dest),
            _ => fs_err::rename(child.path(), dest),
        }
    })
}

fn file_sizes(path: &Path, follow_links: bool) -> impl Iterator<Item = io::Result<u64>> {
    WalkDir::new(path).follow_links(follow_links).follow_root_links(follow_links).into_iter().filter_ok(|entry| !entry.file_type().is_dir()).map(|entry| Ok(entry?.metadata()?.len()))
}

fn succeeded(output: Output, step: impl FnOnce() -> String) -> Result<Output, CommandError> {
    match output.status.code() {
        Some(0) => Ok(output),
        Some(255) => Err(CommandError::Unreached { step: step(), stderr: text(&output.stderr) }),
        _ => Err(CommandError::FetchFailed { step: step(), status: output.status, stderr: text(&output.stderr) }),
    }
}
