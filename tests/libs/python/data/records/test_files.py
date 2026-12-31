"""Record files, atomic writes, moves, copies, and paths, on drives that refuse a link, a sync or a rename as well."""

from collections.abc import Callable, Mapping
from copy import replace
from datetime import timedelta
import errno
from functools import wraps
import os
from pathlib import Path
import shutil
import stat
import sys
import threading
from types import SimpleNamespace

from expression import Error, NOTHING, Ok, Some
import msgspec
import pytest

from rasm.records import files
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Count, Name
from rasm.records.files import atomic_write, copy_files, make_folder, mirror_path, move, nearest_folder, read_with, RecordFile, remove_file, remove_folder, Update
from rasm.testing.outcomes import refused, settled

# --- [TYPES] ----------------------------------------------------------------------------


class _Entry(msgspec.Struct, frozen=True, kw_only=True):
    zeta: Name
    alpha: Count
    tags: Mapping[str, int] = frozendict()


# --- [VALUES] ---------------------------------------------------------------------------

_DECODER = msgspec.json.Decoder(_Entry)
_NUMBERS = msgspec.json.Decoder(tuple[int, ...])

# --- [OPERATIONS] -----------------------------------------------------------------------


def _contents(folder: Path, /) -> dict[str, bytes | None]:
    return {entry.relative_to(folder).as_posix(): entry.read_bytes() if entry.is_file() else None for entry in folder.rglob("*")}


# --- [FIXTURES] -------------------------------------------------------------------------


def _answers[T, **P](patch: pytest.MonkeyPatch, method: Callable[P, T], /, *codes: int | None, late: bool = False) -> list[int | None]:
    """Sets the remaining replies of a path operation, `None` for success and a late failure for a drive that lost its answer after the work."""
    left = list(codes)

    @wraps(method)
    def answer(*args: P.args, **options: P.kwargs) -> T:
        code = left.pop(0) if left else None
        if code is None:
            return method(*args, **options)
        if late:
            method(*args, **options)
        raise OSError(code, os.strerror(code))

    patch.setattr(Path, answer.__name__, answer)
    return left


@pytest.fixture
def shared(tmp_path: Path) -> RecordFile[tuple[int, ...]]:
    """Give each writer a record on the same drive."""
    return RecordFile(path=tmp_path / "shared.json", decoder=_NUMBERS)


@pytest.fixture
def stored_batch(tmp_path: Path) -> tuple[RecordFile[tuple[_Entry, ...]], tuple[_Entry, ...]]:
    """Writes 1,000 tagged entries and retains the warm decode so msgspec can reuse its cached keys during tracing."""
    store = RecordFile(path=tmp_path / "batch.json", decoder=msgspec.json.Decoder(tuple[_Entry, ...]))
    batch = tuple(_Entry(zeta=f"entry-{index:05d}", alpha=index % 64 + 1, tags=frozendict({f"k{slot}": (index + slot) % 97 for slot in range(6)})) for index in range(1000))
    settled(store.write(batch))
    decoded = settled(store.read())
    assert decoded == batch
    return store, decoded


# --- [TESTS] ----------------------------------------------------------------------------

# --- [RECORD_FILES]


@pytest.mark.parametrize("suffix,expected_key_order", [(".json", (b'"first"', b'"second"')), (".toml", (b"first =", b"second ="))])
def test_record_file_roundtrips_json_and_toml_with_deterministic_key_order(tmp_path: Path, suffix: str, expected_key_order: tuple[bytes, bytes]) -> None:
    """`RecordFile` writes JSON and TOML with deterministic mapping key order and decodes identical records through `read`, `found`, and `update`."""
    store = RecordFile(path=tmp_path / f"nested/record{suffix}", decoder=_DECODER)
    initial = _Entry(zeta="scene", alpha=3, tags={"second": 2, "first": 1})
    reordered = replace(initial, tags={"first": 1, "second": 2})

    assert settled(store.write(initial)) == store.path
    raw = store.path.read_bytes()
    assert raw.index(expected_key_order[0]) < raw.index(expected_key_order[1])
    assert settled(store.read()) == initial
    assert settled(store.found()) == Some(initial)

    assert settled(store.write(reordered)) == store.path
    assert store.path.read_bytes() == raw

    update = settled(store.update(lambda held: Ok(replace(held, alpha=held.alpha + 4))))
    assert update == Update(before=reordered, after=_Entry(zeta="scene", alpha=7, tags={"first": 1, "second": 2}))
    assert settled(store.read()) == update.after


@pytest.mark.parametrize(
    "suffix,payload",
    [
        (".json", b"{unterminated"),
        (".json", b'{"alpha": 1, "zeta": "a\x00b"}'),
        (".json", b"\xff\xfe"),
        (".json", b'{"alpha": 0, "zeta": "ok"}'),
        (".toml", b"alpha = ["),
        (".toml", b'alpha = 1\nzeta = "a\x00b"\n'),
        (".toml", b"\xff\xfe"),
        (".toml", b'alpha = 0\nzeta = "ok"\n'),
    ],
)
def test_record_file_refuses_malformed_nul_invalid_utf8_and_schema_violations(tmp_path: Path, suffix: str, payload: bytes) -> None:
    """Corrupt syntax, raw NUL bytes, invalid UTF-8, and violated `Meta` bounds fail both `read` and `found` with `Reason.INVALID` and leave `update` without a change to make."""
    path = tmp_path / f"broken{suffix}"
    path.write_bytes(payload)
    store = RecordFile(path=path, decoder=_DECODER)

    for outcome in (store.read(), store.found(), store.update(lambda _: pytest.fail("An invalid record must not be updated"))):
        assert len(refused(outcome, Reason.INVALID, subject=str(path), cause=msgspec.DecodeError)) == 1
    assert path.read_bytes() == payload


@pytest.mark.parametrize("suffix", [".json", ".toml"])
def test_record_file_found_answers_nothing_for_a_missing_or_empty_file_alone(tmp_path: Path, suffix: str) -> None:
    """A path claimed by a write a crash cut short holds an empty file, which is no valid record, and which the next update fills from `initial`. A folder at the path is a fault."""
    store = RecordFile(path=tmp_path / f"claimed{suffix}", decoder=_DECODER)
    refused(store.read(), Reason.UNREADABLE, subject=str(store.path), cause=FileNotFoundError)
    assert settled(store.found()) == NOTHING

    store.path.touch()
    assert settled(store.found()) == NOTHING
    for outcome in (store.read(), store.update(lambda _: pytest.fail("An empty file holds no record to update"))):
        refused(outcome, Reason.INVALID, subject=str(store.path), cause=msgspec.DecodeError)
    assert not store.path.read_bytes()

    first = _Entry(zeta="first", alpha=1)
    assert settled(store.update(Ok, initial=first)) == Update(before=first, after=first)
    assert settled(store.read()) == first
    refused(RecordFile(path=tmp_path, decoder=_DECODER).found(), Reason.UNREADABLE, subject=str(tmp_path), cause=IsADirectoryError)


def test_record_file_update_keeps_every_change_of_writers_working_at_once(tmp_path: Path) -> None:
    """Sessions adding to one file read what the one before wrote, the first of them starting from `initial`."""
    store = RecordFile(path=tmp_path / "shared" / "queue.json", decoder=_NUMBERS)
    ready = threading.Barrier(6)

    def adding(entries: range) -> None:
        ready.wait(10)
        for entry in entries:
            settled(store.update(lambda held, entry=entry: Ok((*held, entry)), initial=()))

    entries = range(ready.parties * 5)
    sessions = tuple(threading.Thread(target=adding, args=(entries[session :: ready.parties],)) for session in range(ready.parties))
    for session in sessions:
        session.start()
    for session in sessions:
        session.join()
    assert sorted(settled(store.read())) == list(entries)


def test_record_file_update_of_a_record_that_is_gone_makes_no_folder_and_no_lock_file(tmp_path: Path) -> None:
    """A record removed with its folder stays gone where the update states no `initial`."""
    store = RecordFile(path=tmp_path / "gone" / "shared.json", decoder=_NUMBERS)
    refused(store.update(Ok), Reason.UNREADABLE, subject=str(store.path), cause=FileNotFoundError)
    assert not tuple(tmp_path.iterdir())


def test_record_file_update_starts_over_when_another_machine_wrote_meanwhile(shared: RecordFile[tuple[int, ...]]) -> None:
    """A drive that was away gives the lock to another machine, whose record the slower one must neither lose nor miss. With no time left it leaves that record alone."""
    read = list[tuple[int, ...]]()

    def adding(record: tuple[int, ...]) -> Outcome[tuple[int, ...]]:
        read.append(record)
        if len(read) == 1:
            shared.path.write_bytes(b"[7]")
        return Ok((*record, 9))

    assert settled(shared.update(adding, initial=())) == Update(before=(7,), after=(7, 9))
    assert (read, settled(shared.read())) == ([(), (7,)], (7, 9))
    read.clear()
    refused(shared.update(adding, timeout=timedelta()), Reason.UNWRITABLE, subject=str(shared.path), cause=FileExistsError)
    assert (read, settled(shared.read())) == ([(7, 9)], (7,))


def test_record_file_update_counts_a_write_once_when_the_drive_lost_its_answer(shared: RecordFile[tuple[int, ...]], monkeypatch: pytest.MonkeyPatch) -> None:
    """A drive that goes away right after the rename leaves the record written, and the next look finds it so."""
    settled(shared.write(()))
    left = _answers(monkeypatch, Path.replace, errno.ETIMEDOUT, late=True), _answers(monkeypatch, Path.lstat, None, errno.EHOSTDOWN), _answers(monkeypatch, Path.read_bytes, None, None, errno.ENETDOWN)
    assert settled(shared.update(lambda held: Ok((*held, 1)))) == Update(before=(), after=(1,))
    assert left == ([], [], [])
    assert settled(shared.read()) == (1,)


def test_record_file_update_without_a_timeout_tries_once_while_a_reader_holds_the_file(shared: RecordFile[tuple[int, ...]], monkeypatch: pytest.MonkeyPatch) -> None:
    """A timer in an editor has no time to wait for a reader, and the record stays whole."""
    settled(shared.write((1,)))
    left = _answers(monkeypatch, Path.replace, errno.EBUSY, errno.EBUSY)
    refused(shared.update(lambda held: Ok((*held, 2)), timeout=timedelta()), Reason.UNWRITABLE, subject=str(shared.path), cause=OSError)
    assert (left, settled(shared.read())) == ([errno.EBUSY], (1,))


def test_record_file_reads_stay_bounded_and_keep_nothing(stored_batch: tuple[RecordFile[tuple[_Entry, ...]], tuple[_Entry, ...]], repeated: Callable[[Callable[[], object]], None]) -> None:
    """Repeated `read` of a stored batch peaks under 12 MB and keeps no native or Python allocation and no object past each result."""
    store, batch = stored_batch

    def read() -> None:
        assert settled(store.read()) == batch

    repeated(read)


# --- [ENTRIES]


def test_make_folder_and_remove_file_cover_creation_idempotency_and_faults(tmp_path: Path) -> None:
    """`make_folder` creates nested directories idempotently and refuses a file blocking a parent; `remove_file` unlinks idempotently and refuses a directory."""
    nested = tmp_path / "a" / "b" / "c"
    assert settled(make_folder(nested)) == nested
    assert settled(make_folder(nested)) == nested

    blocker = tmp_path / "file_blocker"
    blocker.write_bytes(b"data")
    refused(make_folder(blocker / "child"), Reason.UNWRITABLE, subject=str(blocker / "child"), cause=OSError)

    assert settled(remove_file(blocker)) == blocker
    assert not blocker.exists()
    assert settled(remove_file(blocker)) == blocker

    refused(remove_file(nested), Reason.UNWRITABLE, subject=str(nested), cause=(PermissionError, IsADirectoryError))


def test_remove_folder_takes_what_a_removal_cut_short_left_beside_it(tmp_path: Path) -> None:
    """A crash between the rename and the removal leaves a hidden tree, which nothing else would find again."""
    folder = tmp_path / "frames"
    for tree in (folder / "raw", tmp_path / ".removed-earlier" / "raw"):
        tree.mkdir(parents=True)
        (tree / "0001.exr").write_bytes(b"pixels")
    assert settled(remove_folder(folder)) == folder
    assert not tuple(tmp_path.iterdir())


def test_move_renames_in_place_when_only_the_case_differs(tmp_path: Path) -> None:
    """A drive that ignores case finds the file itself at the target."""
    lower = tmp_path / "case_name.txt"
    upper = lower.with_name(lower.name.upper())
    lower.write_bytes(b"renamed")
    assert settled(move(lower, upper)).read_bytes() == b"renamed"
    assert [entry.name for entry in tmp_path.iterdir()] == [upper.name]


@pytest.mark.parametrize("refusals", [(), 4 * (errno.ENOTSUP,)], ids=["links", "no-links"])
def test_move_and_exclusive_write_take_a_free_path_alone(tmp_path: Path, monkeypatch: pytest.MonkeyPatch, refusals: tuple[int, ...]) -> None:
    """A held path keeps its file, also on SMB drives of macOS and on exFAT, which refuse a hard link."""
    _answers(monkeypatch, Path.hardlink_to, *refusals)
    source, target = (RecordFile(path=tmp_path / name, decoder=_NUMBERS) for name in ("source.json", "target.json"))
    settled(source.write((1,)))
    assert settled(move(source.path, target.path)) == target.path
    refused(target.write((2,), overwrite=False), Reason.UNWRITABLE, subject=str(target.path), cause=FileExistsError)
    assert settled(source.write((3,), overwrite=False)) == source.path
    refused(move(source.path, target.path), Reason.UNWRITABLE, subject=str(target.path), cause=FileExistsError)
    assert _contents(tmp_path) == {"source.json": b"[3]", "target.json": b"[1]"}


def test_move_without_hard_links_leaves_the_file_another_machine_put_at_the_path(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """A refused rename gives the claimed path back, and must not clean up what sits there by then."""
    source, target = tmp_path / "source.json", tmp_path / "target.json"
    source.write_bytes(b"ours")
    _answers(monkeypatch, Path.hardlink_to, errno.ENOTSUP, errno.ENOTSUP)
    _answers(monkeypatch, Path.replace, errno.EIO)
    refused(move(source, target), Reason.UNWRITABLE, subject=str(target), cause=OSError)
    assert _contents(tmp_path) == {"source.json": b"ours"}

    def outrun(_source: Path, onto: Path) -> None:
        onto.write_bytes(b"theirs")
        raise OSError(errno.EIO, "Input/output error")

    monkeypatch.setattr(Path, Path.replace.__name__, outrun)
    refused(move(source, target), Reason.UNWRITABLE, subject=str(target), cause=OSError)
    assert _contents(tmp_path) == {"source.json": b"ours", "target.json": b"theirs"}


@pytest.mark.parametrize("refusals,method,code", [((), Path.hardlink_to, errno.EEXIST), ((errno.ENOTSUP,), Path.replace, errno.ENOENT)], ids=["link", "rename"])
def test_move_counts_when_the_drive_lost_its_answer(tmp_path: Path, monkeypatch: pytest.MonkeyPatch, refusals: tuple[int, ...], method: Callable[[Path, Path], object], code: int) -> None:
    """NFS repeats a request whose answer got lost and hears that the path is taken or the file is gone, though the first one did the work."""
    source, target = tmp_path / "source.json", tmp_path / "target.json"
    source.write_bytes(b"moved")
    _answers(monkeypatch, Path.hardlink_to, *refusals)
    _answers(monkeypatch, method, code, late=True)
    assert settled(move(source, target)) == target
    assert _contents(tmp_path) == {"target.json": b"moved"}


def test_atomic_write_waits_out_a_reader_that_blocks_the_rename(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """SMB drives answer `EBUSY` or `EACCES` while another machine reads the target, and any other refusal answers at once."""
    target = tmp_path / "state.json"
    target.write_bytes(b"v1")
    left = _answers(monkeypatch, Path.replace, errno.EBUSY, errno.EACCES)
    assert (settled(atomic_write(target, b"v2")).read_bytes(), left) == (b"v2", [])
    left.extend((errno.EROFS, errno.EBUSY))
    refused(atomic_write(target, b"v3"), Reason.UNWRITABLE, subject=str(target), cause=OSError)
    assert (left, target.read_bytes()) == ([errno.EBUSY], b"v2")


def test_atomic_write_accepts_a_drive_that_syncs_no_folder_and_refuses_one_that_loses_a_file(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """Linux answers `EINVAL` for a file system without a folder sync, while a file that cannot be synced is a failed write."""
    fsync = os.fsync

    def drive(descriptor: int) -> None:
        if stat.S_ISDIR(os.fstat(descriptor).st_mode):
            raise OSError(errno.EINVAL, "Invalid argument")
        fsync(descriptor)

    def failing(_descriptor: int) -> None:
        raise OSError(errno.EIO, "Input/output error")

    target = tmp_path / "new" / "state.json"
    monkeypatch.setattr(sys, "platform", "linux")
    monkeypatch.setattr(os, fsync.__name__, drive)
    assert settled(atomic_write(target, b"v1")).read_bytes() == b"v1"
    monkeypatch.setattr(os, fsync.__name__, failing)
    refused(atomic_write(target, b"v2"), Reason.UNWRITABLE, subject=str(target), cause=OSError)
    assert target.read_bytes() == b"v1"


@pytest.mark.parametrize("answer,synced", [(None, 0), (errno.ENOTSUP, 1)], ids=["local", "smb"])
def test_atomic_write_on_macos_takes_a_plain_sync_where_the_drive_has_no_full_one(tmp_path: Path, monkeypatch: pytest.MonkeyPatch, answer: int | None, synced: int) -> None:
    """`F_FULLFSYNC` passes the drive cache of a local disk, and SMB drives answer `ENOTSUP` to it."""
    full, plain = list[int](), list[int]()

    def fcntl(_descriptor: int, command: int) -> None:
        full.append(command)
        if answer is not None:
            raise OSError(answer, "fcntl refused")

    monkeypatch.setattr(sys, "platform", "darwin")
    monkeypatch.setattr(files, fcntl.__name__, SimpleNamespace(fcntl=fcntl, F_FULLFSYNC=51), raising=False)
    monkeypatch.setattr(os, os.fsync.__name__, plain.append)
    assert settled(atomic_write(tmp_path / "state.json", b"v1")).read_bytes() == b"v1"
    assert set(full) == {51}
    assert len(plain) == synced * len(full)


def test_atomic_write_cleans_staging_folder_on_success_fault_and_exception(tmp_path: Path) -> None:
    """`atomic_write` replaces files atomically and removes its sibling staging directory after success, writer faults, or raised exceptions."""
    target = tmp_path / "state.bin"
    assert settled(atomic_write(target, b"v1")) == target
    assert _contents(tmp_path) == {"state.bin": b"v1"}

    refusal = Fault.of(Reason.FAILED, target, "aborted")

    def aborted(stage: Path) -> Outcome[Path]:
        stage.write_bytes(b"v2")
        return Error(refusal)

    assert atomic_write(target, aborted) == Error(refusal)
    assert _contents(tmp_path) == {"state.bin": b"v1"}

    def exploding(stage: Path) -> Ok[Path]:
        stage.write_bytes(b"v3")
        raise RuntimeError("boom")

    with pytest.raises(RuntimeError, match="boom"):
        atomic_write(target, exploding)
    assert _contents(tmp_path) == {"state.bin": b"v1"}


def test_atomic_write_replaces_a_folder_and_restores_it_when_the_rename_fails(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """A held folder comes back whole when the staged one cannot take its place, and no stage is left behind either way."""
    target = tmp_path / "bundle"
    (target / "sub").mkdir(parents=True)
    (target / "keep.txt").write_bytes(b"original-root")
    (target / "sub" / "nested.txt").write_bytes(b"original-nested")

    def staged(stage: Path) -> Ok[Path]:
        (stage / "sub").mkdir(parents=True)
        (stage / "new.txt").write_bytes(b"new")
        return Ok(stage)

    with monkeypatch.context() as patch:
        _answers(patch, Path.replace, None, errno.EIO)
        refused(atomic_write(target, staged), Reason.UNWRITABLE, subject=str(target), cause=OSError)
    assert _contents(tmp_path) == {"bundle": None, "bundle/keep.txt": b"original-root", "bundle/sub": None, "bundle/sub/nested.txt": b"original-nested"}

    assert settled(atomic_write(target, staged)) == target
    assert _contents(tmp_path) == {"bundle": None, "bundle/sub": None, "bundle/new.txt": b"new"}


def test_read_with_opens_the_file_again_when_another_machine_replaced_it(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """NFS answers `ESTALE` for a file replaced between the open and the read."""
    path = tmp_path / "state.json"
    path.write_bytes(b"new")
    _answers(monkeypatch, Path.read_bytes, errno.ESTALE)
    assert settled(read_with(Path.read_bytes, path)) == b"new"


def test_copy_files_deduplicates_skips_samefile_copies_trees_and_accumulates_faults(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """`copy_files` deduplicates and sorts pairs by source then target, skips `samefile`, copies files and directory trees whole, and accumulates faults."""
    file_src = tmp_path / "src.txt"
    file_src.write_bytes(b"hello")
    dir_src = tmp_path / "dir_src"
    (dir_src / "inner").mkdir(parents=True)
    (dir_src / "inner" / "a.txt").write_bytes(b"tree")

    file_dst = tmp_path / "out" / "copied.txt"
    dir_dst = tmp_path / "out" / "copied_dir"

    copied = settled(copy_files(((file_src, file_dst), (file_src, file_dst), (file_src, file_src), (dir_src, dir_dst))))
    assert copied == (dir_dst, file_dst, file_src)
    assert file_dst.read_bytes() == b"hello"
    assert file_src.read_bytes() == b"hello"
    assert (dir_dst / "inner" / "a.txt").read_bytes() == b"tree"

    def interrupted(source: Path, target: Path) -> None:
        shutil.copyfile(source, target)
        raise OSError(errno.ENOSPC, "No space left on device")

    file_src.write_bytes(b"changed")
    with monkeypatch.context() as patch:
        patch.setattr(shutil, shutil.copy2.__name__, interrupted)
        interrupted_copies = refused(copy_files(((file_src, file_dst), (dir_src, dir_dst))), Reason.UNWRITABLE, cause=OSError)
    assert tuple(fault.subject for fault in interrupted_copies) == (str(dir_dst / "inner" / "a.txt"), str(file_dst))
    assert (file_dst.read_bytes(), (dir_dst / "inner" / "a.txt").read_bytes()) == (b"hello", b"tree")

    missing_a, missing_b = tmp_path / "missing_a", tmp_path / "missing_b"
    out_a, out_b = tmp_path / "fail_a", tmp_path / "fail_b"
    faults = refused(copy_files(((missing_b, out_b), (missing_a, out_a))), Reason.UNWRITABLE, cause=FileNotFoundError)
    assert tuple((fault.reason, fault.subject) for fault in faults) == ((Reason.UNWRITABLE, str(out_a)), (Reason.UNWRITABLE, str(out_b)))


# --- [PATHS]


def test_mirror_path_collapses_traversal_without_following_symlinks(tmp_path: Path) -> None:
    """`mirror_path` collapses `..` so traversal paths stay strictly inside `root` while preserving logical symlink names rather than dereferencing targets."""
    mirror_root = tmp_path / "mirror"
    real_dir = tmp_path / "real"
    real_dir.mkdir()
    link_dir = tmp_path / "alias"
    link_dir.symlink_to(real_dir)

    assert mirror_path(mirror_root, Path("/a/b/../../../../etc/passwd")) == mirror_root / "etc" / "passwd"

    assert mirror_path(mirror_root, link_dir / "file.txt").relative_to(mirror_root).parts[-2:] == ("alias", "file.txt")


@pytest.mark.parametrize("relative", [".", "missing/deep/node", "leaf.txt", "leaf.txt/under_file"])
def test_nearest_folder_returns_deepest_existing_ancestor_directory(tmp_path: Path, relative: str) -> None:
    """`nearest_folder` returns an existing directory itself, climbs past missing descendants, and climbs past regular files."""
    base = tmp_path / "base"
    base.mkdir()
    (base / "leaf.txt").write_bytes(b"x")
    assert nearest_folder(base / relative) == base
