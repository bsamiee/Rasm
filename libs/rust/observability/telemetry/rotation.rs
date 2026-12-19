use core::mem::ManuallyDrop;
use core::num::{IntErrorKind, NonZero};
#[cfg(windows)]
use std::fs::FileTimes;
use std::io::{self, Write};
#[cfg(unix)]
use std::os::unix::fs::MetadataExt as _;
#[cfg(windows)]
use std::os::windows::fs::FileTimesExt as _;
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
    lock: File,
    active: (File, FileId),
}

impl RotatingFile {
    pub fn open(directory: &Utf8Path, program: &str, rotation: Rotation) -> io::Result<Self> {
        fs_err::create_dir_all(directory)?;
        let path = directory.join(format!("{program}.log"));
        let lock = OpenOptions::new().create(true).write(true).truncate(false).open(format!("{path}.lock"))?;
        let active = locked(&lock, || {
            let active = opened(&path, None)?;
            retained(&path, rotation.files.get(), rotation.age, Timestamp::now())?;
            Ok(active)
        })?;
        Ok(Self { path, rotation, lock, active })
    }
}

impl Write for RotatingFile {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        let Self { path, rotation, lock, active } = self;
        locked(lock, || {
            let now = Timestamp::now();
            let observed = cfg_select! {
                unix => fs_err::metadata(&*path).map(|metadata| (FileId::new_inode(metadata.dev(), metadata.ino()), metadata)),
                _ => file_id::get_file_id(&*path).and_then(|identity| fs_err::metadata(&*path).map(|metadata| (identity, metadata))),
            };
            let observed = match observed {
                Ok((identity, metadata)) => Ok((identity == active.1).then_some(metadata)),
                Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
                Err(error) => Err(error),
            };
            let metadata = match observed? {
                Some(metadata) => metadata,
                None => {
                    *active = opened(path, Some(now))?;
                    active.0.metadata()?
                }
            };
            let len = metadata.len();
            let born = match metadata.created() {
                Ok(created) => age(created, now).map(Some),
                Err(error) if error.kind() == io::ErrorKind::Unsupported => Ok(None),
                Err(error) => Err(error),
            }?;
            (len > 0 && (len.saturating_add(buf.len().saturating_cast()) > rotation.bytes.get() || born.is_some_and(|born| born >= *rotation.age)))
                .then(|| {
                    let backup = |index| Utf8PathBuf::from(format!("{path}.{index}"));
                    let mut indices = retained(path, rotation.files.get() - 1, rotation.age, now)?;
                    indices.sort_unstable();
                    indices.into_iter().rev().try_for_each(|index| fs_err::rename(backup(index), backup(index + 1)))?;
                    fs_err::rename(&*path, backup(1))?;
                    *active = opened(path, Some(now))?;
                    Ok::<_, io::Error>(())
                })
                .transpose()?;
            active.0.write_all(buf).map(|()| buf.len())
        })
    }

    fn flush(&mut self) -> io::Result<()> { self.active.0.flush() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn locked<T>(lock: &File, operation: impl FnOnce() -> io::Result<T>) -> io::Result<T> {
    struct Held<'file>(&'file File);
    impl Drop for Held<'_> {
        fn drop(&mut self) { let (Ok(()) | Err(_)) = self.0.unlock(); }
    }
    lock.lock()?;
    let guard = Held(lock);
    let result = operation();
    let unlocked = ManuallyDrop::new(guard).0.unlock();
    result.and_then(|value| unlocked.map(|()| value))
}

fn retained(path: &Utf8Path, count: usize, rotation_age: Age, now: Timestamp) -> io::Result<Vec<usize>> {
    let directory = path.parent().filter(|directory| !directory.as_str().is_empty()).unwrap_or_else(|| Utf8Path::new("."));
    let prefix = format!("{}.", path.file_name().ok_or(io::ErrorKind::InvalidFilename)?);
    fs_err::read_dir(directory)?
        .map(|entry| {
            let entry = entry?;
            let name = entry.file_name();
            let suffix = name.to_str().and_then(|name| name.strip_prefix(&prefix)).filter(|suffix| matches!(suffix.as_bytes(), [b'1'..=b'9', ..]));
            let index = match suffix.map(str::parse::<usize>) {
                None => Ok(None),
                Some(Ok(index)) => Ok(Some(index)),
                Some(Err(source)) if matches!(source.kind(), IntErrorKind::InvalidDigit | IntErrorKind::PosOverflow) => Ok(None),
                Some(Err(source)) => Err(io::Error::new(io::ErrorKind::InvalidData, source)),
            }?;
            match index {
                Some(index) if index <= count && age(entry.metadata()?.modified()?, now)? < *rotation_age => Ok(Some(index)),
                Some(_) => fs_err::remove_file(entry.path()).map(|()| None),
                None => Ok(None),
            }
        })
        .filter_map(Result::transpose)
        .collect()
}

fn opened(path: &Utf8Path, now: Option<Timestamp>) -> io::Result<(File, FileId)> {
    let file = OpenOptions::new().create(true).append(true).open(path)?;
    #[cfg(windows)]
    (file.metadata()?.len() == 0)
        .then_some(now)
        .flatten()
        .map(|now| SystemTime::try_from(now).map_err(io::Error::other).and_then(|created| file.set_times(FileTimes::new().set_created(created))))
        .transpose()?;
    #[cfg(unix)]
    let (metadata, _) = (file.metadata()?, now);
    let identity = cfg_select! {
        unix => FileId::new_inode(metadata.dev(), metadata.ino()),
        _ => file_id::get_file_id(path)?,
    };
    Ok((file, identity))
}

fn age(time: SystemTime, now: Timestamp) -> io::Result<SignedDuration> { Timestamp::try_from(time).map(|time| now.duration_since(time)).map_err(io::Error::other) }
