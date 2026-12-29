use core::iter;
use core::num::NonZero;
use core::panic::Location;
use std::collections::BTreeMap;
use std::fs::FileTimes;
use std::io::{self, Write as _};
use std::sync::Barrier;
use std::time::SystemTime;
use std::{panic, thread};

use camino::{Utf8Path, Utf8PathBuf};
use fs_err::OpenOptions;
use jiff::SignedDuration;
use rasm_telemetry::rotation::{Age, RotatingFile, Rotation};
use rstest::rstest;
use tempfile::TempDir;

use crate::directory;
use crate::errors::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[track_caller]
fn assert_contents(path: &Utf8Path, expected: &[(&str, &str)]) -> Result<(), Failure> {
    let actual = logs(path)?;
    assert_eq!(actual.iter().map(|(name, text)| (name.as_str(), text.as_str())).collect::<Vec<_>>(), expected);
    Ok(())
}

fn logs(path: &Utf8Path) -> Result<BTreeMap<String, String>, Failure> {
    let active = path.file_name().ok_or(Location::caller())?;
    fs_err::read_dir(path.parent().ok_or(Location::caller())?)?
        .map(|entry| {
            let entry = entry?;
            let name = entry.file_name().into_string().map_err(|_| Failure::Missing(Location::caller()))?;
            (name == active || name.strip_prefix(active).and_then(|suffix| suffix.strip_prefix('.')).is_some_and(|suffix| suffix.parse::<usize>().is_ok()))
                .then(|| fs_err::read_to_string(entry.path()).map(|text| (name, text)).map_err(Failure::from))
                .transpose()
        })
        .filter_map(Result::transpose)
        .collect()
}

// --- [FIXTURES] ------------------------------------------------------------------------

fn journal() -> Result<(TempDir, Utf8PathBuf), Failure> {
    let folder = directory()?;
    let path = Utf8Path::from_path(folder.path()).ok_or(Location::caller())?.join("fixture.log");
    Ok((folder, path))
}

fn rotation(bytes: u64, files: usize) -> Result<Rotation, Failure> {
    Ok(Rotation { bytes: Some(NonZero::new(bytes).ok_or(Location::caller())?), files: Some(NonZero::new(files).ok_or(Location::caller())?), .. })
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [LIMITS]

#[rstest]
#[case::negative(-1, false)]
#[case::zero(0, false)]
#[case::positive(1, true)]
fn rotation_age_requires_positive_duration(#[case] seconds: i64, #[case] accepted: bool) {
    let duration = SignedDuration::from_secs(seconds);
    assert_eq!(Age::try_new(duration).ok().map(Age::into_inner), accepted.then_some(duration));
}

#[rstest]
#[case::exact_threshold("abc\n", "def\n", &[("fixture.log", "abc\ndef\n")])]
#[case::exceeded_threshold("abc\n", "defg\n", &[("fixture.log", "defg\n"), ("fixture.log.1", "abc\n")])]
#[case::oversize_first_record("oversized\n", "x\n", &[("fixture.log", "x\n"), ("fixture.log.1", "oversized\n")])]
fn rotates_before_exceeding_size_without_splitting_a_record(#[case] first: &str, #[case] next: &str, #[case] want: &[(&str, &str)]) -> Result<(), Failure> {
    let (_folder, path) = journal()?;
    let mut file = RotatingFile::open(path.clone(), rotation(8, 3)?)?;
    file.write_all(first.as_bytes())?;
    file.write_all(next.as_bytes())?;
    assert_contents(&path, want)
}

#[test]
fn aged_active_log_is_rotated_instead_of_discarded() -> Result<(), Failure> {
    let (_folder, path) = journal()?;
    let age = Age::try_new(SignedDuration::from_nanos(1)).map_err(|_| Failure::Missing(Location::caller()))?;
    let mut file = RotatingFile::open(path.clone(), Rotation { age: Some(age), ..rotation(1024, 3)? })?;
    file.write_all(b"previous\n")?;
    let active = OpenOptions::new().write(true).open(&path)?;
    active.set_times(FileTimes::new().set_modified(SystemTime::UNIX_EPOCH))?;
    file.write_all(b"current\n")?;
    assert_contents(&path, &[("fixture.log", "current\n"), ("fixture.log.1", "previous\n")])
}

// --- [RETENTION]

#[test]
fn oldest_backup_is_removed_when_count_is_exhausted() -> Result<(), Failure> {
    let (_folder, path) = journal()?;
    let mut file = RotatingFile::open(path.clone(), rotation(3, 2)?)?;
    ["aa\n", "bb\n", "cc\n", "dd\n"].into_iter().try_for_each(|line| file.write_all(line.as_bytes()))?;
    assert_contents(&path, &[("fixture.log", "dd\n"), ("fixture.log.1", "cc\n"), ("fixture.log.2", "bb\n")])
}

#[rstest]
#[case::count(2, None, None)]
#[case::age(4, Some(SystemTime::UNIX_EPOCH), Some(("fixture.log.4", "fresh\n")))]
fn opening_expires_backups_across_gap(#[case] files: usize, #[case] expired_at: Option<SystemTime>, #[case] retained: Option<(&str, &str)>) -> Result<(), Failure> {
    let (_folder, path) = journal()?;
    fs_err::write(path.with_added_extension("1"), "keep\n")?;
    let expired = path.with_added_extension("3");
    fs_err::write(&expired, "expired\n")?;
    expired_at.into_iter().try_for_each(|modified| OpenOptions::new().write(true).open(&expired)?.set_times(FileTimes::new().set_modified(modified)))?;
    retained.into_iter().try_for_each(|(name, text)| fs_err::write(path.with_file_name(name), text))?;
    drop(RotatingFile::open(path.clone(), rotation(1024, files)?)?);
    assert_contents(&path, &iter::chain([("fixture.log", ""), ("fixture.log.1", "keep\n")], retained).collect::<Vec<_>>())
}

#[test]
fn rotation_shifts_surviving_backup_across_gap() -> Result<(), Failure> {
    let (_folder, path) = journal()?;
    fs_err::write(path.with_added_extension("3"), "older\n")?;
    let mut file = RotatingFile::open(path.clone(), rotation(4, 4)?)?;
    file.write_all(b"aaa\n")?;
    file.write_all(b"bbb\n")?;
    assert_contents(&path, &[("fixture.log", "bbb\n"), ("fixture.log.1", "aaa\n"), ("fixture.log.4", "older\n")])
}

#[rstest]
#[case::limited(Some(NonZero::<usize>::MIN), &[&b"hit hit latest"[..], &b"hit preceding"[..]])]
#[case::unlimited(None, &[&b"hit hit latest"[..], &b"hit preceding"[..], &b"hit older"[..]])]
fn folding_matching_lines_reads_the_open_generation_across_rotation(#[case] files: Option<NonZero<usize>>, #[case] expected: &[&[u8]]) -> Result<(), Failure> {
    let (_folder, path) = journal()?;
    let (previous, older, replacement) = (path.with_added_extension("1"), path.with_added_extension("3"), path.with_added_extension("new"));
    let rotation = Rotation { files, age: None, .. };
    let mut journal = RotatingFile::open(path.clone(), rotation)?;
    journal.write_all(b"noise\nhit hit latest\n")?;
    fs_err::write(&previous, b"hit preceding\n")?;
    fs_err::write(&older, b"hit older\n")?;
    fs_err::write(&replacement, b"hit concurrent\n")?;
    let mut replace = Some(|| fs_err::rename(&replacement, &previous));
    let rows = rotation.try_fold_matching_lines(path.as_std_path(), b"hit", Vec::new(), |mut rows, line| -> io::Result<_> {
        replace.take().map(|move_file| move_file()).transpose()?;
        rows.push(line.to_vec());
        Ok(rows)
    })?;
    assert_eq!(rows, expected);
    Ok(())
}

// --- [WRITERS]

#[test]
fn replaced_active_inode_is_not_written_again() -> Result<(), Failure> {
    let (_folder, path) = journal()?;
    let mut file = RotatingFile::open(path.clone(), rotation(1024, 3)?)?;
    file.write_all(b"before\n")?;
    fs_err::rename(&path, path.with_added_extension("1"))?;
    fs_err::write(&path, "external\n")?;
    file.write_all(b"after\n")?;
    assert_contents(&path, &[("fixture.log", "external\nafter\n"), ("fixture.log.1", "before\n")])
}

#[test]
fn concurrent_writers_do_not_lose_or_duplicate_records() -> Result<(), Failure> {
    let (_folder, path) = journal()?;
    let workers = [0, 1, 2, 3];
    let rows = 80;
    let bytes = 40;
    let bounds = rotation(bytes, 128)?;
    let barrier = &Barrier::new(workers.len());
    let write = |worker| -> io::Result<()> {
        let file = RotatingFile::open(path.clone(), bounds);
        barrier.wait();
        let mut file = file?;
        (0..rows).try_for_each(|row| file.write_all(format!("{worker}-{row:02}\n").as_bytes()))
    };
    thread::scope(|scope| workers.map(|worker| scope.spawn(move || write(worker))).into_iter().try_for_each(|worker| worker.join().unwrap_or_else(|failure| panic::resume_unwind(failure))))?;

    let files = logs(&path)?;
    let mut actual = files.values().flat_map(|text| text.lines()).collect::<Vec<_>>();
    actual.sort_unstable();
    let expected = workers.into_iter().flat_map(|worker| (0..rows).map(move |row| format!("{worker}-{row:02}"))).collect::<Vec<_>>();
    assert_eq!(actual, expected);
    assert!(files.values().all(|text| text.len().strict_cast::<u64>() <= bytes), "a rotation exceeded the byte limit");
    Ok(())
}
