#[cfg(unix)]
use core::pin::pin;
use core::time::Duration;
#[cfg(windows)]
use core::{iter, ptr, slice};
use std::ffi::{OsStr, OsString};
use std::io;
#[cfg(unix)]
use std::os::unix::ffi::{OsStrExt as _, OsStringExt as _};
#[cfg(windows)]
use std::os::windows::ffi::OsStringExt as _;
use std::path::Path;
#[cfg(unix)]
use std::process::Stdio;
use std::sync::Arc;

#[cfg(unix)]
use bstr::ByteSlice as _;
#[cfg(unix)]
use futures::FutureExt as _;
#[cfg(unix)]
use futures::future::maybe_done;
#[cfg(target_vendor = "apple")]
use futures::future::{self, OptionFuture};
#[cfg(unix)]
use nix::unistd::{Uid, User};
#[cfg(unix)]
use tokio::io::AsyncReadExt as _;
#[cfg(unix)]
use tokio::process::Command;
#[cfg(windows)]
use tokio::time::timeout;
#[cfg(unix)]
use tokio::time::timeout_at;
#[cfg(unix)]
use tokio::time::{Instant, sleep, sleep_until};
#[cfg(windows)]
use windows::Win32::Foundation::HANDLE;
#[cfg(windows)]
use windows::Win32::Security::{TOKEN_DUPLICATE, TOKEN_QUERY};
#[cfg(windows)]
use windows::Win32::System::Environment::{CreateEnvironmentBlock, DestroyEnvironmentBlock};
#[cfg(windows)]
use windows::Win32::System::Threading::{GetCurrentProcess, OpenProcessToken};
#[cfg(windows)]
use windows::core::{Owned, PCWSTR};

#[cfg(unix)]
use super::Group;
use super::ProgramError;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn search_path(environment: impl IntoIterator<Item = (impl AsRef<OsStr>, impl AsRef<OsStr>)>) -> Option<Arc<OsStr>> {
    environment
        .into_iter()
        .filter_map(|(name, value)| {
            let matches = cfg_select! {
                windows => name.as_ref().eq_ignore_ascii_case("PATH"),
                _ => name.as_ref() == "PATH",
            };
            matches.then_some(value)
        })
        .last()
        .map(|value| Arc::from(value.as_ref()))
}

#[cfg_attr(windows, expect(unsafe_code, reason = "Win32 OpenProcessToken and CreateEnvironmentBlock return raw handles and UTF-16 environment blocks"))]
pub async fn login(directory: &Path, home: &Path, limit: Duration, grace: Duration) -> Result<Vec<(OsString, OsString)>, ProgramError> {
    cfg_select! {
        unix => {{
            let deadline = sleep(limit).deadline();
            let user = Uid::effective();
            let account = timeout_at(deadline, crate::blocking(move || User::from_uid(user)))
                .await
                .map_err(io::Error::from)
                .and_then(|joined| joined.map_err(io::Error::other))
                .and_then(|resolved| resolved.map_err(io::Error::from))
                .and_then(|resolved| resolved.ok_or_else(|| io::ErrorKind::NotFound.into()))
                .map_err(|source| ProgramError { program: format!("user {user}").into(), source })?;
            let mut command = Command::new(&account.shell);
            command.env_clear().current_dir(directory);

            #[cfg(target_vendor = "apple")]
            {
                async fn printed(program: &'static str, arguments: &[&str], deadline: Instant) -> Result<String, ProgramError> {
                    timeout_at(deadline, Command::new(program).args(arguments).env_clear().stdin(Stdio::null()).kill_on_drop(true).output())
                        .await
                        .map_err(io::Error::from)
                        .flatten()
                        .and_then(|output| output.exit_ok().map_err(io::Error::other))
                        .map(|output| String::from_utf8_lossy_owned(output.stdout))
                        .map_err(|source| ProgramError { program: program.into(), source })
                }
                let desktop = (home == account.dir).then(async || {
                    let session = format!("gui/{user}");
                    let arguments = ["print", &session];
                    future::join(printed("/bin/launchctl", &arguments, deadline), printed("/usr/bin/getconf", &["DARWIN_USER_TEMP_DIR"], deadline)).await
                });
                OptionFuture::from(desktop).await.into_iter().try_for_each(|(service, temporary)| {
                    let (service, temporary) = (service?, temporary?);
                    let variables = service.lines().map(str::trim).skip_while(|&line| line != "environment = {").skip(1).take_while(|&line| line != "}").filter_map(|line| line.split_once(" => "));
                    command.envs(variables).env("TMPDIR", temporary.trim_end());
                    Ok::<(), ProgramError>(())
                })?
            };

            command.env("HOME", home).env("SHELL", &account.shell).envs([("USER", &account.name), ("LOGNAME", &account.name)]);
            shell(command, deadline, grace).await
        }}
        windows => {{
            _ = (directory, home, grace);
            let read = crate::blocking(|| {
                let (mut token, mut block) = (HANDLE::default(), ptr::null_mut());
                unsafe { OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY | TOKEN_DUPLICATE, &raw mut token) }?;
                let token = unsafe { Owned::new(token) };
                unsafe { CreateEnvironmentBlock(&raw mut block, Some(*token), false) }?;

                let at = |start: *const u16| unsafe { slice::from_raw_parts(start, PCWSTR(start).len()) };
                let variables = iter::successors(Some(at(block.cast_const().cast())), |held| (!held.is_empty()).then(|| at(unsafe { held.as_ptr_range().end.add(1) })))
                    .filter_map(|entry| {
                        let separator = entry.get(1..)?.iter().position(|&unit| unit == u16::from(b'='))? + 1;
                        Some((OsString::from_wide(&entry[..separator]), OsString::from_wide(&entry[separator + 1..])))
                    })
                    .collect();

                unsafe { DestroyEnvironmentBlock(block) }?;
                Ok::<_, io::Error>(variables)
            });
            timeout(limit, read).await.map_err(io::Error::from).and_then(|joined| joined.map_err(io::Error::other)).flatten().map_err(|source| ProgramError { program: "user".into(), source })
        }}
    }
}

#[cfg(unix)]
pub async fn shell(mut command: Command, deadline: Instant, grace: Duration) -> Result<Vec<(OsString, OsString)>, ProgramError> {
    let program = command.as_std().get_program().to_owned();
    let removed = command.as_std().get_envs().filter(|(_, value)| value.is_none()).map(|(key, _)| key.to_owned()).collect::<std::collections::HashSet<_>>();
    let (captured, start) = try bikeshed io::Result<(Vec<u8>, usize)> {
        (deadline > Instant::now()).ok_or(io::ErrorKind::TimedOut)?;
        command.args(["-i", "-l", "-c", "printf '\\0\\0'; exec /usr/bin/env -0"]).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null());
        let mut expiry = pin!(maybe_done(sleep_until(deadline)));
        let mut child = Group::spawn(command, grace)?;
        let mut stdout = child.stdout().take().ok_or(io::ErrorKind::BrokenPipe)?;
        let mut bytes = Vec::new();
        let reaped = child.reap(grace, expiry.as_mut().map(|()| Duration::ZERO), stdout.read_to_end(&mut bytes)).await;
        expiry.take_output().is_none().ok_or(io::ErrorKind::TimedOut)?;
        let (status, read) = reaped?;
        read.ok_or(io::ErrorKind::TimedOut)??;
        status.exit_ok().map_err(io::Error::other)?;
        let marker = bytes.rfind(b"\0\0").ok_or(io::ErrorKind::InvalidData)?;
        (bytes, marker + 2)
    }
    .map_err(|source| ProgramError { program, source })?;

    Ok(captured[start..]
        .split(|&byte| byte == 0)
        .filter_map(|entry| entry.split_once(|&byte| byte == b'='))
        .filter(|(key, _)| !removed.contains(OsStr::from_bytes(key)))
        .map(|entry| <[_; 2]>::from(entry).map(|text| OsString::from_vec(text.to_vec())).into())
        .collect())
}
