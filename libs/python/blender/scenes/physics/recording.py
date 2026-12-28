"""The objects of a scene read at each step of a simulation, as the records its solver takes, in the axes of the box and in meters."""

from collections.abc import Generator, Iterable, Mapping
from contextlib import ExitStack
from functools import partial
import math
from time import monotonic
from types import MappingProxyType
from typing import Final, Self

import bmesh
import bpy
from expression import Error, Ok
from mathutils import Color, Matrix, Vector
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.addons.addon import Addon
from rasm.addons.settings.attachments import Attached
from rasm.bindings.values import Records
from rasm.datablocks.evaluation.depsgraph import dynamic_overrides, evaluated_depsgraph, ObjectInstances, SceneFrame
from rasm.datablocks.evaluation.geometry import evaluated_mesh
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.descriptors import member_values
from rasm.datablocks.rna.structs import PropertyArray
from rasm.datablocks.rna.values import length_scale
from rasm.nodes.trees.links import nested
from rasm.physics.settings import BODY, BoxSide, FluidBody, FluidDomain, FluidFuel, FluidPart, FluidRole, FluidShape, FluidSource, Medium, PART, SOURCE, SourceKind
from rasm.physics.shapes import MeshField, Surface
from rasm.physics.volumes import DOMAIN
from rasm.records.faults import accumulated, combined, Fault, Outcome, present, Reason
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
        unit = scale * numpy.asarray(item.matrix_world.decompose()[2], dtype=numpy.float64)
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
    burning: bool = False


class _Instance(msgspec.Struct, frozen=True):
    """One occurrence of a source or obstacle across frames, independent of drawing order."""

    source: IdReference[bpy.types.Object]
    maker: tuple[IdReference[bpy.types.Object], str | None] | None
    path: tuple[int, ...]


class _Moment(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Scene of the solver at one step, whether a source dyes its smoke in it, and where everything lay for the next one to move from."""

    scene: Mapping[str, object]
    dyed: bool
    burning: bool
    placements: Mapping[_Instance, Matrix]
    location: tuple[float, float, float]
    travel: tuple[float, float, float] | None


class _Reader(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """What reads the objects of a scene at the frame it stands at."""

    scene: IdReference[bpy.types.Scene]
    layer: int
    domain: IdReference[bpy.types.Object]
    settings: Attached[FluidDomain]
    sources: Attached[FluidSource]
    bodies: Attached[FluidBody]
    parts: Attached[FluidPart]
    records: Records
    box: Box
    step: float
    scale: float
    cell: float
    medium: Medium
    span: range
    first: int
    stride: int
    refinement: int
    closed: frozenset[str]
    use_velocity: bool
    fuel: FluidFuel
    surfaces: dict[Surface, Surface]

    @property
    def air(self) -> float:
        """Kelvin of what fills the box."""
        return self.look("simulation_air", self.medium.name.lower())["temperature"][0]

    def look(self, record: str, name: str, /) -> Mapping[str, tuple[float, ...]]:
        """Reads the numbers of a look of the solver by member, those at 0 left out."""
        values = self.records.listing.descriptions[record].presets[name].values
        return {path: tuple(lane for lane in lanes if lane is not None) for path, lanes in values.items()}

    def sample(self, moments: list[_Moment], count: int, /) -> Outcome[None]:
        """Reads a slice, or a whole simulation that loses its state on a jump, before returning the frame and camera."""

        def read(scene: bpy.types.Scene, domain: bpy.types.Object) -> Outcome[None]:
            found = next((layer for layer in scene.view_layers if layer.as_pointer() == self.layer), None)
            return present(scene, bpy.types.ViewLayer, found).bind(partial(advance, scene, domain))

        def advance(scene: bpy.types.Scene, domain: bpy.types.Object, layer: bpy.types.ViewLayer) -> Outcome[None]:
            start, stride = self.span.start, self.stride
            zones, first = (), None
            if not moments:
                graph = evaluated_depsgraph(layer)
                if isinstance(graph, Error):
                    return graph
                objects = tuple(dict.fromkeys((*layer.objects, *(item for block in graph.ok.ids if isinstance(item := block.original, bpy.types.Object)))))
                zones = tuple(filter(_zones, objects))
                first = min(_starts(scene, objects, self.span, zones), default=None)
            manager = bpy.context.window_manager if first is not None else None
            with ExitStack() as restore:
                SceneFrame.preserve(restore, scene)
                if manager is not None:
                    manager.progress_begin(0.0, 1.0)
                    restore.callback(manager.progress_end)
                if first is not None:
                    caches: dict[bpy.types.ID, dict[str, bool]] = {item: {"use_simulation_cache": True} for item in zones if stride > 1 and not item.use_simulation_cache}
                    if caches:
                        cached = restore.enter_context(dynamic_overrides(layer, caches))
                        if isinstance(cached, Error):
                            return cached
                    original = scene.frame_current

                    def resume() -> None:
                        for frame in range(scene.frame_current + 1, original + 1):
                            scene.frame_set(frame)

                    restore.callback(resume)
                    for frame in range(first, start):
                        scene.frame_set(frame)
                until = monotonic() + self.step * stride
                for index in range(len(moments), count):
                    whole, part = divmod(index, stride)
                    if first is not None and part == 1:
                        scene.frame_set(start + whole + 1)
                    position = SceneFrame(start + whole, part / stride)
                    if SceneFrame.of(scene) != position:
                        position.apply(scene)
                    answer = evaluated_depsgraph(layer).bind(partial(self.moment, scene, domain, moments[-1] if moments else None))
                    if isinstance(answer, Error):
                        return answer
                    if moments:
                        moments[-1] = msgspec.structs.replace(moments[-1], placements={})
                    moments.append(answer.ok)
                    if manager is not None:
                        manager.progress_update(len(moments) / count)
                    if first is None and monotonic() >= until:
                        break
            return Ok(None)

        return combined(self.scene.resolve(), self.domain.resolve()).bind(read)

    def moment(self, scene: bpy.types.Scene, box: bpy.types.Object, before: _Moment | None, graph: bpy.types.Depsgraph, /) -> Outcome[_Moment]:
        """States the scene of the solver at the frame Blender stands at, moved from the step before."""
        domain = box.evaluated_get(graph)
        location, rotation, _ = domain.matrix_world.decompose()
        inverse = Matrix.Scale(self.scale, 4) @ Matrix.LocRotScale(_three(location), rotation, None).inverted()
        travel = Vector((0.0, 0.0, 0.0)) if before is None else (location - Vector(before.location)) * self.scale / self.step
        pull = Vector((0.0, 0.0, 0.0)) if before is None or before.travel is None else (travel - Vector(before.travel)) / self.step
        settings, back = self.settings.struct(domain), rotation.inverted()
        gravity = scene.gravity if scene.use_gravity else Vector((0.0, 0.0, 0.0))
        medium = self.medium.name.lower()
        fluid = {
            "base": medium,
            "gravity": _three(back @ (gravity - pull)),
            "buoyancy": settings.buoyancy,
            "wind": _three(back @ (settings.wind * self.scale - travel)),
            "drag": settings.drag,
            "fading": {"temperature": settings.cooling, "smoke": settings.fading},
            "confinement": settings.swirl,
        }

        chosen = self.settings.struct(box).objects
        members = None if chosen is None else frozenset(map(IdReference.of, chosen.all_objects))
        drawn = ObjectInstances.of(graph, where=lambda item: item != box and self.parts.stored(item))
        objects = {reference: original.evaluated_get(graph) for reference, original in IdReference.live(drawn.objects).items()}
        roles = {reference: FluidRole(self.parts.struct(item).role) for reference, item in objects.items()}

        def taking() -> Iterable[tuple[_Instance, FluidRole, Matrix]]:
            for index in numpy.flatnonzero(drawn.show_self):
                source = drawn.objects[drawn.object_indices[index]]
                parent = drawn.instancer_indices[index]
                maker = drawn.instancers[parent] if parent >= 0 else None
                role = roles.get(source)
                included = members is None or source in members or (maker is not None and maker[0] in members)
                if included and (role is FluidRole.SOURCE or role is FluidRole.BODY):
                    key = _Instance(source, maker, tuple(drawn.persistent_id[index].tolist()))
                    yield key, role, inverse @ Matrix(drawn.matrix_world[index].tolist())

        def placed(index: int, key: _Instance, role: FluidRole, placement: Matrix) -> Outcome[tuple[_Instance, FluidRole, Matrix, _Row | None]]:
            build = partial(self._source, index) if role is FluidRole.SOURCE else self._body
            earlier = None if before is None else before.placements.get(key)
            return build(objects[key.source], graph, placement, earlier).map(lambda row: (key, role, placement, row))

        def stated(found: tuple[tuple[_Instance, FluidRole, Matrix, _Row | None], ...]) -> Outcome[_Moment]:
            sources, bodies = (tuple(row for _, role, _, row in found if role is wanted and row is not None) for wanted in (FluidRole.SOURCE, FluidRole.BODY))
            burning = any(row.burning for row in sources)
            if burning and self.medium is not Medium.AIR:
                return Error(Fault.of(Reason.OUTSIDE, box, self.medium, member="a box of air, as nothing burns in water"))
            fields = {name: noise for row in sources for name, noise in row.fields.items()}
            scene = {
                "base": None,
                "fluid": fluid,
                "air": medium,
                **({"fields": fields} if fields else {}),
                "sources": tuple(row.values for row in sources),
                "bodies": tuple(row.values for row in bodies),
            }
            return Ok(
                _Moment(
                    scene=scene,
                    dyed=any(row.dyed for row in sources),
                    burning=burning,
                    placements={key: placement for key, _, placement, _ in found},
                    location=_three(location),
                    travel=None if before is None else _three(travel),
                )
            )

        return accumulated(placed(index, *row) for index, row in enumerate(taking())).bind(stated)

    def recording(self, moments: tuple[_Moment, ...], /) -> Recording:
        """States what the solver is made from, and which quantities the frames hold."""
        dyed = any(moment.dyed for moment in moments)
        burning = ("temperature", "burning") if any(moment.burning for moment in moments) else ()
        quantities = ("smoke", *burning, *(("color",) if dyed else ()), *(("motion",) if self.use_velocity else ()))
        numbers = self.records.listing.interface.cases["simulation_quantity"]
        tracked = sum(1 << numbers[name] for name in quantities if name in {"color", "motion"})
        lower, upper = (tuple("closed" if side in self.closed else "open" for side in sides) for sides in (_FIRST_SIDES, _LAST_SIDES))
        resolution = {"cell": self.cell, "refinement": self.refinement, "courant": _COURANT, "steps": _STEPS, "cycles": _CYCLES}
        return Recording(
            box=self.box,
            made={"domain": {"origin": self.box.origin, "size": self.box.size, "lower": lower, "upper": upper}, "resolution": resolution},
            moments=tuple({**moment.scene, "fuel": self.fuel.name.lower() if burning else {"base": None}, "tracked": tracked} for moment in moments),
            step=self.step,
            first=self.first,
            stride=self.stride,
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
        velocity = placement.to_quaternion() @ (source.velocity * self.scale) + source.follow * travel
        moving = {"velocity": _three(velocity), "push": self.look("simulation_fluid_source", "kettle")["push"][0], "mouth": {"unsteadiness": source.unsteadiness, "seed": source.seed}}
        dyed = kind in {SourceKind.SMOKE, SourceKind.COLD_FOG, SourceKind.INK} and _three(source.color) != (1.0, 1.0, 1.0)
        matter = {"smoke": amount * look.get("matter.smoke", (0.0,))[0], **({"color": _three(source.color)} if dyed else {})}
        name = f"patches_{index}"

        def given(rate: float) -> object:
            return rate if source.patches == 0.0 else {"field": name, "lane": "y", "value": rate, "knots": ((0.0, 0.0), (1.0, rate)), "blend": "linear"}

        rates = {part: given(look[f"rates.{part}"][0]) for part in ("temperature", "smoke") if f"rates.{part}" in look}
        match kind:
            case SourceKind.FIRE:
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
        return shaped.map(lambda shape: None if shape is None else _Row(values={**row, "shape": shape}, fields=fields, dyed=dyed, burning=kind is SourceKind.FIRE))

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
        corners = numpy.asarray([_three(placement @ Vector(corner)) for corner in _corners(item)], dtype=numpy.float64)
        ends = numpy.stack((corners.min(axis=0) - reach, corners.max(axis=0) + reach))
        if not self.box.holds(ends) or (isinstance(item.data, bpy.types.Mesh) and not item.data.vertices):
            return Ok(None)
        solid = isinstance(item.data, bpy.types.Mesh | bpy.types.Curve | bpy.types.MetaBall) and (reach > 0.0 or min(_three(extent)) > 0.0)
        if kind is FluidShape.MESH and solid:
            return self._surface(item, graph, placement, ends).map(lambda found: self._measuring(*found, ends, reach).shape if len(found[0].triangles) else None)
        radius = min(_three(grown)) if kind is FluidShape.BALL else 0.0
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
        Steps yielding the share read and returning the recording, or a fault for a scene in playback, a box without a volume, fire in water, an unreadable mesh or a missing solver listing.
    """

    def built(records: Records, parts: Attached[FluidPart], settings: Attached[FluidDomain], sources: Attached[FluidSource], bodies: Attached[FluidBody], box: Box) -> _Reader:
        held = settings.struct(domain)
        rate = scene.render.fps / scene.render.fps_base
        lead = math.ceil(held.lead * rate)
        return _Reader(
            scene=IdReference.of(scene),
            layer=view_layer.as_pointer(),
            domain=IdReference.of(domain),
            settings=settings,
            sources=sources,
            bodies=bodies,
            parts=parts,
            records=records,
            box=box,
            step=1.0 / (rate * held.substeps),
            scale=scale,
            cell=max(box.size) / held.cells,
            span=range(scene.frame_start - lead, scene.frame_end + 1),
            first=lead * held.substeps,
            stride=held.substeps,
            closed=frozenset(held.closed),
            refinement=held.refinement,
            use_velocity=held.use_velocity,
            medium=Medium(held.medium),
            fuel=FluidFuel(held.fuel),
            surfaces={},
        )

    scale = length_scale(scene)
    reader = combined(Records.read(SolverLibrary.shipped), PART.bound(addon), DOMAIN.bound(addon), SOURCE.bound(addon), BODY.bound(addon), Box.of(domain, scale)).map(built)
    return continued(reader, partial(_recording, addon))


def _zones(item: bpy.types.Object, /) -> bool:
    """Whether any modifier on this object evaluates a simulation zone, whose bake state Blender does not expose."""
    groups = (modifier.node_group for modifier in item.modifiers if isinstance(modifier, bpy.types.NodesModifier) and modifier.show_viewport and modifier.node_group is not None)
    return any(isinstance(node, bpy.types.GeometryNodeSimulationOutput) for tree in nested(groups) for node in tree.nodes)


def _starts(scene: bpy.types.Scene, objects: tuple[bpy.types.Object, ...], span: range, zones: tuple[bpy.types.Object, ...], /) -> Iterable[int]:
    """First frames of the simulations that have to advance one whole frame at a time."""

    def unbaked(caches: Iterable[bpy.types.PointCache]) -> Iterable[int]:
        return (cache.frame_start for cache in caches if not cache.is_baked and cache.frame_start < span.stop)

    world = scene.rigidbody_world
    if world is not None and world.enabled:
        yield from unbaked((world.point_cache,))
    for item in objects:
        yield from unbaked(particle.point_cache for particle in item.particle_systems)
        for modifier in item.modifiers:
            match modifier:
                case bpy.types.ClothModifier(point_cache=cache) | bpy.types.SoftBodyModifier(point_cache=cache):
                    yield from unbaked((cache,))
                case bpy.types.DynamicPaintModifier(canvas_settings=bpy.types.DynamicPaintCanvasSettings(canvas_surfaces=surfaces)):
                    yield from unbaked(surface.point_cache for surface in surfaces)
                case bpy.types.FluidModifier(domain_settings=bpy.types.FluidDomainSettings(has_cache_baked_data=False) as domain):
                    yield domain.cache_frame_start
                case _:
                    continue
    for item in zones:
        yield scene.frame_start
        yield from (bake.frame_start for modifier in item.modifiers if isinstance(modifier, bpy.types.NodesModifier) for bake in modifier.bakes if bake.use_custom_simulation_frame_range)


def _recording(addon: Addon, reader: _Reader, /) -> Generator[float, None, Outcome[Recording]]:
    """Reads detached steps, returning control only after the scene is restored."""
    count = (len(reader.span) - 1) * reader.stride + 1
    moments = list[_Moment]()
    while len(moments) < count:
        if addon.scheduler.playing or bpy.app.is_job_running("RENDER") or bpy.app.is_job_running("RENDER_PREVIEW"):
            return Error(Fault.of(Reason.UNMET, reader.scene, member="a stopped timeline and no render while reading smoke"))
        read = reader.sample(moments, count)
        if isinstance(read, Error):
            return read
        yield len(moments) / count
    return Ok(reader.recording(tuple(moments)))


def _burner(height: float, extent: Vector, /) -> float:
    """Watts of a fire whose flames stand so high on average over a bed so wide, after Heskestad (1983)."""
    width = math.sqrt(16.0 * extent.x * extent.y / math.pi)
    return 1000.0 * math.pow((height + 1.02 * width) / 0.235, 2.5)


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
    return placement @ Vector(((first + last) / 2.0).tolist()), Vector([abs(share) * half for share, half in zip(_three(scale), ((last - first) / 2.0).tolist(), strict=True)])


def _cut(mesh: bpy.types.Mesh, placement: Matrix, box: Box, /) -> tuple[NDArray[numpy.float32], NDArray[numpy.uint32]]:
    """Copies the triangles of a mesh that lie in the box or an eighth of it past its sides, the cuts closed where the mesh was."""
    with ExitStack() as release:
        held = bmesh.new()
        release.callback(held.free)
        held.from_mesh(mesh)
        held.transform(placement)
        for axis, side in ((axis, side) for axis in range(3) for side in (-1.0, 1.0)):
            normal, middle = Vector([side if index == axis else 0.0 for index in range(3)]), Vector([start + span / 2.0 for start, span in zip(box.origin, box.size, strict=True)])
            cut = bmesh.ops.bisect_plane(held, geom=[*held.verts, *held.edges, *held.faces], plane_co=_three(middle + normal * (0.625 * box.size[axis])), plane_no=_three(normal), clear_outer=True)
            rims = [edge for edge in cut["geom_cut"] if isinstance(edge, bmesh.types.BMEdge)]
            bmesh.ops.triangle_fill(held, use_beauty=False, use_dissolve=False, edges=rims, normal=_three(normal))
        bmesh.ops.triangulate(held, faces=held.faces[:])
        held.verts.index_update()
        points = numpy.asarray([_three(vertex.co) for vertex in held.verts], dtype=numpy.float32).reshape(-1, 3)
        return points, numpy.asarray([[vertex.index for vertex in face.verts] for face in held.faces], dtype=numpy.uint32).reshape(-1, 3)


def _three(values: Color | Vector | NDArray[numpy.float64] | PropertyArray[float], /) -> tuple[float, float, float]:
    return float(values[0]), float(values[1]), float(values[2])


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Box", "Recording", "recorded"]
