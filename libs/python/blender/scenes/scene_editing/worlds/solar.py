"""Solar animation channels on sky and environment textures."""

from collections.abc import Callable, Iterable
from functools import partial

import bpy
from expression import option
import numpy
from numpy.typing import NDArray

from rasm.addons.lifecycle.identity import Identity
from rasm.datablocks.animation import curves
from rasm.datablocks.ids.ownership import OwnershipTag
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.structs import path_from_id
from rasm.lighting.solar import SunPosition
from rasm.records.faults import Outcome
from rasm.scene_editing.worlds.atmosphere import angular_sky
from rasm.scene_editing.worlds.environment import effective_worlds, followers

# --- [OPERATIONS] -----------------------------------------------------------------------


def solar_channels(identity: Identity, tree: bpy.types.NodeTree, /) -> Outcome[tuple[tuple[bpy.types.NodeTree, RnaPath, Callable[[SunPosition], NDArray[numpy.float64]]], ...]]:
    """Collect tracked animation channels and remove keys from former followers."""

    def selected(
        nodes: tuple[tuple[bpy.types.ShaderNodeTexSky | bpy.types.ShaderNodeTexEnvironment, float], ...],
    ) -> Outcome[tuple[tuple[bpy.types.NodeTree, RnaPath, Callable[[SunPosition], NDArray[numpy.float64]]], ...]]:
        active = frozenset(node for node, _ in nodes)
        stale = (node for node in tree.nodes if node not in active and OwnershipTag.read(identity.manifest.id, node).is_some())
        return clear_solar_keys(tree, stale).map(lambda _: tuple((tree, path, value) for node, heading in nodes for path, value in channels(node, heading)))

    return followers(tree, identity).bind(selected)


def editable_world_trees(scene: bpy.types.Scene) -> tuple[bpy.types.NodeTree, ...]:
    """Find local world node trees that belong to this scene alone."""
    shared = frozenset(world for other in bpy.data.scenes if other != scene for world in effective_worlds(other))
    return tuple(tree for world in effective_worlds(scene) if world.library is None and world not in shared for tree in option.of_optional(world.node_tree).to_list())


def clear_solar_keys(tree: bpy.types.NodeTree, nodes: Iterable[bpy.types.Node], /) -> Outcome[None]:
    """Clears the solar animation channels of the selected world nodes."""
    return curves.clear_keyframes(tree, (path for node in nodes for path, _ in channels(node, 0.0, all_models=True)))


def channels(node: bpy.types.Node, heading: float, *, all_models: bool = False) -> tuple[tuple[RnaPath, Callable[[SunPosition], NDArray[numpy.float64]]], ...]:
    """Returns paths relative to the node tree and their solar values, including the image heading."""
    match node, path_from_id(node).to_optional():
        case bpy.types.ShaderNodeTexSky(), tuple(path):

            def component(position: SunPosition, *, axis: int) -> NDArray[numpy.float64]:
                return position.vectors[:, axis]

            angles: tuple[tuple[RnaPath, Callable[[SunPosition], NDArray[numpy.float64]]], ...] = (
                ((*path, "sun_elevation"), lambda position: position.elevation),
                ((*path, "sun_rotation"), lambda position: -position.rotation),
            )
            directions: tuple[tuple[RnaPath, Callable[[SunPosition], NDArray[numpy.float64]]], ...] = tuple(((*path, "sun_direction", axis), partial(component, axis=axis)) for axis in range(3))
            return (*angles, *directions) if all_models else (angles if angular_sky(node.sky_type) else directions)
        case bpy.types.ShaderNodeTexEnvironment(), tuple(path):
            return (((*path, "texture_mapping", "rotation", 2), lambda position: position.rotation - heading),)
        case _:
            return ()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["clear_solar_keys", "editable_world_trees", "solar_channels"]
