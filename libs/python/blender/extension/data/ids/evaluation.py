"""Evaluated dependency graphs, durable updates, copied instances, and scoped geometry."""

from collections.abc import Generator
from contextlib import contextmanager, ExitStack
from functools import partial
from typing import Self

import bpy
from expression import NOTHING, Option, option, Result, Some
from expression.extra.result import catch
from mathutils import Vector
import msgspec

from rasm.records.faults import Fault, Outcome, Reason

from ...errors import HostReason
from ..lifecycle.events import Change
from .references import Handle

# --- [MODELS] ---------------------------------------------------------------------------


class Update(msgspec.Struct, frozen=True, kw_only=True):
    """Original ID changes kept past handler call."""

    handle: Handle[bpy.types.ID]
    changes: Change

    @classmethod
    def of(cls, item: bpy.types.DepsgraphUpdate) -> Option[Self]:
        """Copies native update during handler call, Nothing for an update naming no ID."""
        return option.of_optional(item.id).map(lambda block: cls(handle=Handle.of(block), changes=Change.of(item)))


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


class Hit(msgspec.Struct, frozen=True, kw_only=True):
    """Object-space surface hit with location and normal coordinate tuples."""

    location: tuple[float, ...]
    normal: tuple[float, ...]
    face: int


# --- [OPERATIONS] -----------------------------------------------------------------------


def instances(depsgraph: bpy.types.Depsgraph) -> tuple[Instance, ...]:
    """Copies instance values within the native iterator's lifetime."""

    def copied(item: bpy.types.DepsgraphObjectInstance) -> Option[Instance]:
        def instancing(instancer: bpy.types.Object) -> Instancing:
            return Instancing(
                instancer=instancer,
                persistent_id=tuple(item.persistent_id),
                random_id=item.random_id,
                orco=item.orco[:],
                uv=tuple(item.uv),
                particle_system=option.of_optional(item.particle_system).map(lambda system: system.name),
            )

        return (
            option
            .of_optional(item.instance_object if item.is_instance else item.object)
            .bind(lambda evaluated: option.of_optional(evaluated.original))
            .map(
                lambda source: Instance(
                    source=source,
                    matrix=tuple(row[:] for row in item.matrix_world[:]),
                    show_self=item.show_self,
                    show_particles=item.show_particles,
                    instancing=option.of_optional(item.parent).bind(lambda parent: option.of_optional(parent.original)).map(instancing),
                )
            )
        )

    return tuple(instance for item in depsgraph.object_instances for instance in copied(item).to_list())


def evaluated_depsgraph(view_layer: bpy.types.ViewLayer) -> Outcome[bpy.types.Depsgraph]:
    """Returns the layer's ensured, updated dependency graph, refused fault while evaluation runs."""
    with bpy.context.temp_override(scene=view_layer.id_data, view_layer=view_layer):
        return catch(bpy.context.evaluated_depsgraph_get, exception=RuntimeError)().map_error(partial(Fault.of, HostReason.REFUSED, view_layer))


@contextmanager
def meshed(source: bpy.types.Object, depsgraph: bpy.types.Depsgraph, *, preserve_all_data_layers: bool = False) -> Generator[Outcome[bpy.types.Mesh]]:
    """Yields evaluated mesh, cleared at scope exit."""
    copy = source.evaluated_get(depsgraph)
    with ExitStack() as lifetime:
        lifetime.callback(copy.to_mesh_clear)
        yield (
            catch(copy.to_mesh, exception=RuntimeError)(preserve_all_data_layers=preserve_all_data_layers, depsgraph=depsgraph)
            .map_error(partial(Fault.of, HostReason.REFUSED, source))
            .bind(lambda mesh: option.of_optional(mesh).to_result_with(partial(Fault.of, Reason.ABSENT, source, member="to_mesh")))
        )


def hit(source: bpy.types.Object, depsgraph: bpy.types.Depsgraph, origin: Vector, distance: float, direction: Option[Vector] = NOTHING) -> Outcome[Option[Hit]]:
    """Returns object-space surface hit, Nothing on miss.

    Args:
        source: Object whose evaluated surface the query tests.
        depsgraph: Evaluation the surface reads.
        origin: Object-space query point.
        distance: Farthest hit distance.
        direction: Ray direction casting from origin, Nothing for the nearest surface point.

    Returns:
        Optional hit, refused fault for a refused query.
    """
    queried: Result[tuple[bool, Vector, Vector, int], RuntimeError] = direction.map(
        lambda toward: catch(source.ray_cast, exception=RuntimeError)(origin, toward, distance=distance, depsgraph=depsgraph)
    ).default_with(lambda: catch(source.closest_point_on_mesh, exception=RuntimeError)(origin, distance=distance, depsgraph=depsgraph))
    return queried.map(lambda found: Some(found).filter(lambda held: held[0]).map(lambda held: Hit(location=held[1][:], normal=held[2][:], face=held[3]))).map_error(
        partial(Fault.of, HostReason.REFUSED, source)
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Hit", "Instance", "Instancing", "Update", "evaluated_depsgraph", "hit", "instances", "meshed"]
