use core::num::{IntErrorKind, NonZero};
use std::collections::BTreeMap;
use std::error::Report;
#[cfg(windows)]
use std::fs::FileTimes;
use std::fs::Metadata;
use std::io::{self, Write};
#[cfg(unix)]
use std::os::unix::fs::MetadataExt as _;
#[cfg(windows)]
use std::os::windows::fs::FileTimesExt as _;
use std::path::PathBuf;
use std::time::SystemTime;

use camino::{Utf8Path, Utf8PathBuf};
use file_id::FileId;
use fs_err::{File, OpenOptions};
use jiff::{SignedDuration, Timestamp};

// --- [MODELS] --------------------------------------------------------------------------

#[nutype::nutype(const_fn, validate(predicate = SignedDuration::is_positive), derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Deref))]
pub struct Age(SignedDuration);

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Rotation {
    pub bytes: NonZero<u64> = NonZero::new(8 << 20).unwrap(),
    pub age: Age = Age::try_new(SignedDuration::from_hours(24)).ok().unwrap(),
    pub files: NonZero<usize> = NonZero::new(7).unwrap(),
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug)]
pub struct RotatingFile {
    path: Utf8PathBuf,
    rotation: Rotation,
    lock: Option<File>,
    active: (File, FileId),
}

impl RotatingFile {
    pub fn open(directory: &Utf8Path, program: &str, rotation: Rotation) -> io::Result<Self> {
        fs_err::create_dir_all(directory)?;
        let path = directory.join(format!("{program}.log"));
        let mut lock = None;
        let active = locked(&path, &mut lock, || {
            let active = opened(&path, None)?;
            retained(&path, rotation.files.get(), rotation.age, Timestamp::now())?;
            Ok(active)
        })?;
        Ok(Self { path, rotation, lock, active })
    }
}

impl Write for RotatingFile {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> { self.write_all(buf).map(|()| buf.len()) }

    fn write_all(&mut self, buf: &[u8]) -> io::Result<()> {
        let Self { path, rotation, lock, active } = self;
        locked(path, lock, || {
            let now = Timestamp::now();
            let observed = cfg_select! {
                unix => fs_err::metadata(&*path).map(|metadata| (inode(&metadata), metadata)),
                _ => fs_err::metadata(&*path).and_then(|metadata| file_id::get_file_id(&*path).map(|id| (id, metadata))),
            };
            let metadata = match observed {
                Err(source) if source.kind() == io::ErrorKind::NotFound => None,
                outcome => Some(outcome?),
            };
            let metadata = match metadata {
                Some((id, metadata)) if id == active.1 => metadata,
                _ => {
                    *active = opened(path, Some(now))?;
                    active.0.metadata()?
                }
            };
            let len = metadata.len();
            let exceeded = len.saturating_add(buf.len().saturating_cast()) > rotation.bytes.get();
            (len > 0 && (exceeded || active_age(&metadata, now)? >= *rotation.age))
                .then(|| {
                    retained(path, rotation.files.get() - 1, rotation.age, now)?
                        .into_iter()
                        .rev()
                        .try_for_each(|(index, archive)| fs_err::rename(archive, path.with_added_extension((index + 1).to_string())))?;
                    fs_err::rename(&*path, path.with_added_extension("1"))?;
                    *active = opened(path, Some(now))?;
                    Ok::<_, io::Error>(())
                })
                .transpose()?;
            active.0.write_all(buf)
        })
    }

    fn flush(&mut self) -> io::Result<()> { self.active.0.flush() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn locked<T>(path: &Utf8Path, lock: &mut Option<File>, operation: impl FnOnce() -> io::Result<T>) -> io::Result<T> {
    let held = match lock.take() {
        Some(file) => file,
        None => OpenOptions::new().create(true).write(true).truncate(false).open(path.with_added_extension("lock"))?,
    };
    held.lock()?;
    let result = operation();
    match held.unlock() {
        Ok(()) => *lock = Some(held),
        Err(source) => {
            drop(held);
            let reported = writeln!(io::stderr().lock(), "closed log lock {path} after unlock failure: {}", Report::new(&source));
            reported.unwrap_or_else(|stderr| tracing::warn!(path = %path, error = %Report::new(&source), stderr = %Report::new(&stderr), "closed log lock after unlock failure"));
        }
    }
    result
}

fn retained(path: &Utf8Path, count: usize, rotation_age: Age, now: Timestamp) -> io::Result<BTreeMap<usize, PathBuf>> {
    let directory = path.parent().filter(|directory| !directory.as_str().is_empty()).unwrap_or_else(|| Utf8Path::new("."));
    let prefix = format!("{}.", path.file_name().ok_or(io::ErrorKind::InvalidFilename)?);
    fs_err::read_dir(directory)?
        .map(|entry| {
            let entry = entry?;
            let name = entry.file_name();
            let suffix = name.to_str().and_then(|name| name.strip_prefix(&prefix)).filter(|suffix| matches!(suffix.as_bytes(), [b'1'..=b'9', ..]));
            let index = match suffix.map(str::parse::<usize>).transpose() {
                Err(source) if matches!(source.kind(), IntErrorKind::InvalidDigit | IntErrorKind::PosOverflow) => None,
                outcome => outcome.map_err(|source| io::Error::new(io::ErrorKind::InvalidData, source))?,
            };
            match index {
                Some(index) if index <= count && age(entry.metadata()?.modified()?, now)? < *rotation_age => Ok(Some((index, entry.path()))),
                Some(_) => fs_err::remove_file(entry.path()).map(|()| None),
                None => Ok(None),
            }
        })
        .filter_map(Result::transpose)
        .collect()
}

fn opened(path: &Utf8Path, #[cfg(windows)] now: Option<Timestamp>, #[cfg(not(windows))] _: Option<Timestamp>) -> io::Result<(File, FileId)> {
    let file = OpenOptions::new().create(true).append(true).open(path)?;
    #[cfg(windows)]
    (file.metadata()?.len() == 0)
        .then_some(now)
        .flatten()
        .map(|now| SystemTime::try_from(now).map_err(io::Error::other).and_then(|created| file.set_times(FileTimes::new().set_created(created))))
        .transpose()?;
    let id = cfg_select! {
        unix => inode(&file.metadata()?),
        _ => file_id::get_file_id(path)?,
    };
    Ok((file, id))
}

#[cfg(unix)]
fn inode(metadata: &Metadata) -> FileId { FileId::new_inode(metadata.dev(), metadata.ino()) }

fn age(time: SystemTime, now: Timestamp) -> io::Result<SignedDuration> { Timestamp::try_from(time).map(|time| now.duration_since(time)).map_err(io::Error::other) }

fn active_age(metadata: &Metadata, now: Timestamp) -> io::Result<SignedDuration> {
    let created = match metadata.created() {
        Err(source) if source.kind() == io::ErrorKind::Unsupported => metadata.modified(),
        observed => observed,
    }?;
    age(created, now)
}
