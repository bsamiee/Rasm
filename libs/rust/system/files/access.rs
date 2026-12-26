use std::fs::{File, TryLockError};
use std::io;
use std::path::Path;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn read_optional(path: &Path) -> io::Result<Option<Vec<u8>>> { optional(fs_err::read(path)) }

pub fn read_text_optional(path: &Path) -> io::Result<Option<String>> { optional(fs_err::read_to_string(path)) }

pub fn lock(path: &Path) -> io::Result<File> {
    let file = lock_file(path)?;
    file.lock().map(|()| file)
}

pub fn try_lock(path: &Path) -> io::Result<Option<File>> {
    let file = lock_file(path)?;
    match file.try_lock() {
        Ok(()) => Ok(Some(file)),
        Err(TryLockError::WouldBlock) => Ok(None),
        Err(TryLockError::Error(source)) => Err(source),
    }
}

fn optional<T>(read: io::Result<T>) -> io::Result<Option<T>> {
    match read {
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
        read => read.map(Some),
    }
}

fn lock_file(path: &Path) -> io::Result<File> {
    create_parent(path)?;
    fs_err::OpenOptions::new().read(true).write(true).create(true).open(path).map(fs_err::File::into_file)
}

pub(super) fn create_parent(path: &Path) -> io::Result<&Path> {
    let parent = path.parent().filter(|parent| !parent.is_empty()).unwrap_or_else(|| Path::new("."));
    fs_err::create_dir_all(parent).map(|()| parent)
}
