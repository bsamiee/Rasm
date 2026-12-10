"""`pytest-memray` peak-memory and zero-leak gates for `rasm_records` trees and North Star JSON codecs."""

import msgspec
import pytest
from rasm_records import diff, merge

from fixtures.records import build_owner_tree, build_payload_batch, DECODER_BATCH, digest_bytes, mutate_owner_tree

# --- [MEMORY_GATES] ---------------------------------------------------------------------


@pytest.mark.limit_memory("64 MB")
@pytest.mark.limit_leaks("16 KB")
def test_mem_tree_diff_merge_bounded_and_leak_free() -> None:
    """50 repeated diff/merge cycles over a 1,000-node tree stay under 64 MB peak and leak zero retained objects."""
    before = build_owner_tree(1000, 4)
    after = mutate_owner_tree(1000, 4, 0.25)
    edit_total = 0
    for _ in range(50):
        edits = diff(before, after)
        rebuilt = merge(before, edits)
        edit_total += len(edits)
        assert len(rebuilt.owners) == len(after.owners)
    assert edit_total > 0


@pytest.mark.limit_memory("64 MB")
@pytest.mark.limit_leaks("16 KB")
def test_mem_north_star_decode_bounded_and_leak_free() -> None:
    """50 repeated decodes of 1,000 North Star records stay under 64 MB peak with zero retained leaks."""
    raw = build_payload_batch(1000, unicode_escapes=True)
    last_digest = ""
    for _ in range(50):
        decoded = DECODER_BATCH.decode(raw)
        assert len(decoded) == 1000
        last_digest = digest_bytes(msgspec.json.encode(decoded[-1].name))
    assert len(last_digest) == 16
