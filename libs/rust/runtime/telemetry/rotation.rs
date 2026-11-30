use core::num::NonZero;
use core::ops::Range;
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
        let file = opened(&path)?;
        let identity = identity(&file.metadata()?);
        let held = Self { path, rotation, identity, file };
        let lock = held.locked()?;
        if located(&held.path)? == Some(held.identity) {
            held.retained(1..rotation.files.get().saturating_add(1), Timestamp::now())?;
        }
        drop(lock);
        Ok(held)
    }

    fn locked(&self) -> io::Result<File> {
        let lock = opened(&cfg_select! {
            unix => self.path.clone(),
            windows => Utf8PathBuf::from(format!("{}.lock", self.path)),
        })?;
        lock.lock().map(|()| lock)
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

    fn retained(&self, kept: Range<usize>, now: Timestamp) -> io::Result<usize> {
        let ages = (kept.start..)
            .map(|index| match fs_err::metadata(self.backup(index)) {
                Ok(held) => held.modified().and_then(|modified| age(modified, now)).map(|age| Some((index, age))),
                Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
                Err(error) => Err(error),
            })
            .map_while(Result::transpose)
            .collect::<io::Result<Vec<_>>>()?;
        let fresh = ages.iter().take_while(|&&(index, age)| kept.contains(&index) && age < *self.rotation.age).count();
        ages[fresh..].iter().try_for_each(|&(index, _)| fs_err::remove_file(self.backup(index)).or_else(|error| (error.kind() == io::ErrorKind::NotFound).ok_or(error)))?;
        Ok(fresh)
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

    fn rotated(&mut self, bytes: u64, now: Timestamp) -> io::Result<()> {
        let lock = self.locked()?;
        if located(&self.path)? == Some(self.identity) && self.due(&self.file.metadata()?, bytes, now)? {
            let shifted = self.retained(0..self.rotation.files.get(), now)?;
            (0..shifted).rev().try_for_each(|index| fs_err::rename(self.backup(index), self.backup(index + 1)))?;
        }
        let reopened = self.reopened(now);
        drop(lock);
        reopened
    }
}

impl Write for RotatingFile {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        let (now, bytes) = (Timestamp::now(), buf.len().saturating_cast());
        if located(&self.path)? != Some(self.identity) {
            self.reopened(now)?;
        }
        if self.due(&self.file.metadata()?, bytes, now)? {
            self.rotated(bytes, now)?;
        }
        self.file.write_all(buf).map(|()| buf.len())
    }

    fn flush(&mut self) -> io::Result<()> { self.file.flush() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn opened(path: &Utf8Path) -> io::Result<File> { OpenOptions::new().create(true).append(true).open(path) }

fn located(path: &Utf8Path) -> io::Result<Option<Identity>> {
    let held = cfg_select! {
        unix => fs_err::metadata(path),
        windows => File::open(path).and_then(|file| file.metadata()),
    };
    match held {
        Ok(held) => Ok(Some(identity(&held))),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error),
    }
}

fn age(time: SystemTime, now: Timestamp) -> io::Result<SignedDuration> { Timestamp::try_from(time).map(|time| now.duration_since(time)).map_err(io::Error::other) }

fn identity(file: &Metadata) -> Identity {
    cfg_select! {
        unix => (file.dev(), file.ino()),
        windows => (file.volume_serial_number(), file.file_index()),
    }
}
