"""Independent anti-DCE geometry, node-tree, pixel-parity, and `bpy.data` datablock leak oracles."""

from collections import Counter
from collections.abc import Mapping
import hashlib
from types import MappingProxyType

import bpy
import numpy as np
import numpy.typing as npt
import pytest

# --- [OPERATIONS] -----------------------------------------------------------------------


def digest_array(array: npt.NDArray[np.generic], /) -> str:
    """Computes a deterministic 64-bit BLAKE2b digest over shape, dtype, and contiguous buffer bytes."""
    contiguous = np.ascontiguousarray(array)
    hasher = hashlib.blake2b(digest_size=8)
    hasher.update(f"{contiguous.shape}:{contiguous.dtype}".encode())
    hasher.update(contiguous.view(np.uint8).data)
    return hasher.hexdigest()


def digest_node_tree(tree: bpy.types.NodeTree, /) -> str:
    """Computes an independent structural digest over a node tree's nodes, interface sockets, and links."""
    hasher = hashlib.blake2b(digest_size=8)
    for node in sorted(tree.nodes, key=lambda item: (item.bl_idname, item.name)):
        hasher.update(f"N:{node.bl_idname}:{node.name}\n".encode())
    if tree.interface is not None:
        for item in tree.interface.items_tree:
            kind = getattr(item, "socket_type", item.item_type)
            direction = getattr(item, "in_out", "")
            hasher.update(f"I:{item.item_type}:{direction}:{kind}:{item.name}\n".encode())
    for link in sorted(
        tree.links,
        key=lambda item: (
            "" if item.from_node is None else item.from_node.name,
            "" if item.from_socket is None else item.from_socket.identifier,
            "" if item.to_node is None else item.to_node.name,
            "" if item.to_socket is None else item.to_socket.identifier,
        ),
    ):
        from_node = "" if link.from_node is None else link.from_node.name
        from_sock = "" if link.from_socket is None else link.from_socket.identifier
        to_node = "" if link.to_node is None else link.to_node.name
        to_sock = "" if link.to_socket is None else link.to_socket.identifier
        hasher.update(f"L:{from_node}.{from_sock}->{to_node}.{to_sock}\n".encode())
    return hasher.hexdigest()


def digest_scene_geometry(scene: bpy.types.Scene, /) -> str:
    """Computes a deterministic structural digest over all scene objects, mesh counts, and world locations."""
    hasher = hashlib.blake2b(digest_size=8)
    for obj in sorted(scene.objects, key=lambda item: item.name):
        verts = len(obj.data.vertices) if isinstance(obj.data, bpy.types.Mesh) else 0
        polys = len(obj.data.polygons) if isinstance(obj.data, bpy.types.Mesh) else 0
        loc = tuple(round(float(axis), 4) for axis in obj.location)
        hasher.update(f"{obj.name}:{obj.type}:{verts}:{polys}:{loc}\n".encode())
    return hasher.hexdigest()


def snapshot_datablocks() -> Mapping[str, int]:
    """Counts live datablocks in `bpy.data.all_ids` grouped by concrete RNA type name."""
    return MappingProxyType(Counter(type(block).__name__ for block in bpy.data.all_ids))


def assert_zero_datablock_leak(before: Mapping[str, int], after: Mapping[str, int], /, *, label: str = "bench") -> None:
    """Fails immediately if `after` holds more datablocks of any RNA kind than `before`."""
    leaked = {kind: after[kind] - before.get(kind, 0) for kind in after if after[kind] > before.get(kind, 0)}
    if leaked:
        detail = ", ".join(f"{kind}=+{delta}" for kind, delta in sorted(leaked.items()))
        pytest.fail(f"{label}: leaked bpy.data datablocks: {detail}", pytrace=False)


def assert_non_black(pixels: npt.NDArray[np.float32], /, *, min_mean: float = 1e-4, label: str = "frame") -> None:
    """Asserts that rendered linear pixels are finite and non-degenerate (rejects empty/black renders)."""
    if not np.all(np.isfinite(pixels)):
        pytest.fail(f"{label}: rendered frame contains non-finite values", pytrace=False)
    mean_rgb = float(pixels[..., :3].mean())
    if mean_rgb < min_mean:
        pytest.fail(f"{label}: rendered frame is black/degenerate (mean RGB {mean_rgb:.6g} < {min_mean:.6g})", pytrace=False)


def assert_pixel_parity(left: npt.NDArray[np.float32], right: npt.NDArray[np.float32], /, *, atol: float = 2e-3, label: str = "parity") -> None:
    """Asserts CPU-vs-GPU or reference-vs-candidate pixel agreement within `atol`."""
    if left.shape != right.shape:
        pytest.fail(f"{label}: shape mismatch {left.shape} != {right.shape}", pytrace=False)
    max_diff = float(np.max(np.abs(left.astype(np.float64) - right.astype(np.float64))))
    if not np.isfinite(max_diff) or max_diff > atol:
        pytest.fail(f"{label}: max_abs_diff={max_diff:.6g} exceeds tolerance {atol:.6g}", pytrace=False)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["assert_non_black", "assert_pixel_parity", "assert_zero_datablock_leak", "digest_array", "digest_node_tree", "digest_scene_geometry", "snapshot_datablocks"]
