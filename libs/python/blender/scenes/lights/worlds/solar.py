"""Skies and environment images that follow a sun, and what it keys on them."""

from collections.abc import Callable, Iterable
from functools import partial

import bpy
from expression import option
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.datablocks.animation import curves
from rasm.datablocks.rna.structs import path_from_id
from rasm.lighting_design.solar import SunPosition
from rasm.lights.emitters import effective_worlds
from rasm.lights.worlds.atmosphere import angular_sky
from rasm.records.faults import accumulated, Outcome

# --- [TYPES] ----------------------------------------------------------------------------


class SunFollower(msgspec.Struct, frozen=True, kw_only=True):
    """Sky Texture or Environment Texture node that turns with a sun, `heading` where the image's own sun stands and `lights` whether it lights the scene."""

    node: bpy.types.Node
    heading: float = 0.0
    lights: bool = True


# --- [OPERATIONS] -----------------------------------------------------------------------


def editable_world_trees(scene: bpy.types.Scene) -> tuple[bpy.types.NodeTree, ...]:
    """Find local world node trees that belong to this scene alone."""
    shared = frozenset(world for other in bpy.data.scenes if other != scene for world in effective_worlds(other))
    return tuple(tree for world in effective_worlds(scene) if world.library is None and world not in shared for tree in option.of_optional(world.node_tree).to_list())


def clear_solar_keys(nodes: Iterable[bpy.types.Node], /) -> Outcome[None]:
    """Clears the keys a sun gave to skies and images."""
    held = tuple((tree, node) for node in nodes for tree in (node.id_data,) if isinstance(tree, bpy.types.NodeTree))
    return accumulated(curves.clear_animation(tree, (path for path, _ in channels(SunFollower(node=node), all_models=True)), drivers=False) for tree, node in held).map(lambda _: None)


def channels(follower: SunFollower, /, *, all_models: bool = False) -> tuple[tuple[str, Callable[[SunPosition], NDArray[numpy.float64]]], ...]:
    """Returns what a sun keys on a follower, by paths in its node tree."""
    match follower.node, path_from_id(follower.node).to_optional():
        case bpy.types.ShaderNodeTexSky(sky_type=model), str(path):

            def component(position: SunPosition, *, axis: int) -> NDArray[numpy.float64]:
                return position.vectors[:, axis]

            angles: tuple[tuple[str, Callable[[SunPosition], NDArray[numpy.float64]]], ...] = (
                (f"{path}.sun_elevation", lambda position: position.elevation),
                (f"{path}.sun_rotation", lambda position: -position.rotation),
            )
            directions: tuple[tuple[str, Callable[[SunPosition], NDArray[numpy.float64]]], ...] = tuple((f"{path}.sun_direction[{axis}]", partial(component, axis=axis)) for axis in range(3))
            return (*angles, *directions) if all_models else (angles if angular_sky(model) else directions)
        case bpy.types.ShaderNodeTexEnvironment(), str(path):
            return ((f"{path}.texture_mapping.rotation[2]", lambda position: position.rotation - follower.heading),)
        case _:
            return ()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SunFollower", "channels", "clear_solar_keys", "editable_world_trees"]
