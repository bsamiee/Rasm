"""Record files, atomic writes, moves, copies, and paths, on drives that refuse a link, a sync or a rename as well."""

from collections.abc import Callable, Mapping
from datetime import timedelta
import errno
import os
from pathlib import Path
import shutil
import stat
import sys
import threading
from types import SimpleNamespace

from expression import Error, NOTHING, Ok, Some
import msgspec
import portalocker
import pytest

from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Count, Name
from rasm.records.files import atomic_write, copy_files, make_folder, mirror_path, move, nearest_folder, read_bytes, RecordFile, remove_file, remove_folder, Update
from rasm.testing.outcomes import refused, settled

# --- [FIXTURES] -------------------------------------------------------------------------


class _Entry(msgspec.Struct, frozen=True, kw_only=True):
    zeta: Name
    alpha: Count
    tags: Mapping[str, int] = frozendict()


_DECODER = msgspec.json.Decoder(_Entry)
_NUMBERS = msgspec.json.Decoder(tuple[int, ...])


@pytest.fixture
def answers(monkeypatch: pytest.MonkeyPatch) -> Callable[..., list[int | None]]:
    """Makes a method of `Path` answer with errors before it works again, `None` a call that works. A `late` error comes once the work is done, as from a drive that lost its answer."""

    def answering(name: str, *codes: int | None, late: bool = False) -> list[int | None]:
        method, left = getattr(Path, name), list(codes)

        def answer(*args: object, **options: object) -> object:
            code = left.pop(0) if left else None
            if code is not None and late:
                method(*args, **options)
            if code is not None:
                raise OSError(code, os.strerror(code))
            return method(*args, **options)

        monkeypatch.setattr(Path, name, answer)
        return left

    return answering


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
    reordered = _Entry(zeta="scene", alpha=3, tags={"first": 1, "second": 2})

    assert settled(store.write(initial)) == store.path
    raw = store.path.read_bytes()
    assert raw.index(expected_key_order[0]) < raw.index(expected_key_order[1])
    assert settled(store.read()) == initial
    assert settled(store.found()) == Some(initial)

    assert settled(store.write(reordered)) == store.path
    assert store.path.read_bytes() == raw

    update = settled(store.update(lambda held: Ok(msgspec.structs.replace(held, alpha=held.alpha + 4))))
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


def test_record_file_found_propagates_non_missing_unreadable_errors(tmp_path: Path) -> None:
    """`found` turns only `FileNotFoundError` into `Ok(NOTHING)` and propagates `IsADirectoryError` as `Reason.UNREADABLE`."""
    missing = RecordFile(path=tmp_path / "missing.json", decoder=_DECODER)
    refused(missing.read(), Reason.UNREADABLE, subject=str(missing.path), cause=FileNotFoundError)
    assert settled(missing.found()) == NOTHING

    folder = tmp_path / "as_dir.json"
    folder.mkdir()
    store = RecordFile(path=folder, decoder=_DECODER)
    refused(store.found(), Reason.UNREADABLE, subject=str(folder), cause=IsADirectoryError)


def test_record_file_takes_an_empty_file_as_no_record(tmp_path: Path) -> None:
    """A path claimed by a write a crash cut short holds an empty file, which the next update fills from `initial`."""
    store = RecordFile(path=tmp_path / "claimed.json", decoder=_NUMBERS)
    store.path.touch()
    assert settled(store.found()) == NOTHING
    refused(store.update(Ok), Reason.INVALID, subject=str(store.path))
    assert settled(store.update(lambda held: Ok((*held, 1)), initial=())) == Update(before=(), after=(1,))
    assert settled(store.read()) == (1,)


def test_record_file_write_without_overwrite_refuses_existing_file(tmp_path: Path) -> None:
    """`RecordFile.write` without `overwrite` writes once and refuses overwriting an existing file with `UNWRITABLE` holding `FileExistsError`."""
    store = RecordFile(path=tmp_path / "once.json", decoder=_DECODER)
    first = _Entry(zeta="first", alpha=1)
    second = _Entry(zeta="second", alpha=2)

    assert settled(store.write(first, overwrite=False)) == store.path
    refused(store.write(second, overwrite=False), Reason.UNWRITABLE, subject=str(store.path), cause=FileExistsError)
    assert settled(store.read()) == first


def test_record_file_update_keeps_every_change_of_writers_working_at_once(tmp_path: Path) -> None:
    """Sessions adding to one file read what the one before wrote, the first of them starting from `initial`."""
    store = RecordFile(path=tmp_path / "shared" / "queue.json", decoder=_NUMBERS)
    ready = threading.Barrier(6)

    def adding(session: int) -> None:
        ready.wait(10)
        for entry in range(session * 5, session * 5 + 5):
            settled(store.update(lambda held, entry=entry: Ok((*held, entry)), initial=()))

    sessions = tuple(threading.Thread(target=adding, args=(session,)) for session in range(6))
    for session in sessions:
        session.start()
    for session in sessions:
        session.join()
    assert sorted(settled(store.read())) == list(range(30))


def test_record_file_update_leaves_the_file_when_the_change_or_the_lock_refuses(tmp_path: Path) -> None:
    """A fault from the change answers as it is, one that changes nothing writes nothing, a file another process holds answers `LOCKED` once the wait ends, and a missing one needs `initial`."""
    store = RecordFile(path=tmp_path / "shared.json", decoder=_DECODER)
    refused(store.update(Ok), Reason.UNREADABLE, subject=str(store.path), cause=FileNotFoundError)
    assert not tuple(tmp_path.iterdir())

    held = _Entry(zeta="held", alpha=1)
    assert settled(store.update(Ok, initial=held)) == Update(before=held, after=held)
    written = store.path.stat()
    refusal = Fault.of(Reason.UNWRITABLE, "alpha", FileExistsError())
    assert store.update(lambda _: Error(refusal)) == Error(refusal)
    assert settled(store.update(Ok)) == Update(before=held, after=held)
    with portalocker.Lock(tmp_path / ".shared.json.lock", "ab"):
        refused(store.update(lambda _: pytest.fail("A held lock must leave the change unmade"), timeout=timedelta()), Reason.LOCKED)
    assert store.path.stat() == written


@pytest.mark.parametrize("held", [None, b"[1]"], ids=["missing", "held"])
def test_record_file_update_starts_over_when_another_machine_wrote_meanwhile(tmp_path: Path, held: bytes | None) -> None:
    """A drive that was away gives the lock to another machine, whose record the slower one must neither lose nor miss."""
    store = RecordFile(path=tmp_path / "shared.json", decoder=_NUMBERS)
    if held is not None:
        store.path.write_bytes(held)
    read = list[tuple[int, ...]]()

    def adding(record: tuple[int, ...]) -> Outcome[tuple[int, ...]]:
        read.append(record)
        if len(read) == 1:
            store.path.write_bytes(b"[7]")
        return Ok((*record, 9))

    assert settled(store.update(adding, initial=())) == Update(before=(7,), after=(7, 9))
    assert (len(read), settled(store.read())) == (2, (7, 9))
    read.clear()
    refused(store.update(adding, timeout=timedelta()), Reason.UNWRITABLE, subject=str(store.path), cause=FileExistsError)
    assert settled(store.read()) == (7,)


def test_record_file_update_counts_a_write_once_when_the_drive_lost_its_answer(tmp_path: Path, answers: Callable[..., list[int | None]]) -> None:
    """A drive that goes away right after the rename leaves the record written, and the next look finds it so."""
    store = RecordFile(path=tmp_path / "shared.json", decoder=_NUMBERS)
    settled(store.write(()))
    left = answers("replace", errno.ETIMEDOUT, late=True), answers("lstat", None, errno.EHOSTDOWN), answers("read_bytes", None, None, errno.ENETDOWN)
    assert settled(store.update(lambda held: Ok((*held, 1)))) == Update(before=(), after=(1,))
    assert (left, settled(store.read())) == (([], [], []), (1,))


@pytest.mark.parametrize(
    "method,code,reason",
    [("replace", errno.EBUSY, Reason.UNWRITABLE), ("write_bytes", errno.EIO, Reason.UNWRITABLE), ("read_bytes", errno.ETIMEDOUT, Reason.UNREADABLE)],
    ids=["reader", "write", "read"],
)
def test_record_file_update_without_a_timeout_answers_at_once(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, answers: Callable[..., list[int | None]], method: str, code: int, reason: Reason
) -> None:
    """A timer in an editor tries once and never sleeps, whether a reader holds the file or the drive is away, and the record stays whole."""
    store = RecordFile(path=tmp_path / "shared.json", decoder=_NUMBERS)
    settled(store.write((1,)))
    monkeypatch.setattr("tenacity.nap.time", SimpleNamespace(sleep=lambda _: pytest.fail("A call without a timeout must not wait")))
    left = answers(method, code, code)
    refused(store.update(lambda held: Ok((*held, 2)), timeout=timedelta()), reason, subject=str(store.path), cause=OSError)
    assert left == [code]
    left.clear()
    assert (settled(store.read()), {entry.name for entry in tmp_path.iterdir()}) == ((1,), {"shared.json", ".shared.json.lock"})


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


def test_remove_folder_takes_a_tree_and_refuses_a_file(tmp_path: Path) -> None:
    """A tree goes whole with nothing hidden left beside it, what a removal cut short left behind included, an absent one is already gone, and a file stays."""
    folder, file = tmp_path / "frames", tmp_path / "frames.json"
    (folder / "raw").mkdir(parents=True)
    (folder / "raw" / "0001.exr").write_bytes(b"pixels")
    (tmp_path / ".removed-earlier" / "raw").mkdir(parents=True)
    file.write_bytes(b"{}")
    assert settled(remove_folder(folder)) == folder
    assert settled(remove_folder(folder)) == folder
    refused(remove_folder(file), Reason.UNWRITABLE, subject=str(file), cause=NotADirectoryError)
    assert list(tmp_path.iterdir()) == [file]


def test_move_takes_a_free_path_or_a_case_rename_and_refuses_a_held_one(tmp_path: Path) -> None:
    """`move` leaves both files alone where the target is held, and renames in place when only the case differs."""
    source, target, other = (tmp_path / name for name in ("source.bin", "target.bin", "other.bin"))
    source.write_bytes(b"payload")
    assert settled(move(source, target)) == target
    assert (source.exists(), target.read_bytes()) == (False, b"payload")

    other.write_bytes(b"new")
    refused(move(other, target), Reason.UNWRITABLE, subject=str(target), cause=FileExistsError)
    assert (other.read_bytes(), target.read_bytes()) == (b"new", b"payload")

    lower = tmp_path / "case_name.txt"
    upper = lower.with_name(lower.name.upper())
    lower.write_bytes(b"renamed")
    assert settled(move(lower, upper)).read_bytes() == b"renamed"
    assert upper.name in {entry.name for entry in tmp_path.iterdir()}


def test_move_and_exclusive_write_take_a_free_path_on_a_drive_without_hard_links(tmp_path: Path, answers: Callable[..., list[int | None]]) -> None:
    """SMB drives of macOS and exFAT refuse a hard link, and a held path still keeps its file there."""
    answers("hardlink_to", *(4 * (errno.ENOTSUP,)))
    source, target = tmp_path / "source.json", tmp_path / "target.json"
    source.write_bytes(b"moved")
    assert settled(move(source, target)).read_bytes() == b"moved"
    refused(atomic_write(target, b"second", overwrite=False), Reason.UNWRITABLE, subject=str(target), cause=FileExistsError)
    assert settled(atomic_write(source, b"first", overwrite=False)).read_bytes() == b"first"
    refused(move(source, target), Reason.UNWRITABLE, subject=str(target), cause=FileExistsError)
    assert {path.name: path.read_bytes() for path in tmp_path.iterdir()} == {"source.json": b"first", "target.json": b"moved"}


def test_move_without_hard_links_leaves_the_file_another_machine_put_at_the_path(tmp_path: Path, monkeypatch: pytest.MonkeyPatch, answers: Callable[..., list[int | None]]) -> None:
    """A refused rename gives the claimed path back, and must not clean up what sits there by then."""
    source, target = tmp_path / "source.json", tmp_path / "target.json"
    source.write_bytes(b"ours")
    answers("hardlink_to", errno.ENOTSUP, errno.ENOTSUP)
    answers("replace", errno.EIO)
    refused(move(source, target), Reason.UNWRITABLE, subject=str(target), cause=OSError)
    assert [entry.name for entry in tmp_path.iterdir()] == ["source.json"]

    def outrun(_source: Path, onto: Path) -> None:
        onto.write_bytes(b"theirs")
        raise FileExistsError(errno.EEXIST, "File exists")

    monkeypatch.setattr(Path, "replace", outrun)
    refused(move(source, target), Reason.UNWRITABLE, subject=str(target), cause=FileExistsError)
    assert (source.read_bytes(), target.read_bytes()) == (b"ours", b"theirs")


@pytest.mark.parametrize("method,links", [("hardlink_to", True), ("replace", False)], ids=["link", "rename"])
def test_move_counts_when_the_drive_lost_its_answer(tmp_path: Path, answers: Callable[..., list[int | None]], method: str, *, links: bool) -> None:
    """NFS repeats a request whose answer got lost and hears that the path is taken or the file is gone, though the first one did the work."""
    source, target = tmp_path / "source.json", tmp_path / "target.json"
    source.write_bytes(b"moved")
    if not links:
        answers("hardlink_to", errno.ENOTSUP)
    answers(method, errno.EEXIST if links else errno.ENOENT, late=True)
    assert settled(move(source, target)).read_bytes() == b"moved"
    assert list(tmp_path.iterdir()) == [target]


def test_atomic_write_waits_out_a_reader_that_blocks_the_rename(tmp_path: Path, answers: Callable[..., list[int | None]]) -> None:
    """SMB drives answer `EBUSY` or `EACCES` while another machine reads the target, and any other refusal answers at once."""
    target = tmp_path / "state.json"
    target.write_bytes(b"v1")
    left = answers("replace", errno.EBUSY, errno.EACCES)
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
    monkeypatch.setattr(os, "fsync", drive)
    assert settled(atomic_write(target, b"v1")).read_bytes() == b"v1"
    monkeypatch.setattr(os, "fsync", failing)
    refused(atomic_write(target, b"v2"), Reason.UNWRITABLE, subject=str(target), cause=OSError)
    assert target.read_bytes() == b"v1"


@pytest.mark.parametrize("answer,synced", [(None, 0), (errno.ENOTSUP, 1), (errno.ENOTTY, 1)], ids=["local", "smb", "fuse"])
def test_atomic_write_on_macos_takes_a_plain_sync_where_the_drive_has_no_full_one(tmp_path: Path, monkeypatch: pytest.MonkeyPatch, answer: int | None, synced: int) -> None:
    """`F_FULLFSYNC` passes the drive cache of a local disk, and SMB drives answer `ENOTSUP` to it."""
    full, plain = list[int](), list[int]()

    def fcntl(_descriptor: int, command: int) -> None:
        full.append(command)
        if answer is not None:
            raise OSError(answer, "fcntl refused")

    monkeypatch.setattr(sys, "platform", "darwin")
    monkeypatch.setattr("rasm.records.files.fcntl", SimpleNamespace(fcntl=fcntl, F_FULLFSYNC=51), raising=False)
    monkeypatch.setattr(os, "fsync", plain.append)
    assert settled(atomic_write(tmp_path / "state.json", b"v1")).read_bytes() == b"v1"
    assert set(full) == {51}
    assert len(plain) == synced * len(full)


def test_read_bytes_opens_the_file_again_when_another_machine_replaced_it(tmp_path: Path, answers: Callable[..., list[int | None]]) -> None:
    """NFS answers `ESTALE` for a file replaced between the open and the read."""
    path = tmp_path / "state.json"
    path.write_bytes(b"new")
    answers("read_bytes", errno.ESTALE)
    assert settled(read_bytes(path)) == b"new"


def test_atomic_write_cleans_staging_folder_on_success_fault_and_exception(tmp_path: Path) -> None:
    """`atomic_write` replaces files atomically and removes its sibling staging directory after success, writer faults, or raised exceptions."""
    target = tmp_path / "state.bin"
    assert settled(atomic_write(target, b"v1")) == target
    assert (target.read_bytes(), tuple(tmp_path.iterdir())) == (b"v1", (target,))

    refusal = Fault.of(Reason.FAILED, target, "aborted")
    assert atomic_write(target, lambda stage: (stage.write_bytes(b"v2"), Error(refusal))[1]) == Error(refusal)
    assert (target.read_bytes(), tuple(tmp_path.iterdir())) == (b"v1", (target,))

    def exploding(stage: Path) -> Ok[Path]:
        stage.write_bytes(b"v3")
        raise RuntimeError("boom")

    with pytest.raises(RuntimeError, match="boom"):
        atomic_write(target, exploding)
    assert (target.read_bytes(), tuple(tmp_path.iterdir())) == (b"v1", (target,))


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

    replace = Path.replace

    def refusing(source: Path, onto: Path) -> Path:
        if (source / "new.txt").exists():
            raise OSError(errno.EIO, "rename failed")
        return replace(source, onto)

    with monkeypatch.context() as patch:
        patch.setattr(Path, "replace", refusing)
        refused(atomic_write(target, staged), Reason.UNWRITABLE, subject=str(target), cause=OSError)
    assert {file.relative_to(target): file.read_bytes() for file in target.rglob("*") if file.is_file()} == {Path("keep.txt"): b"original-root", Path("sub/nested.txt"): b"original-nested"}
    assert list(tmp_path.iterdir()) == [target]

    assert settled(atomic_write(target, staged)) == target
    assert {file.relative_to(target) for file in target.rglob("*")} == {Path("new.txt"), Path("sub")}
    assert list(tmp_path.iterdir()) == [target]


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

    held, whole = tmp_path / "out" / "copied.txt", shutil.copy2

    def interrupted(source: Path, target: Path) -> None:
        whole(source, target)
        raise OSError(errno.ENOSPC, "No space left on device")

    file_src.write_bytes(b"changed")
    with monkeypatch.context() as patch:
        patch.setattr(shutil, "copy2", interrupted)
        refused(copy_files(((file_src, held), (dir_src, dir_dst))), Reason.UNWRITABLE, cause=OSError)
    assert (held.read_bytes(), (dir_dst / "inner" / "a.txt").read_bytes()) == (b"hello", b"tree")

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


def test_nearest_folder_returns_deepest_existing_ancestor_directory(tmp_path: Path) -> None:
    """`nearest_folder` returns an existing directory itself, climbs past missing descendants, and climbs past regular files."""
    base = tmp_path / "base"
    base.mkdir()
    regular = base / "leaf.txt"
    regular.write_bytes(b"x")

    assert nearest_folder(base) == base
    assert nearest_folder(base / "missing" / "deep" / "node") == base
    assert nearest_folder(regular) == base
    assert nearest_folder(regular / "under_file") == base
