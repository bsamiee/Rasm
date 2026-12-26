use core::time::Duration;
use std::io;
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};
use std::time::Instant;

use fs_err::File;
use rasm_ssh::{Multiplexing, Target};
use serde::Serialize;
use uuid::Uuid;

use super::CommandError;
use super::session::with_session;
use crate::Context;
use crate::cli::FetchArgs;
use crate::errors::AppError;
use crate::output::{self, Named, Seconds};
use crate::pool::Pool;
use crate::runner::{EXIT_MISSING, REMOTE_STATE_DIR, SignedUpload, upload_threshold};
use crate::sync::PackRoute;
use crate::transport::{self, TransferError, shell_quote, text};

// --- [VALUES] --------------------------------------------------------------------------

const FOLDER_LIMIT: u64 = 64 << 20;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Serialize)]
struct Copied<'copy> {
    member: Named<'copy>,
    remote_path: &'copy str,
    #[serde(flatten)]
    fetched: &'copy Fetched,
    seconds: Seconds,
}

#[derive(Serialize)]
struct Fetched {
    local_path: String,
    kind: EntryKind,
    files: u64,
    bytes: u64,
    archive_bytes: u64,
    route: PackRoute,
    download_fallback: Option<String>,
}

#[derive(PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
enum EntryKind {
    Directory,
    File,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn run(ctx: &Context, args: &FetchArgs) -> Result<u8, AppError> {
    let began = Instant::now();
    let (interrupted, copied) = with_session(&Pool::open(ctx)?, args.member.as_deref(), format_args!("fetch {}", args.path), |held, _| {
        let remote = Path::new(&held.pool.project.checkout).join(&args.path).display().to_string();
        let fetched = transfer(&held.taken.target, held.pool.signed(&held.taken.member).as_ref(), &remote, &args.dest, args.merge)?;
        Ok((remote, fetched, held.taken.member.clone()))
    })?;
    match interrupted {
        Some(status) => Ok(status),
        None => copied.map(|(remote, fetched, member)| {
            let seconds = Seconds::since(began);
            let document = Copied { member: Named::from(&member), remote_path: &remote, fetched: &fetched, seconds };
            let Fetched { local_path, files, bytes, route, download_fallback, .. } = &fetched;
            ctx.out.report(document, || {
                download_fallback.iter().for_each(|reason| output::note(format_args!("the signed download failed ({reason}); fetched over SSH instead")));
                output::text(format_args!(
                    "fetched {remote} from {} to {local_path}: {files} file{}, {bytes} bytes, {seconds}{}",
                    Named::from(&member),
                    (*files != 1).then_some("s").unwrap_or_default(),
                    (*route == PackRoute::SignedUrl).then_some(" by signed download").unwrap_or_default(),
                ));
            });
            0
        }),
    }
}

fn pack_script(path: &str, archive: &str) -> String {
    format!(
        "p={}; a={}; [ -e \"$p\" ] || exit {EXIT_MISSING}; \
         [ ! -d \"$p\" ] || p=$(cd \"$p\" && pwd -L) || exit 4; \
         [ \"$p\" != / ] || {{ echo 'navgan: refusing to fetch /' >&2; exit 4; }}; \
         mkdir -p \"$(dirname \"$a\")\" && cd \"$(dirname \"$p\")\" && \
         tar -czhf \"$a\" -- \"$(basename \"$p\")\" && wc -c < \"$a\"",
        shell_quote(path),
        shell_quote(archive)
    )
}

pub(super) fn send(target: &Target, paths: &[PathBuf]) -> Result<(), AppError> {
    let packing = || TransferError::io("packing with tar");
    paths.iter().filter_map(|path| Some((path, path.parent()?, path.file_name()?))).try_for_each(|(path, parent, name)| {
        let parent_path = parent.to_string_lossy();
        let folder = shell_quote(&parent_path);
        let make = format!("{{ mkdir -p {folder} 2>/dev/null || {{ sudo -n mkdir -p {folder} && sudo -n chown \"$(id -u):$(id -g)\" {folder}; }}; }}");
        let sent = match fs_err::metadata(path).is_ok_and(|metadata| metadata.is_file()) || measured(path).is_ok_and(|(_, bytes)| bytes <= FOLDER_LIMIT) {
            true => {
                let mut pack = Command::new("tar")
                    .args(["-czhf", "-", "-C"])
                    .args([parent.as_os_str(), "--".as_ref(), name])
                    .stdin(Stdio::null())
                    .stdout(Stdio::piped())
                    .stderr(Stdio::null())
                    .spawn()
                    .map_err(packing())?;
                let unpacked = target.script(Multiplexing::Shared, &format!("{make} && tar -xzf - -C {folder}")).stdin(pack.stdout.take().map_or_else(Stdio::null, Stdio::from)).output();
                let packed = pack.wait().map_err(packing())?;
                unpacked.map_err(TransferError::io("unpacking on the sandbox"))?.status.success() && packed.success()
            }
            false => transport::run_quiet(target, &make)?.status.success(),
        };
        sent.ok_or_else(|| CommandError::SendFailed(path.clone()).into())
    })
}

pub(super) fn bring_back(target: &Target, paths: &[PathBuf]) -> Result<(), AppError> {
    paths.iter().filter_map(|path| Some((path.to_string_lossy(), path.parent()?))).try_for_each(|(path, parent)| {
        let there =
            transport::run_quiet(target, &format!("test -f {path} || {{ test -d {path} && test \"$(du -sb {path} | cut -f1)\" -le {FOLDER_LIMIT}; }}", path = shell_quote(&path)))?.status.success();
        there.then(|| transfer(target, None, &path, parent, true)).transpose().map(drop)
    })
}

fn transfer(target: &Target, signed: Option<&SignedUpload>, source: &str, dest: &Path, merge: bool) -> Result<Fetched, AppError> {
    let into_dir = fs_err::metadata(dest).is_ok_and(|metadata| metadata.is_dir());
    let parent = match into_dir {
        true => dest,
        false => dest.parent().filter(|parent| !parent.as_os_str().is_empty()).unwrap_or_else(|| Path::new(".")),
    };
    fs_err::metadata(parent).is_ok_and(|metadata| metadata.is_dir()).ok_or_else(|| CommandError::NoFolder(parent.to_owned()))?;
    let staging = tempfile::Builder::new().prefix(".boatparty-fetch-").tempdir_in(parent).map_err(TransferError::io("creating the staging folder"))?;
    let (local_archive, unpacked) = (staging.path().join("archive.tgz"), staging.path().join("entry"));

    let archive = format!("{REMOTE_STATE_DIR}/out/fetch-{}.tgz", Uuid::new_v4().simple());
    let packed = transport::run(target, &pack_script(source, &archive), Stdio::piped(), &[], "packing on the sandbox", Duration::MAX)?;
    (packed.status.code() != Some(EXIT_MISSING)).ok_or_else(|| CommandError::NoSource(source.to_owned()))?;
    let packed = succeeded(packed, || format!("packing {source} on the sandbox"))?;
    let archive_bytes = String::from_utf8_lossy(&packed.stdout).trim().parse().unwrap_or(0);
    let quoted = shell_quote(&archive);
    let (route, download_fallback) = match signed.filter(|_| archive_bytes > upload_threshold()).map(|signed| signed.provider.download_file(&signed.sandbox_id, &archive, &local_archive)) {
        Some(Ok(())) => {
            transport::run(target, &format!("rm -f {quoted}"), Stdio::null(), &[], "removing the archive", Duration::MAX)?;
            (PackRoute::SignedUrl, None)
        }
        refused => {
            let file = File::create(&local_archive).map_err(TransferError::io("writing the archive"))?;
            succeeded(transport::run(target, &format!("cat {quoted}; rc=$?; rm -f {quoted}; exit $rc"), file.into_file().into(), &[], "reading the archive", Duration::MAX)?, || {
                format!("reading {source}")
            })?;
            (PackRoute::Ssh, refused.and_then(Result::err).map(|error| AppError::from(error).message().to_owned()))
        }
    };

    fs_err::create_dir(&unpacked).map_err(TransferError::io("creating the staging folder"))?;
    let unpacking = Command::new("tar").arg("-xzf").arg(&local_archive).arg("-C").arg(&unpacked).stdin(Stdio::null()).output().map_err(TransferError::io("unpacking with tar"))?;
    succeeded(unpacking, || format!("unpacking {source}"))?;
    let entry = fs_err::read_dir(&unpacked)
        .and_then(|mut entries| entries.next().transpose())
        .map_err(TransferError::io("reading the staging folder"))?
        .ok_or_else(|| CommandError::NoSource(source.to_owned()))?;
    let local = into_dir.then(|| dest.join(entry.file_name())).unwrap_or_else(|| dest.to_owned());
    let kind = entry.file_type().is_ok_and(|kind| kind.is_dir()).then_some(EntryKind::Directory).unwrap_or(EntryKind::File);
    let held = fs_err::symlink_metadata(&local).ok().map(|held| held.is_dir());
    match (held, &kind) {
        (None, _) | (Some(false), EntryKind::File) => Ok(()),
        (Some(true), EntryKind::Directory) if merge => Ok(()),
        _ => Err(CommandError::Exists(local.clone())),
    }?;
    let entry = entry.path();
    let (files, bytes) = measured(&entry).map_err(TransferError::io("reading the fetched copy"))?;
    install(&entry, &local).map_err(|error| TransferError::io(format!("moving the fetched copy to {}", local.display()))(error))?;
    Ok(Fetched { local_path: fs_err::canonicalize(&local).unwrap_or(local).display().to_string(), kind, files, bytes, archive_bytes, route, download_fallback })
}

fn install(entry: &Path, local: &Path) -> io::Result<()> {
    match fs_err::symlink_metadata(entry)? {
        source if source.is_dir() && fs_err::symlink_metadata(local).is_ok_and(|existing| existing.is_dir()) =>
            fs_err::read_dir(entry)?.try_for_each(|child| child.and_then(|child| install(&child.path(), &local.join(child.file_name())))),
        _ => fs_err::rename(entry, local),
    }
}

fn measured(path: &Path) -> io::Result<(u64, u64)> {
    match fs_err::symlink_metadata(path)? {
        folder if folder.is_dir() => fs_err::read_dir(path)?.try_fold((0, 0), |(files, bytes), child| measured(&child?.path()).map(|(more, size)| (files + more, bytes + size))),
        file => Ok((1, file.len())),
    }
}

fn succeeded(output: Output, step: impl FnOnce() -> String) -> Result<Output, CommandError> {
    match output.status.code() {
        Some(0) => Ok(output),
        Some(255) => Err(CommandError::Unreached { step: step(), stderr: text(&output.stderr) }),
        _ => Err(CommandError::FetchFailed { step: step(), status: output.status, stderr: text(&output.stderr) }),
    }
}
