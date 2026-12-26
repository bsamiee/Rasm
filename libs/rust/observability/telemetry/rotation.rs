use core::iter;
use core::num::{IntErrorKind, NonZero};
use std::collections::BTreeMap;
use std::error::Report;
#[cfg(windows)]
use std::fs::FileTimes;
use std::fs::Metadata;
use std::io::{self, Read as _, Take, Write};
#[cfg(unix)]
use std::os::unix::fs::MetadataExt as _;
#[cfg(windows)]
use std::os::windows::fs::FileTimesExt as _;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

use camino::{Utf8Path, Utf8PathBuf};
use file_id::FileId;
use fs_err::{DirEntry, File, OpenOptions};
use jiff::{SignedDuration, Timestamp};
use memchr::memmem::FinderRev;
use memchr::{memchr, memrchr};

// --- [TYPES] ---------------------------------------------------------------------------

#[nutype::nutype(const_fn, validate(predicate = SignedDuration::is_positive), derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Deref))]
pub struct Age(SignedDuration);

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Rotation {
    pub bytes: Option<NonZero<u64>> = NonZero::new(8 << 20),
    pub age: Option<Age> = Age::try_new(SignedDuration::from_hours(24)).ok(),
    pub files: Option<NonZero<usize>> = NonZero::new(7),
}

impl Rotation {
    pub fn matching_lines<T>(&self, path: &Path, needle: &[u8], mut decode: impl FnMut(&[u8]) -> Option<T>) -> io::Result<Vec<T>> {
        let finder = FinderRev::new(needle);
        let (mut buffer, mut records) = (Vec::new(), Vec::new());
        snapshot(path, self.files)?.into_iter().try_for_each(|mut file| {
            buffer.clear();
            buffer.try_reserve_exact(usize::try_from(file.limit()).map_err(|_| io::ErrorKind::OutOfMemory)?).map_err(io::Error::other)?;
            file.read_to_end(&mut buffer)?;
            match needle {
                [] => records.extend(
                    (!buffer.is_empty()).then_some(buffer.as_slice()).into_iter().flat_map(|bytes| bytes.strip_suffix(b"\n").unwrap_or(bytes).rsplit(|&byte| byte == b'\n')).filter_map(&mut decode),
                ),
                line if !line.contains(&b'\n') => records.extend(matching_lines(&finder, &buffer).filter_map(&mut decode)),
                _ => (),
            }
            Ok::<_, io::Error>(())
        })?;
        Ok(records)
    }
}

#[derive(Debug)]
pub struct RotatingFile {
    path: Utf8PathBuf,
    rotation: Rotation,
    lock: Option<File>,
    active: (File, FileId),
}

impl RotatingFile {
    pub fn open(path: Utf8PathBuf, rotation: Rotation) -> io::Result<Self> {
        path.parent().map(fs_err::create_dir_all).transpose()?;
        let mut lock = None;
        let active = locked(&path, &mut lock, || {
            let active = opened(&path, None)?;
            retained(&path, rotation, 0, Timestamp::now())?;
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
            let exceeded = len.saturating_add(buf.len().saturating_cast()) > rotation.bytes.map_or(u64::MAX, NonZero::get);
            (len > 0 && (exceeded || active_age(&metadata, now)? >= rotation.age.map_or(SignedDuration::MAX, Age::into_inner)))
                .then(|| {
                    retained(path, *rotation, 1, now)?.into_iter().rev().try_for_each(|(index, archive)| fs_err::rename(archive, path.with_added_extension((index + 1).to_string())))?;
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

fn matching_lines<'text>(finder: &FinderRev<'_>, bytes: &'text [u8]) -> impl Iterator<Item = &'text [u8]> {
    finder
        .rfind_iter(bytes)
        .scan(bytes.len(), move |before, at| {
            Some((at < *before).then(|| {
                let start = memrchr(b'\n', &bytes[..at]).map_or(0, |end| end + 1);
                let end = memchr(b'\n', &bytes[at..]).map_or(bytes.len(), |length| at + length);
                *before = start;
                &bytes[start..end]
            }))
        })
        .flatten()
}

// --- [ACCESS]

fn snapshot(path: &Path, count: Option<NonZero<usize>>) -> io::Result<Vec<Take<File>>> {
    let _lock = optional(File::open(path.with_added_extension("lock")))?.map(|file| file.lock_shared().map(|()| file)).transpose()?;
    match count {
        Some(count) => capture(path, (1..=count.get()).map(|index| path.with_added_extension(index.to_string()))),
        None => capture(path, archives(path)?.into_values().map(|entry| entry.path())),
    }
}

fn capture(path: &Path, archives: impl IntoIterator<Item = PathBuf>) -> io::Result<Vec<Take<File>>> {
    iter::once(path.to_owned())
        .chain(archives)
        .map(|file| optional(File::open(file))?.map(|file| file.metadata().map(|metadata| file.take(metadata.len()))).transpose())
        .filter_map(Result::transpose)
        .collect()
}

fn optional<T>(read: io::Result<T>) -> io::Result<Option<T>> {
    match read {
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
        read => read.map(Some),
    }
}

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
            let reported = writeln!(io::stderr().lock(), "closed file lock {path} after unlock failure: {}", Report::new(&source));
            reported.unwrap_or_else(|stderr| tracing::warn!(path = %path, error = %Report::new(&source), stderr = %Report::new(&stderr), "closed file lock after unlock failure"));
        }
    }
    result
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

// --- [RETENTION]

fn retained(path: &Utf8Path, rotation: Rotation, shift: usize, now: Timestamp) -> io::Result<BTreeMap<usize, PathBuf>> {
    let (last, limit) = (rotation.files.map_or(usize::MAX, NonZero::get).saturating_sub(shift), rotation.age.map_or(SignedDuration::MAX, Age::into_inner));
    archives(path.as_std_path())?
        .into_iter()
        .map(|(index, entry)| match index <= last && age(entry.metadata()?.modified()?, now)? < limit {
            true => Ok(Some((index, entry.path()))),
            false => fs_err::remove_file(entry.path()).map(|()| None),
        })
        .filter_map(Result::transpose)
        .collect()
}

fn archives(path: &Path) -> io::Result<BTreeMap<usize, DirEntry>> {
    let directory = path.parent().filter(|directory| !directory.is_empty()).unwrap_or_else(|| Path::new("."));
    let prefix = path.file_name().ok_or(io::ErrorKind::InvalidFilename)?.as_encoded_bytes();
    optional(fs_err::read_dir(directory))?
        .into_iter()
        .flatten()
        .map(|entry| {
            let entry = entry?;
            let name = entry.file_name();
            let digits = name.as_encoded_bytes().strip_prefix(prefix).and_then(|suffix| match suffix {
                [b'.', digits @ [b'1'..=b'9', ..]] => Some(digits),
                _ => None,
            });
            let index = match digits.map(usize::from_ascii_bytes).transpose() {
                Err(source) if matches!(source.kind(), IntErrorKind::InvalidDigit | IntErrorKind::PosOverflow) => None,
                outcome => outcome.map_err(|source| io::Error::new(io::ErrorKind::InvalidData, source))?,
            };
            Ok(index.map(|index| (index, entry)))
        })
        .filter_map(Result::transpose)
        .collect()
}

fn active_age(metadata: &Metadata, now: Timestamp) -> io::Result<SignedDuration> {
    let created = match metadata.created() {
        Err(source) if source.kind() == io::ErrorKind::Unsupported => metadata.modified(),
        observed => observed,
    }?;
    age(created, now)
}

fn age(time: SystemTime, now: Timestamp) -> io::Result<SignedDuration> { Timestamp::try_from(time).map(|time| now.duration_since(time)).map_err(io::Error::other) }
