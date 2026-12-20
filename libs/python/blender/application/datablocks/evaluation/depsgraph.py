"""Native dependency graphs, sampled frame state, and copied object instances."""

from collections.abc import Callable, Iterable
from contextlib import ExitStack
from functools import partial
from typing import Self

import bpy
from expression import Error, NOTHING, Option, option, Some
from expression.extra.result import catch
import msgspec

from rasm.datablocks.errors import HostReason
from rasm.records.faults import accumulated, Fault, Outcome, Reason


class SceneSample(msgspec.Struct, frozen=True):
    """Scene position before time remapping."""

    frame: int
    subframe: float = 0.0

    @classmethod
    def of(cls, scene: bpy.types.Scene, /) -> Self:
        """Reads Blender's exact scene position."""
        return cls(scene.frame_current, scene.frame_subframe)

    def apply(self, scene: bpy.types.Scene, /) -> None:
        """Evaluates the scene and camera at this position."""
        scene.frame_set(self.frame, subframe=self.subframe)

    @classmethod
    def preserve(cls, scope: ExitStack, scene: bpy.types.Scene, /) -> None:
        """Restores scene evaluation before restoring its active camera."""
        scope.callback(setattr, scene, "camera", scene.camera)
        scope.callback(cls.of(scene).apply, scene)


class Instancing(msgspec.Struct, frozen=True, kw_only=True):
    """Instancer data of a generated instance, with generated and UV coordinates copied as tuples."""

    instancer: bpy.types.Object
    persistent_id: tuple[int, ...]
    random_id: int
    orco: tuple[float, ...]
    uv: tuple[float, ...]
    particle_system: Option[str]


class Instance(msgspec.Struct, frozen=True, kw_only=True):
    """Copied instance values with an original object live in the current database."""

    source: bpy.types.Object
    matrix: tuple[tuple[float, ...], ...]
    show_self: bool
    show_particles: bool
    instancing: Option[Instancing]


def instances(depsgraph: bpy.types.Depsgraph) -> tuple[Instance, ...]:
    """Copies instance values within the native iterator's lifetime."""
    return tuple(
        Instance(source=source, matrix=tuple(row[:] for row in item.matrix_world[:]), show_self=item.show_self, show_particles=item.show_particles, instancing=instancing(item))
        for item in depsgraph.object_instances
        if (evaluated := (item.instance_object if item.is_instance else item.object)) is not None and isinstance(source := evaluated.original, bpy.types.Object)
    )


def instancing(item: bpy.types.DepsgraphObjectInstance, /) -> Option[Instancing]:
    if (parent := item.parent) is not None and isinstance(original := parent.original, bpy.types.Object):
        return Some(
            Instancing(
                instancer=original,
                persistent_id=tuple(item.persistent_id),
                random_id=item.random_id,
                orco=item.orco[:],
                uv=tuple(item.uv),
                particle_system=option.of_optional(item.particle_system).map(lambda system: system.name),
            )
        )
    return NOTHING


def evaluated_depsgraph(view_layer: bpy.types.ViewLayer) -> Outcome[bpy.types.Depsgraph]:
    """Returns the layer's ensured, updated dependency graph, refused fault while evaluation runs."""
    with bpy.context.temp_override(scene=view_layer.id_data, view_layer=view_layer):
        return catch(bpy.context.evaluated_depsgraph_get, exception=RuntimeError)().map_error(partial(Fault.of, HostReason.REFUSED, view_layer))


def playback[T](view_layer: bpy.types.ViewLayer, moments: Iterable[SceneSample], read: Callable[[bpy.types.Depsgraph], Outcome[T]], /) -> Outcome[tuple[T, ...]]:
    """Reads detached values from each unique viewport sample and restores the scene position."""
    scene = view_layer.id_data
    if not isinstance(scene, bpy.types.Scene):
        return Error(Fault.of(Reason.ABSENT, view_layer, member=bpy.types.Scene))
    requested = tuple(moments)
    original = SceneSample.of(scene)

    def sampled(moment: SceneSample, /) -> Outcome[T]:
        if moment != SceneSample.of(scene):
            moment.apply(scene)
        return evaluated_depsgraph(view_layer).bind(read)

    with ExitStack() as restore:
        if any(moment != original for moment in requested):
            SceneSample.preserve(restore, scene)
        return accumulated(sampled(moment).map(lambda value: (moment, value)) for moment in dict.fromkeys(requested)).map(lambda values: tuple(map(dict(values).__getitem__, requested)))


__all__ = ["Instance", "Instancing", "SceneSample", "evaluated_depsgraph", "instances", "playback"]
