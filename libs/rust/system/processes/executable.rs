use std::ffi::OsStr;
use std::os::unix::fs::MetadataExt as _;
use std::path::{Path, PathBuf};
use std::{env, io};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn paths_without_executable<'search>(search: &'search OsStr, directory: &'search Path, name: &'search OsStr, executable: &Path) -> io::Result<impl Iterator<Item = PathBuf> + use<'search>> {
    let own = fs_err::metadata(executable)?;
    let identity = (own.dev(), own.ino());
    Ok(env::split_paths(search).filter(move |folder| !fs_err::metadata(directory.join(folder).join(name)).is_ok_and(|found| (found.dev(), found.ino()) == identity)))
}
