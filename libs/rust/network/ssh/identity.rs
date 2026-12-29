use core::time::Duration;
use std::io::{self, Write as _};
use std::path::{Path, PathBuf};
use std::process::{Command, ExitStatus, Stdio};

use rasm_files::{Publication, create_parent, optional, write_atomic};
use rasm_processes::capture;
use tempfile::TempDir;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum KeyError {
    #[error("generating the SSH key failed")]
    Io(#[from] io::Error),
    #[error("reading {} failed", path.display())]
    Read { path: PathBuf, source: io::Error },
    #[error("generating the SSH key timed out after {}s", .0.as_secs())]
    Timeout(Duration),
    #[error("generating the SSH key failed ({status}): {stderr}")]
    Refused { status: ExitStatus, stderr: String },
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn ed25519(private: &Path, label: &str, limit: Duration) -> Result<String, KeyError> {
    let public = private.with_added_extension("pub");
    let unread = |source| KeyError::Read { path: public.clone(), source };
    let bytes = match optional(fs_err::read(&public)).map_err(unread)? {
        Some(bytes) => bytes,
        None => {
            (fs_err::exists(private)? || !generate(private, &public, label, limit)?)
                .then(|| {
                    let key = keygen(&["-y", "-P", ""], private, limit)?;
                    keep_first(write_atomic(&public, Publication::Create, |file| file.write_all(&key)))
                })
                .transpose()?;
            fs_err::read(&public).map_err(unread)?
        }
    };
    Ok(String::from_utf8_lossy(&bytes).trim().to_owned())
}

fn generate(private: &Path, public: &Path, label: &str, limit: Duration) -> Result<bool, KeyError> {
    let name = private.file_name().ok_or_else(|| KeyError::Io(io::ErrorKind::InvalidInput.into()))?;
    let staged = TempDir::with_prefix_in(".ssh-", create_parent(private)?)?;
    let key = staged.path().join(name);
    keygen(&["-q", "-t", "ed25519", "-N", "", "-C", label], &key, limit)?;
    let installed = keep_first(fs_err::hard_link(&key, private))?;
    installed.then(|| keep_first(fs_err::hard_link(key.with_added_extension("pub"), public))).transpose()?;
    Ok(installed)
}

fn keep_first(published: io::Result<()>) -> Result<bool, KeyError> {
    match published {
        Ok(()) => Ok(true),
        Err(error) if error.kind() == io::ErrorKind::AlreadyExists => Ok(false),
        Err(error) => Err(KeyError::Io(error)),
    }
}

fn keygen(arguments: &[&str], key: &Path, limit: Duration) -> Result<Vec<u8>, KeyError> {
    let mut command = Command::new("ssh-keygen");
    command.args(arguments).arg("-f").arg(key);
    let made = capture(command, Stdio::piped(), &[], limit)?.ok_or(KeyError::Timeout(limit))?;
    made.status.success().ok_or_else(|| KeyError::Refused { status: made.status, stderr: String::from_utf8_lossy(&made.stderr).trim().to_owned() }).map(|()| made.stdout)
}
