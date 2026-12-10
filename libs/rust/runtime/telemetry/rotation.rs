use core::num::NonZero;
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

// --- [TYPES] ---------------------------------------------------------------------------

type Identity = cfg_select! {
    unix => { (u64, u64) }
    windows => { (Option<u32>, Option<u64>) }
};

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
    identity: Identity,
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

    fn backup(&self, index: usize) -> Utf8PathBuf {
        match index {
            0 => self.path.clone(),
            index => Utf8PathBuf::from(format!("{}.{index}", self.path)),
        }
    }

    fn due(&self, held: &Metadata, bytes: u64, now: Timestamp) -> io::Result<bool> {
        let born = match held.created() {
            Ok(created) => age(created, now).map(Some),
            Err(error) if error.kind() == io::ErrorKind::Unsupported => Ok(None),
            Err(error) => Err(error),
        }?;
        Ok(held.len() > 0 && (held.len().saturating_add(bytes) > self.rotation.bytes.get() || born.is_some_and(|born| born >= *self.rotation.age)))
    }

    fn retained(&self, count: usize, now: Timestamp) -> io::Result<Vec<usize>> {
        let directory = self.path.parent().filter(|directory| !directory.as_str().is_empty()).unwrap_or_else(|| Utf8Path::new("."));
        let name = self.path.file_name().ok_or_else(|| io::Error::other("log has no file name"))?;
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
        let mut backups = named
            .map(|entry| {
                let (index, entry) = entry?;
                let modified = age(entry.metadata()?.modified()?, now)?;
                if index <= count && modified < *self.rotation.age { Ok(Some(index)) } else { fs_err::remove_file(entry.path()).map(|()| None) }
            })
            .filter_map(Result::transpose)
            .collect::<io::Result<Vec<_>>>()?;
        backups.sort_unstable();
        Ok(backups)
    }

    fn reopened(&mut self, now: Timestamp) -> io::Result<()> {
        self.file = opened(&self.path)?;
        let held = self.file.metadata()?;
        cfg_select! {
            windows =>
                if held.len() == 0 {
                    self.file.set_times(FileTimes::new().set_created(SystemTime::try_from(now).map_err(io::Error::other)?))?;
                },
            _ => {
                let _: Timestamp = now;
            }
        }
        self.identity = identity(&held);
        Ok(())
    }

    fn rotated(&mut self, now: Timestamp) -> io::Result<()> {
        let backups = self.retained(self.rotation.files.get() - 1, now)?;
        backups.into_iter().rev().chain([0]).try_for_each(|index| fs_err::rename(self.backup(index), self.backup(index + 1)))?;
        self.reopened(now)
    }
}

impl Write for RotatingFile {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        let lock = locked(&self.path)?;
        let (now, bytes) = (Timestamp::now(), buf.len().saturating_cast());
        let located = match cfg_select! {
            unix => fs_err::metadata(&self.path),
            windows => File::open(&self.path).and_then(|file| file.metadata()),
        } {
            Ok(held) => Ok(Some(identity(&held))),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
            Err(error) => Err(error),
        }?;
        if located != Some(self.identity) {
            self.reopened(now)?;
        }
        if self.due(&self.file.metadata()?, bytes, now)? {
            self.rotated(now)?;
        }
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

fn identity(file: &Metadata) -> Identity {
    cfg_select! {
        unix => (file.dev(), file.ino()),
        windows => (file.volume_serial_number(), file.file_index()),
    }
}
