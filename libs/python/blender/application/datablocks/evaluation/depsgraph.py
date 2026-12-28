"""Dependency graphs, the scene at chosen frames, and the objects a graph draws."""

from collections.abc import Callable, Iterable
from contextlib import ExitStack
from typing import Self

import bpy
from expression import Error, Ok, option
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.evaluation.arrays import member_values
from rasm.datablocks.ids.references import IdReference
from rasm.records.faults import completed, Fault, Outcome, Reason
from rasm.records.structs import ArrayRecord

# --- [TYPES] ----------------------------------------------------------------------------


class SceneFrame(msgspec.Struct, frozen=True):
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


class ObjectInstances(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """Every object a dependency graph draws, one row each in evaluation order, whether it stands alone or something instances it.

    `objects` and `instancers` hold each one once, and the index arrays name a row's own. An object that stands alone has the instancer index -1.
    `persistent_id` matches an instance between frames. An instancer is the object that makes the instance and the name of its particle system when that makes it.
    """

    objects: tuple[IdReference[bpy.types.Object], ...]
    object_indices: NDArray[numpy.int32]
    instancers: tuple[tuple[IdReference[bpy.types.Object], str | None], ...]
    instancer_indices: NDArray[numpy.int32]
    matrix_world: NDArray[numpy.float32]
    persistent_id: NDArray[numpy.int32]
    random_id: NDArray[numpy.uint32]
    orco: NDArray[numpy.float32]
    uv: NDArray[numpy.float32]
    show_self: NDArray[numpy.bool_]
    show_particles: NDArray[numpy.bool_]

    @classmethod
    def of(cls, depsgraph: bpy.types.Depsgraph, /, *, where: Callable[[bpy.types.Object], bool] = lambda _: True) -> Self:
        """Copies the instances of the objects `where` accepts, asked once for each original object."""
        rows = tuple(map(_drawn, depsgraph.object_instances))
        accepted = {source: where(source) for source in dict.fromkeys(source for source, _ in rows if source is not None)}
        kept = numpy.fromiter((source is not None and accepted[source] for source, _ in rows), dtype=numpy.bool_, count=len(rows))
        chosen = tuple(row for row, keep in zip(rows, kept, strict=True) if keep)
        objects = {source: index for index, source in enumerate(dict.fromkeys(source for source, _ in chosen if source is not None))}
        instancers = {maker: index for index, maker in enumerate(dict.fromkeys(maker for _, maker in chosen if maker is not None))}

        def column[T: numpy.generic[object]](name: str, dtype: type[T], /) -> NDArray[T]:
            return member_values(depsgraph, "object_instances", name, dtype)[kept]

        return cls(
            objects=tuple(map(IdReference.of, objects)),
            object_indices=numpy.fromiter((objects[source] for source, _ in chosen if source is not None), dtype=numpy.int32, count=len(chosen)),
            instancers=tuple((IdReference.of(maker), system) for maker, system in instancers),
            instancer_indices=numpy.fromiter((-1 if maker is None else instancers[maker] for _, maker in chosen), dtype=numpy.int32, count=len(chosen)),
            matrix_world=column("matrix_world", numpy.float32),
            persistent_id=column("persistent_id", numpy.int32),
            random_id=column("random_id", numpy.uint32),
            orco=column("orco", numpy.float32),
            uv=column("uv", numpy.float32),
            show_self=column("show_self", numpy.bool_),
            show_particles=column("show_particles", numpy.bool_),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def _drawn(item: bpy.types.DepsgraphObjectInstance, /) -> tuple[bpy.types.Object | None, tuple[bpy.types.Object, str | None] | None]:
    evaluated, parent, system = item.instance_object if item.is_instance else item.object, item.parent, item.particle_system
    source = evaluated.original if evaluated is not None else None
    maker = parent.original if parent is not None else None
    return (source if isinstance(source, bpy.types.Object) else None, (maker, system.name if system is not None else None) if isinstance(maker, bpy.types.Object) else None)


def evaluated_depsgraph(view_layer: bpy.types.ViewLayer, *, context: bpy.types.Context | None = None) -> Outcome[bpy.types.Depsgraph]:
    """Returns the layer's updated dependency graph in the supplied context."""
    host = bpy.context if context is None else context
    try:
        with host.temp_override(scene=view_layer.id_data, view_layer=view_layer):
            return Ok(host.evaluated_depsgraph_get())
    except (ReferenceError, RuntimeError, TypeError, ValueError) as error:
        return Error(Fault.of(BlenderReason.REFUSED, view_layer, error))


def evaluate_frames[T](view_layer: bpy.types.ViewLayer, moments: Iterable[SceneFrame], read: Callable[[bpy.types.Depsgraph], Outcome[T]], /) -> Outcome[tuple[T, ...]]:
    """Reads detached values at each frame, evaluating a repeated one once and stopping at the first fault, and puts the scene back at the frame and camera it had."""
    requested = tuple(moments)

    def sampled(scene: bpy.types.Scene) -> Outcome[tuple[T, ...]]:
        def at(moment: SceneFrame, /) -> Outcome[tuple[SceneFrame, T]]:
            if moment != SceneFrame.of(scene):
                moment.apply(scene)
            return evaluated_depsgraph(view_layer).bind(read).map(lambda value: (moment, value))

        with ExitStack() as restore:
            SceneFrame.preserve(restore, scene)
            return completed(map(at, dict.fromkeys(requested))).map(lambda values: tuple(map(dict(values).__getitem__, requested)))

    owner = view_layer.id_data
    return option.of_optional(owner if isinstance(owner, bpy.types.Scene) else None).to_result_with(lambda: Fault.of(Reason.ABSENT, view_layer, member=bpy.types.Scene)).bind(sampled)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ObjectInstances", "SceneFrame", "evaluate_frames", "evaluated_depsgraph"]
