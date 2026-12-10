"""Deterministic procedural fixtures for `rasm-bench-python-core` suites."""

from fixtures.records import ADAPTER_BATCH, build_invalid_payload, build_owner_tree, build_payload_batch, DECODER_BATCH, digest_bytes, mutate_owner_tree, NorthStarItem, NorthStarModel
from fixtures.typography import build_contours, build_probe_font, build_skeletons, NASKH_FACE, shaping_texts

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "ADAPTER_BATCH",
    "DECODER_BATCH",
    "NASKH_FACE",
    "NorthStarItem",
    "NorthStarModel",
    "build_contours",
    "build_invalid_payload",
    "build_owner_tree",
    "build_payload_batch",
    "build_probe_font",
    "build_skeletons",
    "digest_bytes",
    "mutate_owner_tree",
    "shaping_texts",
]
