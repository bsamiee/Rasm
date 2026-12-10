"""Record files, atomic file and directory commits, no-clobber moves, file copies, framed BLAKE2b content hashes, and mirror paths."""

from collections.abc import Mapping
from datetime import datetime, timedelta, timezone, UTC
import hashlib
from pathlib import Path

import cbor2
from expression import Error, NOTHING, Ok, Some
from hypothesis import given, strategies
import msgspec
import numpy as np
import pytest

from rasm_records import committed, content_hash, ContentHash, Count, existing, Fault, files_copied, folder_made, mirrored, Name, no_clobber_move, Outcome, read, Reason, RecordFile, removed
from rasm_testing import settled

# --- [MODELS] ---------------------------------------------------------------------------


class _Entry(msgspec.Struct, frozen=True, kw_only=True):
    zeta: Name
    alpha: Count
    tags: Mapping[str, int] = frozendict()


class _ScopeA:
    class Inner:
        pass


class _ScopeB:
    pass


class _Provider(msgspec.Struct, frozen=True, kw_only=True):
    __name__: str
    __version__: str


# --- [CONSTANTS] ------------------------------------------------------------------------

_DECODER = msgspec.json.Decoder(_Entry)

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [RECORD_FILES]


@pytest.mark.parametrize("suffix,expected_key_order", [(".json", (b'"first"', b'"second"')), (".toml", (b"first =", b"second ="))])
def test_record_file_roundtrips_json_and_toml_with_deterministic_key_order(tmp_path: Path, suffix: str, expected_key_order: tuple[bytes, bytes]) -> None:
    """`RecordFile` writes JSON and TOML with deterministic mapping key order and decodes identical records through `read`, `found`, and `revised`."""
    store = RecordFile(path=tmp_path / f"nested/record{suffix}", decoder=_DECODER)
    initial = _Entry(zeta="scene", alpha=3, tags={"second": 2, "first": 1})
    reordered = _Entry(zeta="scene", alpha=3, tags={"first": 1, "second": 2})

    assert settled(store.found()) == NOTHING
    assert settled(store.written(initial)) == store.path
    raw = settled(read(store.path))
    assert raw.index(expected_key_order[0]) < raw.index(expected_key_order[1])
    assert settled(store.read()) == initial
    assert settled(store.found()) == Some(initial)

    assert settled(store.written(reordered)) == store.path
    assert settled(read(store.path)) == raw

    updated = settled(store.revised(lambda held: msgspec.structs.replace(held, alpha=held.alpha + 4)))
    assert updated == _Entry(zeta="scene", alpha=7, tags={"first": 1, "second": 2})
    assert settled(store.read()) == updated


@pytest.mark.parametrize(
    "suffix,payload",
    [
        (".json", b""),
        (".json", b"{unterminated"),
        (".json", b"\x00"),
        (".json", b'{"alpha": 1, "zeta": "a\x00b"}'),
        (".json", b"\xff\xfe"),
        (".json", b'{"alpha": 0, "zeta": "ok"}'),
        (".json", b'{"alpha": 1, "zeta": ""}'),
        (".toml", b""),
        (".toml", b"alpha = ["),
        (".toml", b"\x00"),
        (".toml", b'alpha = 1\nzeta = "a\x00b"\n'),
        (".toml", b"\xff\xfe"),
        (".toml", b'alpha = 0\nzeta = "ok"\n'),
        (".toml", b'alpha = 1\nzeta = ""\n'),
    ],
)
def test_record_file_refuses_malformed_nul_invalid_utf8_and_schema_violations(tmp_path: Path, suffix: str, payload: bytes) -> None:
    """Corrupt syntax, raw NUL bytes, invalid UTF-8, and violated `Meta` bounds fail both `read` and `found` with `Reason.INVALID` and leave `revised` untouched."""
    path = tmp_path / f"broken{suffix}"
    path.write_bytes(payload)
    store = RecordFile(path=path, decoder=_DECODER)

    outcomes: tuple[Outcome[object], ...] = (store.read(), store.found(), store.revised(lambda held: held))
    for outcome in outcomes:
        match outcome:
            case Error((Fault(reason=Reason.INVALID, cause=msgspec.DecodeError()),)):
                pass
            case other:
                pytest.fail(f"Expected INVALID DecodeError fault, got {other!r}")
    assert path.read_bytes() == payload


def test_record_file_found_propagates_non_missing_unreadable_errors(tmp_path: Path) -> None:
    """`found` turns only `FileNotFoundError` into `Ok(NOTHING)` and propagates `IsADirectoryError` as `Reason.UNREADABLE`."""
    missing = RecordFile(path=tmp_path / "missing.json", decoder=_DECODER)
    match missing.read():
        case Error((Fault(reason=Reason.UNREADABLE, cause=FileNotFoundError()),)):
            pass
        case other:
            pytest.fail(f"Expected UNREADABLE FileNotFoundError, got {other!r}")
    assert settled(missing.found()) == NOTHING

    folder = tmp_path / "as_dir.json"
    folder.mkdir()
    store = RecordFile(path=folder, decoder=_DECODER)
    match store.found():
        case Error((Fault(reason=Reason.UNREADABLE, cause=IsADirectoryError()),)):
            pass
        case found_outcome:
            pytest.fail(f"Expected UNREADABLE IsADirectoryError, got {found_outcome!r}")


def test_record_file_written_with_no_clobber_refuses_existing_file(tmp_path: Path) -> None:
    """`RecordFile.written` with `place=no_clobber_move` writes once and refuses overwriting an existing file with `UNWRITABLE` holding `FileExistsError`."""
    store = RecordFile(path=tmp_path / "once.json", decoder=_DECODER)
    first = _Entry(zeta="first", alpha=1)
    second = _Entry(zeta="second", alpha=2)

    assert settled(store.written(first, place=no_clobber_move)) == store.path
    match store.written(second, place=no_clobber_move):
        case Error((Fault(reason=Reason.UNWRITABLE, cause=FileExistsError()),)):
            pass
        case other:
            pytest.fail(f"Expected UNWRITABLE FileExistsError, got {other!r}")
    assert settled(store.read()) == first


# --- [ATOMIC_WRITES]


def test_folder_made_and_removed_cover_creation_idempotency_and_faults(tmp_path: Path) -> None:
    """`folder_made` creates nested directories idempotently and refuses a file blocking a parent; `removed` unlinks idempotently and refuses a directory."""
    nested = tmp_path / "a" / "b" / "c"
    assert settled(folder_made(nested)) == nested
    assert settled(folder_made(nested)) == nested

    blocker = tmp_path / "file_blocker"
    blocker.write_bytes(b"data")
    match folder_made(blocker / "child"):
        case Error((Fault(reason=Reason.UNWRITABLE, cause=OSError()),)):
            pass
        case other:
            pytest.fail(f"Expected UNWRITABLE OSError, got {other!r}")

    assert settled(removed(blocker)) == blocker
    assert not blocker.exists()
    assert settled(removed(blocker)) == blocker

    match removed(nested):
        case Error((Fault(reason=Reason.UNWRITABLE, cause=PermissionError() | IsADirectoryError()),)):
            pass
        case other:
            pytest.fail(f"Expected UNWRITABLE PermissionError or IsADirectoryError, got {other!r}")


def test_no_clobber_move_moves_absent_refuses_existing_and_allows_case_rename(tmp_path: Path) -> None:
    """`no_clobber_move` moves onto an absent target, raises `FileExistsError` without overwriting a distinct file, and supports in-place case renames."""
    source = tmp_path / "source.bin"
    target = tmp_path / "target.bin"
    source.write_bytes(b"payload")
    no_clobber_move(source, target)
    assert not source.exists()
    assert target.read_bytes() == b"payload"

    other = tmp_path / "other.bin"
    other.write_bytes(b"new")
    with pytest.raises(FileExistsError):
        no_clobber_move(other, target)
    assert (other.read_bytes(), target.read_bytes()) == (b"new", b"payload")

    lower = tmp_path / "case_name.txt"
    upper = tmp_path / "CASE_NAME.txt"
    lower.write_bytes(b"renamed")
    no_clobber_move(lower, upper)
    assert upper.read_bytes() == b"renamed"
    assert any(entry.name == "CASE_NAME.txt" for entry in tmp_path.iterdir())


def test_committed_cleans_staging_folder_on_success_fault_and_exception(tmp_path: Path) -> None:
    """`committed` replaces files atomically and removes its sibling staging directory after success, writer faults, or raised exceptions."""
    target = tmp_path / "state.bin"
    assert settled(committed(target, b"v1")) == target
    assert target.read_bytes() == b"v1"
    assert list(tmp_path.iterdir()) == [target]

    refusal = Fault.of(Reason.FAILED, target, "aborted")
    assert committed(target, lambda stage: (stage.write_bytes(b"v2"), Error(refusal))[1]) == Error(refusal)
    assert target.read_bytes() == b"v1"
    assert list(tmp_path.iterdir()) == [target]

    def exploding(stage: Path) -> Ok[Path]:
        stage.write_bytes(b"v3")
        raise RuntimeError("boom")

    with pytest.raises(RuntimeError, match="boom"):
        committed(target, exploding)
    assert target.read_bytes() == b"v1"
    assert list(tmp_path.iterdir()) == [target]


def test_committed_replaces_directory_and_rolls_back_prior_on_place_failure(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """Replacing an existing directory swaps it aside and restores the original tree verbatim if the second rename fails, leaving zero staging residue."""
    target = tmp_path / "bundle"
    (target / "sub").mkdir(parents=True)
    (target / "keep.txt").write_bytes(b"original-root")
    (target / "sub" / "nested.txt").write_bytes(b"original-nested")

    def stage_tree(stage: Path, marker: bytes) -> Ok[Path]:
        (stage / "sub").mkdir(parents=True)
        (stage / "new.txt").write_bytes(marker)
        return Ok(stage)

    saw_swapped_aside = False

    def failing_place(stage: Path, dest: Path) -> None:
        nonlocal saw_swapped_aside
        saw_swapped_aside = not dest.exists() and stage.is_dir()
        raise OSError("simulated rename failure")

    monkeypatch.setattr(committed, "__kwdefaults__", {"place": failing_place})
    outcome = committed(target, lambda stage: stage_tree(stage, b"failed"))
    monkeypatch.undo()

    assert saw_swapped_aside
    match outcome:
        case Error((Fault(reason=Reason.UNWRITABLE, cause=OSError()),)):
            pass
        case other:
            pytest.fail(f"Expected UNWRITABLE OSError after rollback, got {other!r}")
    assert (target / "keep.txt").read_bytes() == b"original-root"
    assert (target / "sub" / "nested.txt").read_bytes() == b"original-nested"
    assert not (target / "new.txt").exists()
    assert list(tmp_path.iterdir()) == [target]

    assert settled(committed(target, lambda stage: stage_tree(stage, b"committed"))) == target
    assert (target / "new.txt").read_bytes() == b"committed"
    assert not (target / "keep.txt").exists()
    assert list(tmp_path.iterdir()) == [target]


def test_files_copied_deduplicates_skips_samefile_copies_trees_and_accumulates_faults(tmp_path: Path) -> None:
    """`files_copied` deduplicates pairs, returns targets in sorted order, skips `samefile`, copies both files and directory trees, and accumulates faults across failures."""
    file_src = tmp_path / "src.txt"
    file_src.write_bytes(b"hello")
    dir_src = tmp_path / "dir_src"
    (dir_src / "inner").mkdir(parents=True)
    (dir_src / "inner" / "a.txt").write_bytes(b"tree")

    file_dst = tmp_path / "out" / "copied.txt"
    dir_dst = tmp_path / "out" / "copied_dir"

    copied = settled(files_copied(((file_src, file_dst), (file_src, file_dst), (file_src, file_src), (dir_src, dir_dst))))
    assert copied == (dir_dst, file_dst, file_src)
    assert file_dst.read_bytes() == b"hello"
    assert file_src.read_bytes() == b"hello"
    assert (dir_dst / "inner" / "a.txt").read_bytes() == b"tree"

    missing_a, missing_b = tmp_path / "missing_a", tmp_path / "missing_b"
    out_a, out_b = tmp_path / "fail_a", tmp_path / "fail_b"
    match files_copied(((missing_b, out_b), (missing_a, out_a))):
        case Error((Fault(reason=Reason.UNWRITABLE, subject=first_subject), Fault(reason=Reason.UNWRITABLE, subject=second_subject))):
            assert (first_subject, second_subject) == (str(out_a), str(out_b))
        case other:
            pytest.fail(f"Expected two ordered UNWRITABLE faults, got {other!r}")


# --- [CONTENT_HASH]


def test_content_hash_matches_independent_framed_blake2b_oracle() -> None:
    """`content_hash` produces a valid 16-byte `ContentHash` matching an independent length-framed CBOR + BLAKE2b reference calculation."""
    provider = _Provider(__name__="pkg", __version__="1.2.3")
    record = {"b": 2, "a": 1}
    array = np.array([[1, 2], [3, 4]], dtype=np.int32)
    digest = content_hash(_ScopeA, record, arrays=(array,), providers=(provider,))

    assert msgspec.convert(digest, ContentHash) == digest

    expected = hashlib.blake2b((1 + 1 + 2 * 1 + 1).to_bytes(4, "big"), digest_size=16)
    for frame in (
        cbor2.dumps(("_ScopeA", 1, 1, 1)),
        cbor2.dumps({"a": 1, "b": 2}, canonical=True),
        cbor2.dumps(("<i8", (2, 2))),
        array.astype("<i8", order="C").tobytes(),
        cbor2.dumps(("pkg", "1.2.3")),
    ):
        expected.update(len(frame).to_bytes(8, "big"))
        expected.update(frame)
    assert digest == expected.digest()


def test_content_hash_distinguishes_scopes_providers_framing_and_naive_vs_aware_datetimes() -> None:
    """`content_hash` separates distinct scopes, providers, record boundaries, and naive vs timezone-aware datetimes while unifying canonical key orders and byte buffer types."""
    p1 = _Provider(__name__="pkg", __version__="1.0")
    p2 = _Provider(__name__="pkg", __version__="2.0")
    p3 = _Provider(__name__="other", __version__="1.0")

    assert content_hash(_ScopeA, "x") != content_hash(_ScopeB, "x")
    assert content_hash(_ScopeA, "x") != content_hash(_ScopeA.Inner, "x")
    assert content_hash(_ScopeA, "a", "bc") != content_hash(_ScopeA, "ab", "c")
    assert content_hash(_ScopeA, b"a", b"bc") != content_hash(_ScopeA, b"ab", b"c")
    assert content_hash(_ScopeA, ("a", "b")) != content_hash(_ScopeA, "a", "b")
    assert content_hash(_ScopeA, providers=(p1,)) != content_hash(_ScopeA, providers=(p2,))
    assert content_hash(_ScopeA, providers=(p1,)) != content_hash(_ScopeA, providers=(p3,))
    assert content_hash(_ScopeA, providers=(p1, p2)) != content_hash(_ScopeA, providers=(p2, p1))

    assert content_hash(_ScopeA, {"a": 1, "b": 2}) == content_hash(_ScopeA, {"b": 2, "a": 1})
    assert content_hash(_ScopeA, b"abc") == content_hash(_ScopeA, bytearray(b"abc")) == content_hash(_ScopeA, memoryview(b"xxabcxx")[2:5])

    aware_utc = datetime(2025, 5, 1, 12, 0, tzinfo=UTC)
    aware_offset = datetime(2025, 5, 1, 14, 0, tzinfo=timezone(timedelta(hours=2)))
    naive = aware_utc.replace(tzinfo=None)
    assert content_hash(_ScopeA, aware_utc) != content_hash(_ScopeA, naive)
    assert content_hash(_ScopeA, aware_utc) != content_hash(_ScopeA, aware_offset)


@given(
    rows=strategies.integers(min_value=2, max_value=6),
    cols=strategies.integers(min_value=2, max_value=6),
    values=strategies.lists(strategies.integers(min_value=-1000, max_value=1000), min_size=36, max_size=36),
)
def test_content_hash_is_invariant_across_c_order_f_order_sliced_views_and_endianness(rows: int, cols: int, values: list[int]) -> None:
    """Arrays with identical logical values and shapes hash identically across C-order, Fortran-order, reversed/strided non-contiguous slices, and big/little endianness."""
    base = np.array(values[: rows * cols], dtype=np.int32).reshape(rows, cols)
    c_order = np.ascontiguousarray(base)
    f_order = np.asfortranarray(base)
    big_endian = base.astype(">i4")

    padded = np.zeros((rows * 2, cols * 2), dtype=np.int32)
    padded[::2, ::2] = base
    strided_view = padded[::2, ::2]
    assert not strided_view.flags.c_contiguous
    assert not strided_view.flags.f_contiguous

    reversed_view = base[::-1, ::-1]
    reversed_copy = np.ascontiguousarray(reversed_view)

    digest = content_hash(_ScopeA, arrays=(c_order,))
    assert content_hash(_ScopeA, arrays=(f_order,)) == digest
    assert content_hash(_ScopeA, arrays=(strided_view,)) == digest
    assert content_hash(_ScopeA, arrays=(big_endian,)) == digest
    assert content_hash(_ScopeA, arrays=(reversed_view,)) == content_hash(_ScopeA, arrays=(reversed_copy,))


def test_content_hash_distinguishes_array_shapes_zero_sizes_and_dtype_families() -> None:
    """`content_hash` handles zero-size and 0-D arrays, separates distinct shapes, promotes signed ints/bools to `<i8` and floats to `<f8`, and keeps `uint64` distinct."""
    assert content_hash(_ScopeA, arrays=(np.empty((0, 3), dtype=np.float32),)) != content_hash(_ScopeA, arrays=(np.empty((0, 4), dtype=np.float32),))
    assert content_hash(_ScopeA, arrays=(np.arange(6, dtype=np.int32).reshape(2, 3),)) != content_hash(_ScopeA, arrays=(np.arange(6, dtype=np.int32).reshape(3, 2),))
    assert content_hash(_ScopeA, arrays=(np.arange(6, dtype=np.int32),)) != content_hash(_ScopeA, arrays=(np.arange(6, dtype=np.int32).reshape(2, 3),))
    assert len(content_hash(_ScopeA, arrays=(np.array(7, dtype=np.int32),))) == 16

    assert content_hash(_ScopeA, arrays=(np.array([1, 0], dtype=np.int8),)) == content_hash(_ScopeA, arrays=(np.array([1, 0], dtype=np.int64),))
    assert content_hash(_ScopeA, arrays=(np.array([True, False], dtype=np.bool_),)) == content_hash(_ScopeA, arrays=(np.array([1, 0], dtype=np.int64),))
    assert content_hash(_ScopeA, arrays=(np.array([1, 0], dtype=np.uint64),)) != content_hash(_ScopeA, arrays=(np.array([1, 0], dtype=np.int64),))
    assert content_hash(_ScopeA, arrays=(np.array([1.5, 2.5], dtype=np.float32),)) == content_hash(_ScopeA, arrays=(np.array([1.5, 2.5], dtype=np.float64),))
    assert content_hash(_ScopeA, arrays=(np.array([1.0, 0.0], dtype=np.float64),)) != content_hash(_ScopeA, arrays=(np.array([1, 0], dtype=np.int64),))


# --- [PATHS]


def test_mirrored_collapses_traversal_without_following_symlinks(tmp_path: Path) -> None:
    """`mirrored` collapses `..` so traversal paths stay strictly inside `root` while preserving logical symlink names rather than dereferencing targets."""
    mirror_root = tmp_path / "mirror"
    real_dir = tmp_path / "real"
    real_dir.mkdir()
    link_dir = tmp_path / "alias"
    link_dir.symlink_to(real_dir)

    traversal = mirrored(mirror_root, Path("/a/b/../../../../etc/passwd"))
    assert traversal.is_relative_to(mirror_root)
    assert ".." not in traversal.parts
    assert traversal == mirror_root / "etc" / "passwd"

    mirrored_link = mirrored(mirror_root, link_dir / "file.txt")
    assert mirrored_link.is_relative_to(mirror_root)
    assert "alias" in mirrored_link.parts
    assert "real" not in mirrored_link.parts


def test_existing_returns_deepest_existing_ancestor_directory(tmp_path: Path) -> None:
    """`existing` returns an existing directory itself, climbs past missing descendants, and climbs past regular files."""
    base = tmp_path / "base"
    base.mkdir()
    regular = base / "leaf.txt"
    regular.write_bytes(b"x")

    assert existing(base) == base
    assert existing(base / "missing" / "deep" / "node") == base
    assert existing(regular) == base
    assert existing(regular / "under_file") == base
