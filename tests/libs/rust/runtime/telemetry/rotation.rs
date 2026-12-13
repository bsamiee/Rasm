use core::num::NonZero;
use std::collections::{BTreeMap, BinaryHeap};
use std::ffi::OsString;
use std::fs::FileTimes;
use std::io::{self, Write as _};
use std::panic;
use std::sync::Barrier;
use std::thread;
use std::time::SystemTime;

use camino::Utf8Path;
use fs_err::OpenOptions;
use jiff::SignedDuration;
use rasm_telemetry::rotation::{Age, RotatingFile, Rotation};
use rstest::rstest;

use crate::{Failure, Missing, directory, utf8};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn rotation(bytes: u64, files: usize) -> Result<Rotation, Failure> {
    Ok(Rotation { bytes: NonZero::new(bytes).ok_or(Failure::Missing(Missing::PositiveSize))?, files: NonZero::new(files).ok_or(Failure::Missing(Missing::PositiveCount))?, .. })
}

fn logs(path: &Utf8Path) -> Result<BTreeMap<String, String>, Failure> {
    fs_err::read_dir(path)?
        .map(|entry| {
            let entry = entry?;
            let name = entry.file_name().into_string().map_err(|_: OsString| Failure::Missing(Missing::Utf8LogName))?;
            (name == "fixture.log" || name.strip_prefix("fixture.log.").is_some_and(|suffix| suffix.parse::<usize>().is_ok()))
                .then(|| fs_err::read_to_string(entry.path()).map(|text| (name, text)).map_err(Failure::from))
                .transpose()
        })
        .filter_map(Result::transpose)
        .collect()
}

#[rstest]
#[case::negative(-1, false)]
#[case::zero(0, false)]
#[case::positive(1, true)]
fn rotation_age_requires_positive_duration(#[case] seconds: i64, #[case] accepted: bool) {
    let age = Age::try_new(SignedDuration::from_secs(seconds));
    assert_eq!(age.as_ref().map(|age| **age).ok(), accepted.then_some(SignedDuration::from_secs(seconds)));
}

#[rstest]
#[case::exact_threshold("abc\n", "def\n", BTreeMap::from([("fixture.log".to_owned(), "abc\ndef\n".to_owned())]))]
#[case::exceeded_threshold("abc\n", "defg\n", BTreeMap::from([("fixture.log".to_owned(), "defg\n".to_owned()), ("fixture.log.1".to_owned(), "abc\n".to_owned())]))]
#[case::oversize_first_record("oversized\n", "x\n", BTreeMap::from([("fixture.log".to_owned(), "x\n".to_owned()), ("fixture.log.1".to_owned(), "oversized\n".to_owned())]))]
fn rotates_before_exceeding_size_without_splitting_a_record(#[case] first: &str, #[case] next: &str, #[case] want: BTreeMap<String, String>) -> Result<(), Failure> {
    let folder = directory()?;
    let path = utf8(&folder)?;
    let mut file = RotatingFile::open(path, "fixture", rotation(8, 3)?)?;
    file.write_all(first.as_bytes())?;
    file.write_all(next.as_bytes())?;
    assert_eq!(logs(path)?, want);
    Ok(())
}

#[test]
fn oldest_backup_is_removed_when_count_is_exhausted() -> Result<(), Failure> {
    let folder = directory()?;
    let path = utf8(&folder)?;
    let mut file = RotatingFile::open(path, "fixture", rotation(3, 2)?)?;
    ["aa\n", "bb\n", "cc\n", "dd\n"].into_iter().try_for_each(|line| file.write_all(line.as_bytes()))?;
    assert_eq!(logs(path)?, BTreeMap::from([("fixture.log".to_owned(), "dd\n".to_owned()), ("fixture.log.1".to_owned(), "cc\n".to_owned()), ("fixture.log.2".to_owned(), "bb\n".to_owned())]));
    Ok(())
}

#[test]
fn aged_active_log_is_rotated_instead_of_discarded() -> Result<(), Failure> {
    let folder = directory()?;
    let path = utf8(&folder)?;
    let age = Age::try_new(SignedDuration::from_nanos(1)).map_err(|_| Failure::Missing(Missing::PositiveAge))?;
    let mut file = RotatingFile::open(path, "fixture", Rotation { age, ..rotation(1024, 3)? })?;
    file.write_all(b"previous\n")?;
    let active = OpenOptions::new().write(true).open(path.join("fixture.log"))?;
    active.set_times(FileTimes::new().set_modified(SystemTime::UNIX_EPOCH))?;
    file.write_all(b"current\n")?;
    assert_eq!(logs(path)?, BTreeMap::from([("fixture.log".to_owned(), "current\n".to_owned()), ("fixture.log.1".to_owned(), "previous\n".to_owned())]));
    Ok(())
}

#[test]
fn opening_expires_backups_beyond_count_even_after_gap() -> Result<(), Failure> {
    let folder = directory()?;
    let path = utf8(&folder)?;
    fs_err::write(path.join("fixture.log.1"), "keep\n")?;
    fs_err::write(path.join("fixture.log.3"), "expired by count\n")?;
    drop(RotatingFile::open(path, "fixture", rotation(1024, 2)?)?);
    assert_eq!(logs(path)?, BTreeMap::from([("fixture.log".to_owned(), String::new()), ("fixture.log.1".to_owned(), "keep\n".to_owned())]));
    Ok(())
}

#[test]
fn opening_expires_old_backups_without_expiring_fresh_ones_after_gap() -> Result<(), Failure> {
    let folder = directory()?;
    let path = utf8(&folder)?;
    fs_err::write(path.join("fixture.log.1"), "keep\n")?;
    fs_err::write(path.join("fixture.log.3"), "old\n")?;
    OpenOptions::new().write(true).open(path.join("fixture.log.3"))?.set_times(FileTimes::new().set_modified(SystemTime::UNIX_EPOCH))?;
    fs_err::write(path.join("fixture.log.4"), "fresh\n")?;
    drop(RotatingFile::open(path, "fixture", rotation(1024, 4)?)?);
    assert_eq!(logs(path)?, BTreeMap::from([("fixture.log".to_owned(), String::new()), ("fixture.log.1".to_owned(), "keep\n".to_owned()), ("fixture.log.4".to_owned(), "fresh\n".to_owned())]));
    Ok(())
}

#[test]
fn replaced_active_inode_is_not_written_again() -> Result<(), Failure> {
    let folder = directory()?;
    let path = utf8(&folder)?;
    let mut file = RotatingFile::open(path, "fixture", rotation(1024, 3)?)?;
    file.write_all(b"before\n")?;
    fs_err::rename(path.join("fixture.log"), path.join("fixture.log.1"))?;
    fs_err::write(path.join("fixture.log"), "external\n")?;
    file.write_all(b"after\n")?;
    assert_eq!(logs(path)?, BTreeMap::from([("fixture.log".to_owned(), "external\nafter\n".to_owned()), ("fixture.log.1".to_owned(), "before\n".to_owned())]));
    Ok(())
}

#[test]
fn concurrent_writers_do_not_lose_or_duplicate_records() -> Result<(), Failure> {
    let folder = directory()?;
    let path = utf8(&folder)?;
    let bounds = rotation(40, 128)?;
    let barrier = Barrier::new(4);
    thread::scope(|scope| {
        let writers = (0..4)
            .map(|worker| {
                let barrier = &barrier;
                scope.spawn(move || -> io::Result<()> {
                    let file = RotatingFile::open(path, "fixture", bounds);
                    barrier.wait();
                    let mut file = file?;
                    (0..80).try_for_each(|row| file.write_all(format!("{worker}-{row:02}\n").as_bytes()))
                })
            })
            .collect::<Vec<_>>();
        writers.into_iter().try_for_each(|worker| worker.join().unwrap_or_else(|failure| panic::resume_unwind(failure)))
    })?;
    let files = logs(path)?;
    let actual = files.values().flat_map(|text| text.lines().map(str::to_owned)).collect::<BinaryHeap<_>>().into_sorted_vec();
    let expected = (0..4).flat_map(|worker| (0..80).map(move |row| format!("{worker}-{row:02}"))).collect::<Vec<_>>();
    assert_eq!(actual, expected);
    assert!(files.values().all(|text| text.len() <= 40), "a rotation exceeded the byte limit");
    Ok(())
}

#[test]
fn rotation_shifts_surviving_backup_across_gap() -> Result<(), Failure> {
    let folder = directory()?;
    let path = utf8(&folder)?;
    fs_err::write(path.join("fixture.log.3"), "older\n")?;
    let mut file = RotatingFile::open(path, "fixture", rotation(4, 4)?)?;
    file.write_all(b"aaa\n")?;
    file.write_all(b"bbb\n")?;
    assert_eq!(logs(path)?, BTreeMap::from([("fixture.log".to_owned(), "bbb\n".to_owned()), ("fixture.log.1".to_owned(), "aaa\n".to_owned()), ("fixture.log.4".to_owned(), "older\n".to_owned())]));
    Ok(())
}
