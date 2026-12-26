use core::time::Duration;
use std::io::{self, Write as _};
use std::path::{Path, PathBuf};
use std::process::{Command, ExitStatus, Stdio};

use rasm_files::{Publication, read_optional, write_atomic};
use rasm_processes::capture;
use tempfile::TempDir;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum KeyError {
    #[error("generating the SSH key failed")]
    Io(#[source] io::Error),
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
    read_optional(&public)
        .map_err(|source| KeyError::Read { path: public.clone(), source })?
        .map_or_else(|| publish_key(private, &public, label, limit), Ok)
        .map(|bytes| String::from_utf8_lossy(&bytes).trim().to_owned())
}

fn publish_key(private: &Path, public: &Path, label: &str, limit: Duration) -> Result<Vec<u8>, KeyError> {
    match (!fs_err::exists(private).map_err(KeyError::Io)?).then(|| generate(private, public, label, limit)).transpose()?.flatten() {
        Some(bytes) => Ok(bytes),
        None => {
            let bytes = keygen(["-y", "-P", "", "-f"], private, limit)?;
            keep_first(write_atomic(public, Publication::Create, |file| file.write_all(&bytes)))?;
            read(public)
        }
    }
}

fn generate(private: &Path, public: &Path, label: &str, limit: Duration) -> Result<Option<Vec<u8>>, KeyError> {
    let directory = private.parent().filter(|path| !path.is_empty()).unwrap_or_else(|| Path::new("."));
    let name = private.file_name().ok_or_else(|| KeyError::Io(io::ErrorKind::InvalidInput.into()))?;
    fs_err::create_dir_all(directory).map_err(KeyError::Io)?;
    let staged = TempDir::with_prefix_in(".ssh-", directory).map_err(KeyError::Io)?;
    let key = staged.path().join(name);
    keygen(["-q", "-t", "ed25519", "-N", "", "-C", label, "-f"], &key, limit)?;
    match fs_err::hard_link(&key, private) {
        Ok(()) => {
            keep_first(fs_err::hard_link(key.with_added_extension("pub"), public))?;
            read(public).map(Some)
        }
        Err(error) if error.kind() == io::ErrorKind::AlreadyExists => Ok(None),
        Err(error) => Err(KeyError::Io(error)),
    }
}

fn keep_first(published: io::Result<()>) -> Result<(), KeyError> { published.or_else(|error| (error.kind() == io::ErrorKind::AlreadyExists).ok_or(error)).map_err(KeyError::Io) }

fn read(path: &Path) -> Result<Vec<u8>, KeyError> { fs_err::read(path).map_err(|source| KeyError::Read { path: path.to_owned(), source }) }

fn keygen<const N: usize>(arguments: [&str; N], key: &Path, limit: Duration) -> Result<Vec<u8>, KeyError> {
    let mut command = Command::new("ssh-keygen");
    command.args(arguments).arg(key);
    let made = capture(command, Stdio::piped(), &[], limit).map_err(KeyError::Io)?.ok_or(KeyError::Timeout(limit))?;
    made.status.success().ok_or_else(|| KeyError::Refused { status: made.status, stderr: String::from_utf8_lossy(&made.stderr).trim().to_owned() }).map(|()| made.stdout)
}
