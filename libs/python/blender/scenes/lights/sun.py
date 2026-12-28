"""The sun of a scene: where it stands over a site at each frame, its lamp, the skies that follow it, and the paths it draws."""

from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack
from functools import cache, partial
import math
from types import MappingProxyType
from typing import Final

import bpy
from expression import Ok, option
from expression.collections import seq
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.datablocks.animation import curves
from rasm.datablocks.animation.curves import Animation, Keyframes
from rasm.datablocks.ids.blocks import remove_ids
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.objects.creation import acquire_object
from rasm.datablocks.objects.geometry import write_mesh
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import path_from_id
from rasm.datablocks.rna.values import storable_floats, Value
from rasm.datablocks.rna.writes import write
from rasm.lighting_design.rigs.emitters import AngularSize
from rasm.lighting_design.solar import Study, SunPaths, SunPosition
from rasm.lights.emitters import effective_worlds, Lobe
from rasm.lights.environment import angular_sky, SUN_SIZE
from rasm.rasters.color.colorimetry import Rgb
from rasm.records.faults import accumulated, combined, Outcome
from rasm.records.fields import NonNegative, Positive
from rasm.records.transactions import commit

# --- [VALUES] ---------------------------------------------------------------------------

SPLINE_POINT: Final = Descriptor.of(bpy.types.SplinePoint, "co", bpy.types.FloatProperty).prop
CAMERA_ALONE: Final[Mapping[str, Value]] = MappingProxyType(dict[str, Value](dict.fromkeys((*(lobe.value for lobe in Lobe), "visible_shadow"), False)))

SUN: Final[Ownership[bpy.types.Object]] = Ownership(kind=bpy.types.Object, key="sun", persistence=Persistence.USED)
SUN_LIGHT: Final[Ownership[bpy.types.Light]] = Ownership(kind=bpy.types.Light, key="sun", persistence=Persistence.USED)
SKY_BAND: Final[Ownership[bpy.types.Object]] = Ownership(kind=bpy.types.Object, key="sun_sky_band", persistence=Persistence.USED)
SKY_BAND_MESH: Final[Ownership[bpy.types.Mesh]] = Ownership(kind=bpy.types.Mesh, key="sun_sky_band", persistence=Persistence.USED)
ANALEMMAS: Final[Ownership[bpy.types.Object]] = Ownership(kind=bpy.types.Object, key="sun_analemmas", persistence=Persistence.USED)
ANALEMMA_CURVE: Final[Ownership[bpy.types.Curve]] = Ownership(kind=bpy.types.Curve, key="sun_analemmas", persistence=Persistence.USED)
SUN_OBJECTS: Final = (SUN, SKY_BAND, ANALEMMAS)
SUN_DATA: Final = (SUN_LIGHT, SKY_BAND_MESH, ANALEMMA_CURVE)

# --- [TYPES] ----------------------------------------------------------------------------


class SunFollower(msgspec.Struct, frozen=True, kw_only=True):
    """Sky Texture or Environment Texture node that turns with a sun, `heading` where the image's own sun stands and `lights` whether it lights the scene."""

    node: bpy.types.Node
    heading: float = 0.0
    lights: bool = True


class SunPathStyle(msgspec.Struct, frozen=True, kw_only=True):
    """Paths drawn for the camera alone: the band of sky the sun crosses in a year, and its place at each hour over the year as tubes of a `bevel` radius."""

    sky_band: bool = True
    analemmas: bool = True
    bevel: NonNegative = 0.025


class SolarStudy(Study, frozen=True, kw_only=True):
    """Sun over a site from a start on its clock, a frame for each step, and the lamp that stands for it.

    `irradiance` is watts per square meter on a surface facing the sun, `angle` its diameter, and `distance` the meters from the world's middle to the lamp and its paths.
    """

    irradiance: NonNegative = 139.3
    angle: AngularSize = SUN_SIZE.default
    color: Rgb = (1.0, 1.0, 1.0)
    distance: Positive = 15.0
    paths: SunPathStyle | None = None


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SKIES]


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
            angles: tuple[tuple[str, Callable[[SunPosition], NDArray[numpy.float64]]], ...] = (
                (f"{path}.sun_elevation", lambda position: position.elevation),
                (f"{path}.sun_rotation", lambda position: -position.rotation),
            )
            directions: tuple[tuple[str, Callable[[SunPosition], NDArray[numpy.float64]]], ...] = tuple(
                (f"{path}.sun_direction[{axis}]", lambda position, axis=axis: position.vectors[:, axis]) for axis in range(3)
            )
            return (*angles, *directions) if all_models else (angles if angular_sky(model) else directions)
        case bpy.types.ShaderNodeTexEnvironment(), str(path):
            return ((f"{path}.texture_mapping.rotation[2]", lambda position: position.rotation - follower.heading),)
        case _:
            return ()


# --- [PLACEMENT]


def place_sun(
    scene: bpy.types.Scene, study: SolarStudy, /, *, namespace: str, followers: Iterable[SunFollower] = (), draw_paths: bool = True, scope: ExitStack | None = None
) -> Outcome[bpy.types.Object]:
    """Places the sun of a scene with its paths, or changes the one the namespace already placed.

    Args:
        scene: Scene the sun lights, its first frame the start of the study. A study of several moments sets its last frame.
        study: Where, when and how strong the sun is.
        namespace: Name the sun's data-blocks are stored under.
        followers: Skies and images that turn with the sun. A sky that lights the scene and shows a sun disc takes the lamp's place.
        draw_paths: Whether the paths are brought to the study too. They stay as they are drawn when not.
        scope: Removes what this call added when it closes.

    Returns:
        Lamp, facing the world's middle from the sun's side.
    """
    name, held = f"{scene.name} Sun", tuple(followers)
    frames = range(scene.frame_start, scene.frame_start + study.frames)
    now = min(max(scene.frame_current - scene.frame_start, 0), study.frames - 1)
    skies = tuple(node for item in held if item.lights for node in (item.node,) if isinstance(node, bpy.types.ShaderNodeTexSky) and angular_sky(node.sky_type))
    diameter = next((sky.sun_size for sky in skies), study.angle)
    irradiance = 0.0 if any(sky.sun_disc for sky in skies) else study.irradiance

    def key(position: SunPosition, sun: bpy.types.Object, light: bpy.types.Light) -> Outcome[bpy.types.Object]:
        trees = frozenset(editable_world_trees(scene))
        above = numpy.clip(position.elevation / max(diameter / 2.0, numpy.finfo(numpy.float64).eps), -1.0, 1.0)
        shown = (numpy.arccos(-above) + above * numpy.sqrt(1.0 - above**2)) / math.pi
        values: tuple[tuple[bpy.types.ID, str, NDArray[numpy.float64]], ...] = (
            *((sun, f"location[{axis}]", samples) for axis, samples in enumerate((position.vectors * study.distance).T)),
            (sun, "rotation_euler[0]", position.elevation - math.pi / 2.0),
            (sun, "rotation_euler[1]", numpy.zeros_like(position.elevation)),
            (sun, "rotation_euler[2]", -position.rotation),
            (light, "energy", irradiance * shown),
            *((tree, path, sample(position)) for item in held for tree in (item.node.id_data,) if isinstance(tree, bpy.types.NodeTree) and tree in trees for path, sample in channels(item)),
        )
        return (
            write(sun, {"rotation_mode": "XYZ"})
            .bind(lambda _: write(light, {"angle": diameter, "color": study.color}))
            .bind(lambda _: curves.animate((owner, Animation(path=path, source=Keyframes(frames=frames, values=samples))) for owner, path, samples in values))
            .bind(lambda _: accumulated(write(owner, {path: float(samples[now])}) for owner, path, samples in values))
            .bind(lambda _: write(scene, {"frame_end": frames[-1]} if study.step else {}))
            .map(lambda _: sun)
        )

    with ExitStack() as rollback:
        lamp = acquire_object((SUN, SUN_LIGHT), name, partial(bpy.data.lights.new, name, "SUN"), scene.collection, namespace, source=scene, scope=rollback)
        placed = combined(study.positions(), lamp).bind(lambda position, pair: key(position, *pair))
        return commit(placed.bind(lambda sun: place_paths(scene, study, namespace, scope=rollback).map(lambda _: sun)) if draw_paths else placed, rollback, scope)


def remove_sun(scene: bpy.types.Scene, /, *, namespace: str, followers: Iterable[SunFollower] = ()) -> Outcome[int]:
    """Removes the sun of a scene with its paths and the keys of its followers, and returns the count of data-blocks that went."""
    parts = tuple(item for row in SUN_OBJECTS for item, _ in row.blocks(namespace, source=scene))
    return clear_solar_keys(item.node for item in followers).bind(lambda _: remove_parts(parts, namespace))


def remove_parts(parts: tuple[bpy.types.Object, ...], namespace: str, /) -> Outcome[int]:
    return remove_ids(parts).bind(lambda count: accumulated(row.remove(namespace, unused=True) for row in SUN_DATA).map(lambda purged: count + sum(purged)))


# --- [PATHS]


def place_paths(scene: bpy.types.Scene, study: SolarStudy, namespace: str, /, *, scope: ExitStack | None = None) -> Outcome[int]:
    """Draws the paths a study asks for, takes away the others, and returns the count of data-blocks that went."""
    style = study.paths or SunPathStyle(sky_band=False, analemmas=False)
    traced = cache(partial(SunPaths.of, study.site, study.start.year))
    band, loops = f"{scene.name} Sun Sky Band", f"{scene.name} Sun Analemmas"

    def place[D: bpy.types.ID](rows: tuple[Ownership[bpy.types.Object], Ownership[D]], name: str, data: Callable[[], D], draw: Callable[[D], Outcome[None]]) -> Outcome[None]:
        return acquire_object(rows, name, data, scene.collection, namespace, source=scene, scope=scope).bind(
            lambda pair: draw(pair[1]).bind(lambda _: write(pair[0], CAMERA_ALONE)).map(lambda _: None)
        )

    def draw_band(mesh: bpy.types.Mesh) -> Outcome[None]:
        paths = traced()
        return write_mesh(mesh, paths.sky_band.reshape(-1, 3) * study.distance, paths.faces).map(lambda _: None)

    def draw_loops(curve: bpy.types.Curve) -> Outcome[None]:
        return accumulated(
            storable_floats(SPLINE_POINT, numpy.column_stack((run * study.distance, numpy.ones(len(run))))).map(lambda points, cyclic=cyclic: (points, cyclic)) for run, cyclic in traced().arcs
        ).bind(partial(write_splines, curve, style.bevel))

    unwanted = tuple(item for row, wanted in ((SKY_BAND, style.sky_band), (ANALEMMAS, style.analemmas)) if not wanted for item, _ in row.blocks(namespace, source=scene))
    return combined(
        place((SKY_BAND, SKY_BAND_MESH), band, partial(bpy.data.meshes.new, band), draw_band) if style.sky_band else Ok(None),
        place((ANALEMMAS, ANALEMMA_CURVE), loops, partial(bpy.data.curves.new, loops, "CURVE"), draw_loops) if style.analemmas else Ok(None),
    ).bind(lambda *_: remove_parts(unwanted, namespace))


def write_splines(curve: bpy.types.Curve, bevel: float, loops: tuple[tuple[NDArray[numpy.float32], bool], ...], /) -> Outcome[None]:
    """Gives a curve a poly spline for each loop, keeping those it has where every one has as many points."""
    splines = curve.splines
    if [(spline.type, len(spline.points)) for spline in splines] != [("POLY", len(points)) for points, _ in loops]:
        splines.clear()
        seq.iter(lambda loop: splines.new("POLY").points.add(len(loop[0]) - 1))(loops)
    for spline, (points, cyclic) in zip(splines, loops, strict=True):
        spline.points.foreach_set(SPLINE_POINT.identifier, points.ravel())
        spline.use_cyclic_u = cyclic
    curve.update_tag()
    return write(curve, {"dimensions": "3D", "bevel_depth": bevel}).map(lambda _: None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SolarStudy", "SunFollower", "SunPathStyle", "place_sun", "remove_sun"]
