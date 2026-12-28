"""The objects of a scene read at each step of a simulation, as the records its solver takes, in the axes of the box and in meters."""

from collections.abc import Generator, Mapping
from contextlib import ExitStack
from functools import partial
import math
from types import MappingProxyType
from typing import Final, Self

import bmesh
import bpy
from expression import Error, Ok
from mathutils import Matrix, Vector
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.addons.addon import Addon
from rasm.addons.settings.attachments import Attached
from rasm.bindings.values import Records
from rasm.datablocks.evaluation.depsgraph import evaluated_depsgraph, SceneFrame
from rasm.datablocks.evaluation.geometry import evaluated_mesh
from rasm.datablocks.rna.descriptors import member_values
from rasm.datablocks.rna.values import length_scale
from rasm.physics.settings import BODY, BoxSide, FluidBody, FluidDomain, FluidFuel, FluidPart, FluidRole, FluidShape, FluidSource, Medium, PART, SOURCE, SourceKind
from rasm.physics.shapes import MeshField, Surface
from rasm.physics.volumes import DOMAIN
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.hashes import content_hash
from rasm.records.progress import continued
from rasm.solvers.simulations import SolverLibrary

# --- [VALUES] ---------------------------------------------------------------------------

_COURANT: Final = 2.0
_STEPS: Final = 16
_CYCLES: Final = 2
_CUT_ABOVE: Final = 8.0
_ALWAYS: Final = (0.0, 1e9)
_FIRST_SIDES: Final = (BoxSide.LEFT, BoxSide.FRONT, BoxSide.BELOW)
_LAST_SIDES: Final = (BoxSide.RIGHT, BoxSide.BACK, BoxSide.ABOVE)
_LOOKS: Final = {SourceKind.SMOKE: "cold_fog", SourceKind.FIRE: "hearth", SourceKind.COLD_FOG: "cold_fog", SourceKind.INK: "ink_drop", SourceKind.WIND: "plain"}

# --- [TYPES] ----------------------------------------------------------------------------


class Box(msgspec.Struct, frozen=True, kw_only=True):
    """Box of a domain in meters: its first corner and size along its own axes, and the meters one unit of its object spans on each."""

    origin: tuple[float, float, float]
    size: tuple[float, float, float]
    unit: tuple[float, float, float]

    @classmethod
    def of(cls, item: bpy.types.Object, scale: float, /) -> Outcome[Self]:
        """Reads the bounds of an object, a fault for one without a volume."""
        corners = numpy.asarray(item.bound_box, dtype=numpy.float64)
        unit = scale * numpy.asarray(item.matrix_world.to_scale(), dtype=numpy.float64)
        ends = numpy.sort(numpy.stack((corners.min(axis=0), corners.max(axis=0))) * unit, axis=0)
        size = ends[1] - ends[0]
        if not (size > 0.0).all():
            return Error(Fault.of(Reason.OUTSIDE, item, tuple(size.tolist()), member="a box with a width, a depth and a height"))
        return Ok(cls(origin=_three(ends[0]), size=_three(size), unit=_three(unit)))

    def holds(self, corners: NDArray[numpy.float64], /) -> bool:
        """Whether some of the bounds of these points lies in the box."""
        first = numpy.asarray(self.origin)
        return bool((corners.min(axis=0) < first + self.size).all() and (corners.max(axis=0) > first).all())


class Recording(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Everything a solver needs of a scene, with nothing of Blender in it.

    - `made`: Records the solver is made from
    - `moments`: Its scene at each step, `step` seconds apart
    - `first`, `stride`: Step of the first frame shown, and steps from one frame to the next
    - `quantities`: What the frames show, by the names of the solver
    - `air`: Kelvin of what fills the box
    """

    box: Box
    made: Mapping[str, object]
    moments: tuple[Mapping[str, object], ...]
    step: float
    first: int
    stride: int
    quantities: tuple[str, ...]
    air: float

    @property
    def frames(self) -> range:
        """Steps that are frames of the scene."""
        return range(self.first, len(self.moments), self.stride)


class _Row(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """What an object states of itself at one step, with the noises its numbers follow by name."""

    values: Mapping[str, object]
    fields: Mapping[str, object] = MappingProxyType({})
    dyed: bool = False


class _Moment(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Scene of the solver at one step, whether a source dyes its smoke in it, and where everything lay for the next one to move from."""

    scene: Mapping[str, object]
    dyed: bool
    placements: Mapping[str, Matrix]
    location: Vector
    travel: Vector | None


class _Reader(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """What reads the objects of a scene at the frame it stands at."""

    scene: bpy.types.Scene
    view_layer: bpy.types.ViewLayer
    domain: bpy.types.Object
    settings: Attached[FluidDomain]
    sources: Attached[FluidSource]
    bodies: Attached[FluidBody]
    parts: tuple[tuple[bpy.types.Object, FluidRole], ...]
    records: Records
    box: Box
    step: float
    fuel: FluidFuel | None
    surfaces: dict[Surface, Surface]

    @property
    def scale(self) -> float:
        """Meters of a unit of the scene."""
        return length_scale(self.scene)

    @property
    def cell(self) -> float:
        """Meters of a cell of the motion."""
        return max(self.box.size) / self.settings.struct(self.domain).cells

    @property
    def air(self) -> float:
        """Kelvin of what fills the box."""
        return self.look("simulation_air", self.settings.struct(self.domain).medium.lower())["temperature"][0]

    def look(self, record: str, name: str, /) -> Mapping[str, tuple[float, ...]]:
        """Reads the numbers of a look of the solver by member, those at 0 left out."""
        values = self.records.listing.descriptions[record].presets[name].values
        return {path: tuple(lane for lane in lanes if lane is not None) for path, lanes in values.items()}

    def moment(self, before: _Moment | None, graph: bpy.types.Depsgraph, /) -> Outcome[_Moment]:
        """States the scene of the solver at the frame Blender stands at, moved from the step before."""
        domain = self.domain.evaluated_get(graph)
        location, rotation, _ = domain.matrix_world.decompose()
        inverse = Matrix.Scale(self.scale, 4) @ Matrix.LocRotScale(location, rotation, None).inverted()
        travel = Vector((0.0, 0.0, 0.0)) if before is None else (location - before.location) * self.scale / self.step
        pull = Vector((0.0, 0.0, 0.0)) if before is None or before.travel is None else (travel - before.travel) / self.step
        settings, back = self.settings.struct(domain), rotation.inverted()
        gravity = Vector(self.scene.gravity) if self.scene.use_gravity else Vector((0.0, 0.0, 0.0))
        medium = settings.medium.lower()
        fluid = {
            "base": medium,
            "gravity": _three(back @ (gravity - pull)),
            "buoyancy": settings.buoyancy,
            "wind": _three(back @ (Vector(settings.wind) * self.scale - travel)),
            "drag": settings.drag,
            "fading": {"temperature": settings.cooling, "smoke": settings.fading},
            "confinement": settings.swirl,
        }

        def placed(index: int, item: bpy.types.Object, role: FluidRole) -> Outcome[tuple[str, FluidRole, Matrix, _Row | None]]:
            live = item.evaluated_get(graph)
            placement, build = inverse @ live.matrix_world, partial(self._source, index) if role is FluidRole.SOURCE else self._body
            earlier = None if before is None else before.placements.get(item.name_full)
            return build(live, graph, placement, earlier).map(lambda row: (item.name_full, role, placement, row))

        def stated(found: tuple[tuple[str, FluidRole, Matrix, _Row | None], ...]) -> _Moment:
            sources, bodies = (tuple(row for _, role, _, row in found if role is wanted and row is not None) for wanted in (FluidRole.SOURCE, FluidRole.BODY))
            fields = {name: noise for row in sources for name, noise in row.fields.items()}
            scene = {
                "base": None,
                "fluid": fluid,
                "air": medium,
                "fuel": {"base": None} if self.fuel is None else self.fuel.name.lower(),
                **({"fields": fields} if fields else {}),
                "sources": tuple(row.values for row in sources),
                "bodies": tuple(row.values for row in bodies),
            }
            return _Moment(
                scene=scene, dyed=any(row.dyed for row in sources), placements={name: placement for name, _, placement, _ in found}, location=location, travel=None if before is None else travel
            )

        return accumulated(placed(index, item, role) for index, (item, role) in enumerate(self.parts)).map(stated)

    def recording(self, moments: tuple[_Moment, ...], /, *, first: int, stride: int) -> Recording:
        """States what the solver is made from, and which quantities the frames hold."""
        settings, dyed = self.settings.struct(self.domain), any(moment.dyed for moment in moments)
        burning = ("temperature", "burning") if self.fuel is not None else ()
        quantities = ("smoke", *burning, *(("color",) if dyed else ()), *(("motion",) if settings.use_velocity else ()))
        numbers = self.records.listing.interface.cases["simulation_quantity"]
        tracked = sum(1 << numbers[name] for name in quantities if name in {"color", "motion"})
        lower, upper = (tuple("closed" if side in settings.closed else "open" for side in sides) for sides in (_FIRST_SIDES, _LAST_SIDES))
        resolution = {"cell": self.cell, "refinement": settings.refinement, "courant": _COURANT, "steps": _STEPS, "cycles": _CYCLES}
        return Recording(
            box=self.box,
            made={"domain": {"origin": self.box.origin, "size": self.box.size, "lower": lower, "upper": upper}, "resolution": resolution},
            moments=tuple({**moment.scene, "tracked": tracked} for moment in moments),
            step=self.step,
            first=first,
            stride=stride,
            quantities=quantities,
            air=self.air,
        )

    # --- [ROWS]

    def _source(self, index: int, item: bpy.types.Object, graph: bpy.types.Depsgraph, placement: Matrix, before: Matrix | None, /) -> Outcome[_Row | None]:
        """States what an object gives, nothing while it is shut or stands outside."""
        source = self.sources.struct(item)
        kind, amount = SourceKind(source.kind), source.amount
        look, (middle, extent) = self.look("simulation_fluid_source", _LOOKS[kind]), _bounds(item, placement)
        travel, _ = _motion(before, placement, middle, self.step)
        velocity = placement.to_quaternion() @ (Vector(source.velocity) * self.scale) + source.follow * travel
        moving = {"velocity": _three(velocity), "push": self.look("simulation_fluid_source", "kettle")["push"][0], "mouth": {"unsteadiness": source.unsteadiness, "seed": source.seed}}
        dyed = kind in {SourceKind.SMOKE, SourceKind.COLD_FOG, SourceKind.INK} and tuple(source.color) != (1.0, 1.0, 1.0)
        matter = {"smoke": amount * look.get("matter.smoke", (0.0,))[0], **({"color": _three(source.color)} if dyed else {})}
        name = f"patches_{index}"

        def given(rate: float) -> object:
            return rate if source.patches == 0.0 else {"field": name, "lane": "y", "value": rate, "knots": ((0.0, 0.0), (1.0, rate)), "blend": "linear"}

        rates = {part: given(look[f"rates.{part}"][0]) for part in ("temperature", "smoke") if f"rates.{part}" in look}
        match kind:
            case SourceKind.FIRE if self.fuel is not None:
                heat = self.look("simulation_fuel", self.fuel.name.lower())["heat"][0]
                gives = {"rates": {**rates, "fuel": given(amount * _burner(source.flame_height * self.scale, extent) / heat)}}
            case SourceKind.SMOKE:
                gives = {"matter": {"temperature": max(self.air + source.warmth, 0.0), **matter}, "rates": rates}
            case SourceKind.COLD_FOG:
                gives = {"matter": matter, "rates": rates}
            case SourceKind.INK:
                gives = {"matter": matter, "rates": rates, "active": _ALWAYS}
            case _:
                gives = {}
        noise = {"stage": "field_noise", "place": {"basis": "site"}, "wavelength": (source.patches * self.scale,) * 3, "evolution": 3.0, "seed": source.seed + 1, "basis": "perlin"}
        fields = {name: {**noise, "octaves": {"detail": 0.0, "roughness": 0.5, "lacunarity": 2.0}}} if source.patches > 0.0 and gives else {}
        row = {"base": _LOOKS[kind], **gives, **(moving if velocity.length > 0.0 else {})}
        shaped = Ok(None) if amount == 0.0 else self._shaped(item, graph, placement, FluidShape(source.shape), source.growth)
        return shaped.map(lambda shape: None if shape is None else _Row(values={**row, "shape": shape}, fields=fields, dyed=dyed))

    def _body(self, item: bpy.types.Object, graph: bpy.types.Depsgraph, placement: Matrix, before: Matrix | None, /) -> Outcome[_Row | None]:
        """States how an object stands in the way, nothing while it stands outside."""
        body, middle = self.bodies.struct(item), _bounds(item, placement)[0]
        velocity, spin = _motion(before, placement, middle, self.step)
        row = {"velocity": _three(velocity), "spin": _three(spin), "openness": body.openness, "temperature": max(self.air + body.warmth, 0.0), "warming": body.warming if body.warmth != 0.0 else 0.0}
        return self._shaped(item, graph, placement, FluidShape(body.shape), body.growth).map(lambda shape: None if shape is None else _Row(values={**row, "shape": shape}))

    # --- [SHAPES]

    def _shaped(self, item: bpy.types.Object, graph: bpy.types.Depsgraph, placement: Matrix, kind: FluidShape, growth: float, /) -> Outcome[Mapping[str, object] | None]:
        """States the shape of an object, nothing for one whose bounds lie outside the box. A mesh without a thickness and an object without a mesh take their bounds."""
        middle, extent = _bounds(item, placement)
        reach, turn = growth * self.scale, placement.to_quaternion()
        grown = extent + Vector((reach, reach, reach))
        corners = numpy.asarray([tuple(placement @ Vector(corner)) for corner in _corners(item)], dtype=numpy.float64)
        ends = numpy.stack((corners.min(axis=0) - reach, corners.max(axis=0) + reach))
        if not self.box.holds(ends):
            return Ok(None)
        solid = isinstance(item.data, bpy.types.Mesh | bpy.types.Curve | bpy.types.MetaBall) and (reach > 0.0 or min(extent) > 0.0)
        if kind is FluidShape.MESH and solid:
            return self._surface(item, graph, placement, ends).map(lambda found: self._measuring(*found, ends, reach).shape)
        radius = min(grown) if kind is FluidShape.BALL else 0.0
        return Ok({"center": _three(middle), "extent": _three(grown), "radius": radius, "turn": (turn.x, turn.y, turn.z, turn.w)})

    def _measuring(self, surface: Surface, placement: tuple[float, ...], ends: NDArray[numpy.float64], reach: float, /) -> MeshField:
        """Has the way to a surface measured at every half cell of the motion, over the part of its bounds that lies in the box."""
        cell = 0.5 * self.cell
        first = numpy.asarray(self.box.origin)
        low, high = numpy.maximum(ends[0] - 3.0 * cell, first - 2.0 * cell), numpy.minimum(ends[1] + 3.0 * cell, first + self.box.size + 2.0 * cell)
        return MeshField(surface=surface, placement=placement, growth=reach, low=_three(low), high=_three(high), cell=cell)

    def _surface(self, item: bpy.types.Object, graph: bpy.types.Depsgraph, placement: Matrix, ends: NDArray[numpy.float64], /) -> Outcome[tuple[Surface, tuple[float, ...]]]:
        """Copies the triangles of an object once for all steps that read the same. Those of one far larger than the box are cut off beside it, and placed already."""
        wide = bool((ends[1] - ends[0] > _CUT_ABOVE * numpy.asarray(self.box.size)).any())

        def triangles(mesh: bpy.types.Mesh) -> tuple[NDArray[numpy.float32], NDArray[numpy.uint32]]:
            mesh.calc_loop_triangles()
            return member_values(mesh, "vertices", "co", numpy.float32), member_values(mesh, "loop_triangles", "vertices", numpy.int32).astype(numpy.uint32)

        def shared(arrays: tuple[NDArray[numpy.float32], NDArray[numpy.uint32]]) -> tuple[Surface, tuple[float, ...]]:
            surface = Surface(*arrays, content_hash(Surface, arrays=arrays))
            return self.surfaces.setdefault(surface, surface), tuple(value for row in (Matrix.Identity(4) if wide else placement) for value in row)

        with evaluated_mesh(item, graph) as held:
            return held.map(lambda mesh: _cut(mesh, placement, self.box) if wide else triangles(mesh)).map(shared)


# --- [OPERATIONS] -----------------------------------------------------------------------


def recorded(addon: Addon, scene: bpy.types.Scene, view_layer: bpy.types.ViewLayer, domain: bpy.types.Object, /) -> Generator[float, None, Outcome[Recording]]:
    """Reads every step of a simulation, and puts the scene back at its frame. An object takes part while the view layer shows it, one that a render alone hides included.

    Returns:
        Recording, or a fault for a box without a volume, fire in water, a mesh that cannot be read or an install without the listing of the solver.

    Yields:
        Share of the steps read.
    """
    return (yield from continued(_reader(addon, scene, view_layer, domain), _recording))


def _recording(reader: _Reader, /) -> Generator[float, None, Outcome[Recording]]:
    """Reads the steps one after the other, each moved from the one before."""
    scene, settings = reader.scene, reader.settings.struct(reader.domain)
    rate, stride = scene.render.fps / scene.render.fps_base, settings.substeps
    lead = math.ceil(settings.lead * rate)
    count, start = (lead + scene.frame_end - scene.frame_start) * stride + 1, scene.frame_start - lead
    moments = list[_Moment]()
    with ExitStack() as restore:
        SceneFrame.preserve(restore, scene)
        for index in range(count):
            SceneFrame(start + index // stride, index % stride / stride).apply(scene)
            read = evaluated_depsgraph(reader.view_layer).bind(partial(reader.moment, moments[-1] if moments else None))
            if isinstance(read, Error):
                return read
            moments.append(read.ok)
            yield (index + 1) / count
    return Ok(reader.recording(tuple(moments), first=lead * stride, stride=stride))


def _reader(addon: Addon, scene: bpy.types.Scene, view_layer: bpy.types.ViewLayer, domain: bpy.types.Object, /) -> Outcome[_Reader]:
    """Finds the objects that take part, and the box."""

    def built(records: Records, parts: Attached[FluidPart], settings: Attached[FluidDomain], sources: Attached[FluidSource], bodies: Attached[FluidBody], box: Box) -> Outcome[_Reader]:
        chosen = settings.struct(domain).objects
        held = view_layer.objects if chosen is None else (item for item in chosen.all_objects if item.name in view_layer.objects)
        roles = tuple((item, FluidRole(parts.struct(item).role)) for item in held if item != domain)
        taking = tuple((item, role) for item, role in roles if role in {FluidRole.SOURCE, FluidRole.BODY})
        burns = any(role is FluidRole.SOURCE and sources.struct(item).kind == SourceKind.FIRE for item, role in taking)
        if burns and settings.struct(domain).medium != Medium.AIR:
            return Error(Fault.of(Reason.OUTSIDE, domain, settings.struct(domain).medium, member="a box of air, as nothing burns in water"))
        step = scene.render.fps_base / (scene.render.fps * settings.struct(domain).substeps)
        fuel = FluidFuel(settings.struct(domain).fuel) if burns else None
        return Ok(
            _Reader(scene=scene, view_layer=view_layer, domain=domain, settings=settings, sources=sources, bodies=bodies, parts=taking, records=records, box=box, step=step, fuel=fuel, surfaces={})
        )

    box = Box.of(domain, length_scale(scene))
    return combined(Records.read(SolverLibrary.shipped), PART.bound(addon), DOMAIN.bound(addon), SOURCE.bound(addon), BODY.bound(addon), box).bind(built)


def _burner(height: float, extent: Vector, /) -> float:
    """Watts of a fire whose flames stand so high on average over a bed so wide, after Heskestad (1983)."""
    width = math.sqrt(16.0 * extent.x * extent.y / math.pi)
    return 1000.0 * ((height + 1.02 * width) / 0.235) ** 2.5


def _motion(before: Matrix | None, now: Matrix, about: Vector, interval: float, /) -> tuple[Vector, Vector]:
    """Velocity of an object at a point of it, and its turning rate, over the step it moved in."""
    if before is None:
        return Vector((0.0, 0.0, 0.0)), Vector((0.0, 0.0, 0.0))
    axis, angle = (now.to_quaternion() @ before.to_quaternion().inverted()).to_axis_angle()
    travel = about - before @ (now.inverted_safe() @ about)
    return travel / interval, axis * (math.remainder(angle, math.tau) / interval)


def _corners(item: bpy.types.Object, /) -> tuple[tuple[float, float, float], ...]:
    """Corners of the bounds of an object along its own axes, the display size of one without data."""
    reach = item.empty_display_size
    return tuple((x, y, z) for x in (-reach, reach) for y in (-reach, reach) for z in (-reach, reach)) if item.data is None else tuple(_three(corner) for corner in item.bound_box)


def _bounds(item: bpy.types.Object, placement: Matrix, /) -> tuple[Vector, Vector]:
    """Middle of the bounds of an object in the box, and half their size along the object's own axes."""
    corners, (_, _, scale) = numpy.asarray(_corners(item), dtype=numpy.float64), placement.decompose()
    first, last = corners.min(axis=0), corners.max(axis=0)
    return placement @ Vector(((first + last) / 2.0).tolist()), Vector([abs(share) * half for share, half in zip(scale, ((last - first) / 2.0).tolist(), strict=True)])


def _cut(mesh: bpy.types.Mesh, placement: Matrix, box: Box, /) -> tuple[NDArray[numpy.float32], NDArray[numpy.uint32]]:
    """Copies the triangles of a mesh that lie in the box or an eighth of it past its sides, the cuts closed where the mesh was."""
    with ExitStack() as release:
        held = bmesh.new()
        release.callback(held.free)
        held.from_mesh(mesh)
        held.transform(placement)
        for axis, side in ((axis, side) for axis in range(3) for side in (-1.0, 1.0)):
            normal, middle = Vector([side if index == axis else 0.0 for index in range(3)]), Vector([start + span / 2.0 for start, span in zip(box.origin, box.size, strict=True)])
            cut = bmesh.ops.bisect_plane(held, geom=(*held.verts, *held.edges, *held.faces), plane_co=middle + normal * (0.625 * box.size[axis]), plane_no=normal, clear_outer=True)
            rims = [edge for edge in cut["geom_cut"] if isinstance(edge, bmesh.types.BMEdge)]
            bmesh.ops.triangle_fill(held, use_beauty=False, use_dissolve=False, edges=rims, normal=normal)
        bmesh.ops.triangulate(held, faces=held.faces[:])
        held.verts.index_update()
        points = numpy.asarray([tuple(vertex.co) for vertex in held.verts], dtype=numpy.float32).reshape(-1, 3)
        return points, numpy.asarray([[vertex.index for vertex in face.verts] for face in held.faces], dtype=numpy.uint32).reshape(-1, 3)


def _three(values: Vector | NDArray[numpy.float64] | bpy.types.bpy_prop_array[float], /) -> tuple[float, float, float]:
    x, y, z = map(float, values)
    return x, y, z


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Box", "Recording", "recorded"]
