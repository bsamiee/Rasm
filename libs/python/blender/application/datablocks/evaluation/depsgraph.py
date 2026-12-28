"""Native dependency graphs, sampled frame state, and copied object instances."""

from collections.abc import Callable, Iterable, Iterator
from contextlib import ExitStack
from typing import Self

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec

from rasm.datablocks.errors import HostReason
from rasm.datablocks.evaluation.transforms import matrix_rows
from rasm.records.faults import accumulated, Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------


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
        """Restores the frame, then the active camera, evaluating the scene only when it left the frame it held on entry."""
        position, camera = cls.of(scene), scene.camera

        def restore_camera() -> None:
            if scene.camera != camera:
                scene.camera = camera

        def restore_frame() -> None:
            if cls.of(scene) != position:
                position.apply(scene)

        scope.callback(restore_camera)
        scope.callback(restore_frame)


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


# --- [OPERATIONS] -----------------------------------------------------------------------


def instances(depsgraph: bpy.types.Depsgraph, *, where: Callable[[bpy.types.Object], bool] = bool) -> tuple[Instance, ...]:
    """Copies instance values within the native iterator's lifetime."""
    return tuple(iter_instances(depsgraph, where=where))


def iter_instances(depsgraph: bpy.types.Depsgraph, *, where: Callable[[bpy.types.Object], bool] = bool) -> Iterator[Instance]:
    """Yields copied instances in evaluation order until the next graph update."""
    return (
        Instance(source=source, matrix=matrix_rows(item.matrix_world), show_self=item.show_self, show_particles=item.show_particles, instancing=_instancing(item))
        for item in depsgraph.object_instances
        if (evaluated := (item.instance_object if item.is_instance else item.object)) is not None and isinstance(source := evaluated.original, bpy.types.Object) and where(source)
    )


def _instancing(item: bpy.types.DepsgraphObjectInstance, /) -> Option[Instancing]:
    if (parent := item.parent) is None or not isinstance(original := parent.original, bpy.types.Object):
        return NOTHING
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


def evaluated_depsgraph(view_layer: bpy.types.ViewLayer, *, context: bpy.types.Context | None = None) -> Outcome[bpy.types.Depsgraph]:
    """Returns the layer's updated dependency graph in the supplied context."""
    host = bpy.context if context is None else context
    try:
        with host.temp_override(scene=view_layer.id_data, view_layer=view_layer):
            return Ok(host.evaluated_depsgraph_get())
    except (ReferenceError, RuntimeError, TypeError, ValueError) as error:
        return Error(Fault.of(HostReason.REFUSED, view_layer, error))


def playback[T](view_layer: bpy.types.ViewLayer, moments: Iterable[SceneSample], read: Callable[[bpy.types.Depsgraph], Outcome[T]], /) -> Outcome[tuple[T, ...]]:
    """Reads detached values from each unique viewport sample and restores the scene position."""
    scene = view_layer.id_data
    if not isinstance(scene, bpy.types.Scene):
        return Error(Fault.of(Reason.ABSENT, view_layer, member=bpy.types.Scene))
    requested = tuple(moments)

    def sampled(moment: SceneSample, /) -> Outcome[T]:
        if moment != SceneSample.of(scene):
            moment.apply(scene)
        return evaluated_depsgraph(view_layer).bind(read)

    with ExitStack() as restore:
        SceneSample.preserve(restore, scene)
        return accumulated(sampled(moment).map(lambda value: (moment, value)) for moment in dict.fromkeys(requested)).map(lambda values: tuple(map(dict(values).__getitem__, requested)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Instance", "Instancing", "SceneSample", "evaluated_depsgraph", "instances", "iter_instances", "playback"]
