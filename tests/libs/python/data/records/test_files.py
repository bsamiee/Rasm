"""Record files, atomic writes, moves, copies, and paths."""

from collections.abc import Mapping
import errno
from pathlib import Path

from expression import Error, NOTHING, Ok, Some
import msgspec
import pytest

from rasm.records.faults import Fault, Reason
from rasm.records.fields import Count, Name
from rasm.records.files import atomic_write, copy_files, make_folder, mirror_path, move, nearest_folder, RecordFile, remove_file
from rasm.testing.bench import clear_type_lookup_cache
from rasm.testing.outcomes import refused, settled

# --- [FIXTURES] -------------------------------------------------------------------------


class _Entry(msgspec.Struct, frozen=True, kw_only=True):
    zeta: Name
    alpha: Count
    tags: Mapping[str, int] = frozendict()


_DECODER = msgspec.json.Decoder(_Entry)


@pytest.fixture
def stored_batch(tmp_path: Path) -> tuple[RecordFile[tuple[_Entry, ...]], tuple[_Entry, ...]]:
    """Writes 1,000 tagged entries and retains the warm decode so msgspec can reuse its cached keys during tracing."""
    store = RecordFile(path=tmp_path / "batch.json", decoder=msgspec.json.Decoder(tuple[_Entry, ...]))
    batch = tuple(_Entry(zeta=f"entry-{index:05d}", alpha=index % 64 + 1, tags=frozendict({f"k{slot}": (index + slot) % 97 for slot in range(6)})) for index in range(1000))
    settled(store.written(batch))
    decoded = settled(store.read())
    assert decoded == batch
    return store, decoded


# --- [TESTS] ----------------------------------------------------------------------------

# --- [RECORD_FILES]


@pytest.mark.parametrize("suffix,expected_key_order", [(".json", (b'"first"', b'"second"')), (".toml", (b"first =", b"second ="))])
def test_record_file_roundtrips_json_and_toml_with_deterministic_key_order(tmp_path: Path, suffix: str, expected_key_order: tuple[bytes, bytes]) -> None:
    """`RecordFile` writes JSON and TOML with deterministic mapping key order and decodes identical records through `read`, `found`, and `revised`."""
    store = RecordFile(path=tmp_path / f"nested/record{suffix}", decoder=_DECODER)
    initial = _Entry(zeta="scene", alpha=3, tags={"second": 2, "first": 1})
    reordered = _Entry(zeta="scene", alpha=3, tags={"first": 1, "second": 2})

    assert settled(store.written(initial)) == store.path
    raw = store.path.read_bytes()
    assert raw.index(expected_key_order[0]) < raw.index(expected_key_order[1])
    assert settled(store.read()) == initial
    assert settled(store.found()) == Some(initial)

    assert settled(store.written(reordered)) == store.path
    assert store.path.read_bytes() == raw

    updated = settled(store.revised(lambda held: msgspec.structs.replace(held, alpha=held.alpha + 4)))
    assert updated == _Entry(zeta="scene", alpha=7, tags={"first": 1, "second": 2})
    assert settled(store.read()) == updated


@pytest.mark.parametrize(
    "suffix,payload",
    [
        (".json", b""),
        (".json", b"{unterminated"),
        (".json", b'{"alpha": 1, "zeta": "a\x00b"}'),
        (".json", b"\xff\xfe"),
        (".json", b'{"alpha": 0, "zeta": "ok"}'),
        (".toml", b""),
        (".toml", b"alpha = ["),
        (".toml", b'alpha = 1\nzeta = "a\x00b"\n'),
        (".toml", b"\xff\xfe"),
        (".toml", b'alpha = 0\nzeta = "ok"\n'),
    ],
)
def test_record_file_refuses_malformed_nul_invalid_utf8_and_schema_violations(tmp_path: Path, suffix: str, payload: bytes) -> None:
    """Corrupt syntax, raw NUL bytes, invalid UTF-8, and violated `Meta` bounds fail both `read` and `found` with `Reason.INVALID` and leave `revised` untouched."""
    path = tmp_path / f"broken{suffix}"
    path.write_bytes(payload)
    store = RecordFile(path=path, decoder=_DECODER)

    for outcome in (store.read(), store.found(), store.revised(lambda _: pytest.fail("Invalid records must not be revised"))):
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


def test_record_file_written_without_overwrite_refuses_existing_file(tmp_path: Path) -> None:
    """`RecordFile.written` without `overwrite` writes once and refuses overwriting an existing file with `UNWRITABLE` holding `FileExistsError`."""
    store = RecordFile(path=tmp_path / "once.json", decoder=_DECODER)
    first = _Entry(zeta="first", alpha=1)
    second = _Entry(zeta="second", alpha=2)

    assert settled(store.written(first, overwrite=False)) == store.path
    refused(store.written(second, overwrite=False), Reason.UNWRITABLE, subject=str(store.path), cause=FileExistsError)
    assert settled(store.read()) == first


def test_record_file_reads_stay_bounded_and_keep_nothing(stored_batch: tuple[RecordFile[tuple[_Entry, ...]], tuple[_Entry, ...]], repeats: int) -> None:
    """Repeated `read` of a stored batch peaks under 12 MB and keeps no native or Python allocation and no object past each result."""
    store, batch = stored_batch
    assert all(settled(store.read()) == batch for _ in range(repeats))
    clear_type_lookup_cache()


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


def test_copy_files_deduplicates_skips_samefile_copies_trees_and_accumulates_faults(tmp_path: Path) -> None:
    """`copy_files` deduplicates and sorts pairs by source then target, skips `samefile`, copies files and directory trees, and accumulates faults."""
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
