use core::num::NonZero;
use std::collections::BTreeSet;
#[cfg(windows)]
use std::fs::FileTimes;
use std::fs::Metadata;
use std::io::{self, Write};
#[cfg(unix)]
use std::os::unix::fs::MetadataExt as _;
#[cfg(windows)]
use std::os::windows::fs::{FileTimesExt as _, MetadataExt as _};
use std::time::SystemTime;

use camino::{Utf8Path, Utf8PathBuf};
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
    identity: (Option<u64>, Option<u64>),
    file: File,
}

impl RotatingFile {
    pub fn open(directory: &Utf8Path, program: &str, rotation: Rotation) -> io::Result<Self> {
        fs_err::create_dir_all(directory)?;
        let path = directory.join(format!("{program}.log"));
        let lock = locked(&path)?;
        let file = opened(&path)?;
        let identity = identity(&file.metadata()?);
        let held = Self { path, rotation, identity, file };
        drop(held.retained(rotation.files.get(), Timestamp::now())?);
        drop(lock);
        Ok(held)
    }

    fn retained(&self, count: usize, now: Timestamp) -> io::Result<BTreeSet<usize>> {
        let directory = self.path.parent().filter(|directory| !directory.as_str().is_empty()).unwrap_or_else(|| Utf8Path::new("."));
        let name = self.path.file_name().ok_or(io::ErrorKind::InvalidFilename)?;
        let prefix = format!("{name}.");
        let named = fs_err::read_dir(directory)?
            .map(|entry| {
                let entry = entry?;
                let index = entry.file_name().to_str().and_then(|file| file.strip_prefix(&prefix)).and_then(|suffix| match suffix.as_bytes() {
                    [head @ b'1'..=b'9', tail @ ..] => tail.iter().try_fold(usize::from(head - b'0'), |total, byte| match byte {
                        b'0'..=b'9' => total.checked_mul(10)?.checked_add(usize::from(byte - b'0')),
                        _ => None,
                    }),
                    _ => None,
                });
                Ok::<_, io::Error>(index.map(|index| (index, entry)))
            })
            .filter_map(Result::transpose);
        named
            .map(|entry| {
                let (index, entry) = entry?;
                let modified = age(entry.metadata()?.modified()?, now)?;
                (index <= count && modified < *self.rotation.age).then_some(Some(index)).map_or_else(|| fs_err::remove_file(entry.path()).map(|()| None), Ok)
            })
            .filter_map(Result::transpose)
            .collect()
    }

    fn reopened(&mut self, now: Timestamp) -> io::Result<()> {
        self.file = opened(&self.path)?;
        let held = self.file.metadata()?;
        cfg_select! {
            windows => {
                (held.len() == 0).then(|| SystemTime::try_from(now).map_err(io::Error::other).and_then(|created| self.file.set_times(FileTimes::new().set_created(created)))).transpose()?;
            }
            _ => {
                let _: Timestamp = now;
            }
        }
        self.identity = identity(&held);
        Ok(())
    }

    fn rotated(&mut self, now: Timestamp) -> io::Result<()> {
        let backup = |index: usize| match index {
            0 => self.path.clone(),
            index => Utf8PathBuf::from(format!("{}.{index}", self.path)),
        };
        self.retained(self.rotation.files.get() - 1, now)?.into_iter().rev().chain([0]).try_for_each(|index| fs_err::rename(backup(index), backup(index + 1)))?;
        self.reopened(now)
    }
}

impl Write for RotatingFile {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        let lock = locked(&self.path)?;
        let (now, bytes) = (Timestamp::now(), buf.len().saturating_cast::<u64>());
        let located = match cfg_select! {
            unix => fs_err::metadata(&self.path),
            windows => File::open(&self.path).and_then(|file| file.metadata()),
        } {
            Ok(held) => Ok(Some(identity(&held))),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
            Err(error) => Err(error),
        }?;
        (located != Some(self.identity)).then(|| self.reopened(now)).transpose()?;
        let held = self.file.metadata()?;
        let born = match held.created() {
            Ok(created) => age(created, now).map(Some),
            Err(error) if error.kind() == io::ErrorKind::Unsupported => Ok(None),
            Err(error) => Err(error),
        }?;
        (held.len() > 0 && (held.len().saturating_add(bytes) > self.rotation.bytes.get() || born.is_some_and(|born| born >= *self.rotation.age))).then(|| self.rotated(now)).transpose()?;
        let written = self.file.write_all(buf).map(|()| buf.len());
        drop(lock);
        written
    }

    fn flush(&mut self) -> io::Result<()> { self.file.flush() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn locked(path: &Utf8Path) -> io::Result<File> {
    let lock = opened(&Utf8PathBuf::from(format!("{path}.lock")))?;
    lock.lock().map(|()| lock)
}

fn opened(path: &Utf8Path) -> io::Result<File> { OpenOptions::new().create(true).append(true).open(path) }

fn age(time: SystemTime, now: Timestamp) -> io::Result<SignedDuration> { Timestamp::try_from(time).map(|time| now.duration_since(time)).map_err(io::Error::other) }

fn identity(file: &Metadata) -> (Option<u64>, Option<u64>) {
    cfg_select! {
        unix => (Some(file.dev()), Some(file.ino())),
        windows => (file.volume_serial_number().map(u64::from), file.file_index()),
    }
}
