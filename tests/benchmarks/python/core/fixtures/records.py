"""Seeded procedural record trees and North Star JSON corpora (ordered, shuffled, escaped, invalid) with zero committed blobs."""

from datetime import datetime, timedelta, UTC
from decimal import Decimal
from functools import cache
from typing import Annotated, Literal
from uuid import UUID

import msgspec
from pydantic import BaseModel, ConfigDict, Field, TypeAdapter
from rasm_records import Count, Name, Owner, Tree
import xxhash

# --- [TYPES] ----------------------------------------------------------------------------

type ChannelName = Literal["albedo", "roughness", "normal", "emission", "depth"]

# --- [CONSTANTS] ------------------------------------------------------------------------

_EPOCH = datetime(2026, 1, 1, tzinfo=UTC)
_CHANNELS: tuple[ChannelName, ...] = ("albedo", "roughness", "normal", "emission", "depth")
_ESCAPE_TOKENS: tuple[str, ...] = (
    '"south" \\ level\t2 \u0646\u0645\u0627\u06cc \u062c\u0646\u0648\u0628\u06cc',
    "\u06a9\u0627\u0634\u06cc\n\u0641\u06cc\u0631\u0648\u0632\u0647\u200c\u0627\u06cc",
    "\u0637\u0627\u0642\u0650 \u06a9\u0633\u0631\u06cc / \u0633\u062a\u0648\u0646\\\u0627\u0635\u0644\u06cc",
    '"east" \u0628\u0631\u0634 \u0634\u0631\u0642\u06cc — 3.5m',
)

# --- [MODELS] ---------------------------------------------------------------------------


class _CaseBase(msgspec.Struct, frozen=True, tag_field="kind", tag=str.lower):
    """Tagged base for North Star discriminated union variants."""


class RenderVariant(_CaseBase, frozen=True):
    """Discriminated render-pass payload variant."""

    channel: ChannelName
    samples: Count
    exposure: Decimal


class AssetVariant(_CaseBase, frozen=True):
    """Discriminated asset-reference payload variant."""

    uri: Name
    checksum: Annotated[str, msgspec.Meta(min_length=8, max_length=64)]
    weights: tuple[float, ...]


type PayloadVariant = RenderVariant | AssetVariant


class NorthStarItem(msgspec.Struct, frozen=True, kw_only=True):
    """Realistic nested msgspec record mirroring production document/queue entries."""

    id: UUID
    name: Name
    created_at: Annotated[datetime, msgspec.Meta(tz=True)]
    variant: PayloadVariant
    tags: frozendict[str, int]
    notes: str


class _PydanticRenderVariant(BaseModel):
    """Pydantic twin for `RenderVariant`."""

    model_config = ConfigDict(frozen=True, extra="forbid")

    kind: Literal["rendervariant"]
    channel: ChannelName
    samples: int = Field(ge=1)
    exposure: Decimal


class _PydanticAssetVariant(BaseModel):
    """Pydantic twin for `AssetVariant`."""

    model_config = ConfigDict(frozen=True, extra="forbid")

    kind: Literal["assetvariant"]
    uri: str = Field(min_length=1)
    checksum: str = Field(min_length=8, max_length=64)
    weights: tuple[float, ...]


class NorthStarModel(BaseModel):
    """Pydantic v2 twin for `NorthStarItem` used for head-to-head codec benchmarking."""

    model_config = ConfigDict(frozen=True, extra="forbid")

    id: UUID
    name: str = Field(min_length=1)
    created_at: datetime
    variant: Annotated[_PydanticRenderVariant | _PydanticAssetVariant, Field(discriminator="kind")]
    tags: dict[str, int]
    notes: str


DECODER_BATCH: msgspec.json.Decoder[tuple[NorthStarItem, ...]] = msgspec.json.Decoder(tuple[NorthStarItem, ...])
ADAPTER_BATCH: TypeAdapter[tuple[NorthStarModel, ...]] = TypeAdapter(tuple[NorthStarModel, ...])

# --- [OPERATIONS] -----------------------------------------------------------------------


def _lcg(seed: int, step: int, /) -> int:
    return ((seed + step * 0x9E3779B9) * 1664525 + 1013904223) & 0xFFFFFFFF


def digest_bytes(raw: bytes, /) -> str:
    """Computes a deterministic XXH3-64 hex digest for anti-DCE output verification."""
    return xxhash.xxh3_64_hexdigest(raw)


@cache
def build_owner_tree(node_count: int, branching: int, seed: int = 137) -> Tree[int, str, str]:
    """Builds a deterministic keyed `Tree` with `node_count` owners and `branching` fan-out."""
    children: dict[int, list[str]] = {index: [] for index in range(node_count)}
    for index in range(1, node_count):
        parent_index = index - 1 if branching <= 1 else (index - 1) // branching
        children[parent_index].append(f"n{index:05d}")
    rows = tuple(
        (
            f"n{index:05d}",
            Owner(
                rows=(("x", (_lcg(seed, index * 3) % 20_001) - 10_000), ("y", (_lcg(seed, index * 3 + 1) % 20_001) - 10_000), ("z", _lcg(seed, index * 3 + 2) % 4096), ("rank", index)),
                children=tuple(children[index]),
            ),
        )
        for index in range(node_count)
    )
    return Tree(roots=("n00000",) if node_count else (), rows=rows)


@cache
def mutate_owner_tree(node_count: int, branching: int, mutation_ratio: float, seed: int = 137) -> Tree[int, str, str]:
    """Mutates a deterministic fraction of owner values, sibling orders, deletions, and insertions."""
    base = build_owner_tree(node_count, branching, seed)
    step = max(1, round(1.0 / mutation_ratio))
    deleted = frozenset(f"n{index:05d}" for index in range(step, node_count, step * 5) if not base.owners[f"n{index:05d}"].children)
    updated_rows: list[tuple[str, Owner[int, str, str]]] = []
    inserted_keys: list[str] = []
    for index, (key, owner) in enumerate(base.owners.items()):
        if key in deleted:
            continue
        kept_children = [child for child in owner.children if child not in deleted]
        if len(kept_children) >= 2 and index % step == 0:
            kept_children = [kept_children[-1], *kept_children[:-1]]
        if index % (step * 4) == 0:
            extra_key = f"ins{index:05d}"
            kept_children.append(extra_key)
            inserted_keys.append(extra_key)
        values = tuple((name, val + (index % 7) + 1 if name == "x" else val) for name, val in owner.values.items()) if index % step == 0 else tuple(owner.values.items())
        updated_rows.append((key, Owner(rows=values, children=tuple(kept_children))))
    extra_rows = tuple((extra_key, Owner(rows=(("x", (_lcg(seed + 997, idx) % 500) + 1), ("y", 0), ("z", 1), ("rank", -1)))) for idx, extra_key in enumerate(inserted_keys))
    return Tree(roots=tuple(root for root in base.roots if root not in deleted), rows=(*updated_rows, *extra_rows))


def _record_dict(index: int, seed: int, *, shuffled_keys: bool, unicode_escapes: bool) -> dict[str, object]:
    hi = (_lcg(seed, index * 4) << 32) | _lcg(seed, index * 4 + 1)
    lo = (_lcg(seed, index * 4 + 2) << 32) | _lcg(seed, index * 4 + 3)
    variant: dict[str, object] = (
        {"kind": "rendervariant", "channel": _CHANNELS[index % len(_CHANNELS)], "samples": (index % 64) + 1, "exposure": f"{((index % 40) - 20) / 4:.2f}"}
        if index % 2 == 0
        else {
            "kind": "assetvariant",
            "uri": f"asset://scene/{index:05d}.exr",
            "checksum": f"{index:016x}deadbeef",
            "weights": [round((_lcg(seed + slot, index) % 10_000) / 10_000.0, 4) for slot in range(6)],
        }
    )
    raw: dict[str, object] = {
        "id": str(UUID(int=(hi << 64) | lo)),
        "name": f"entry-{index:05d}",
        "created_at": (_EPOCH + timedelta(seconds=index * 17)).isoformat(),
        "variant": variant,
        "tags": {f"k{slot}": (index + slot) % 97 for slot in range(4)},
        "notes": _ESCAPE_TOKENS[index % len(_ESCAPE_TOKENS)] if unicode_escapes else f"record-{index}-plain-ascii-payload",
    }
    if not shuffled_keys:
        return raw
    keys = tuple(raw)
    rotation = (index % (len(keys) - 1)) + 1
    rotated = (*keys[rotation:], *keys[:rotation])
    return {key: raw[key] for key in rotated}


@cache
def build_payload_batch(count: int, *, shuffled_keys: bool = False, unicode_escapes: bool = False, seed: int = 42) -> bytes:
    """Encodes `count` deterministic North Star records to JSON bytes."""
    items = tuple(_record_dict(index, seed, shuffled_keys=shuffled_keys, unicode_escapes=unicode_escapes) for index in range(count))
    return msgspec.json.encode(items)


@cache
def build_invalid_payload(count: int, seed: int = 42) -> bytes:
    """Encodes a batch whose final record violates schema constraints (`samples=0` and empty `name`)."""
    items = [_record_dict(index, seed, shuffled_keys=False, unicode_escapes=False) for index in range(count)]
    items[-1] = {**items[-1], "name": "", "variant": {"kind": "rendervariant", "channel": "albedo", "samples": 0, "exposure": "0.00"}}
    return msgspec.json.encode(items)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "ADAPTER_BATCH",
    "DECODER_BATCH",
    "AssetVariant",
    "NorthStarItem",
    "NorthStarModel",
    "RenderVariant",
    "build_invalid_payload",
    "build_owner_tree",
    "build_payload_batch",
    "digest_bytes",
    "mutate_owner_tree",
]
