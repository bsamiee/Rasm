"""What live shader nodes state over the texels of an object, baked by Cycles window by window on any machine."""

from collections.abc import Generator, Iterable, Mapping
from contextlib import ExitStack
from functools import cache, partial
from itertools import batched, starmap
from typing import Annotated, Final

import bpy
from expression import Error, identity, Ok
from mathutils import Color
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.blocks import build_id, copy_id
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.values import length_scale
from rasm.datablocks.rna.writes import write
from rasm.image_data.pixels import read_pixels
from rasm.materials.baking.cycles import field_tree, inlet, outlet, prepare_cycles
from rasm.materials.baking.positions import evaluate_as_rendered, SurfaceDomain
from rasm.materials.surfaces.closures import closure_lanes, closure_openpbr, closures
from rasm.materials.surfaces.inputs import product
from rasm.materials.surfaces.normals import geometry_normal
from rasm.nodes.expressions.values import combine_xyz, Expr, Input, vector_math
from rasm.nodes.geometry.attributes import named_attribute
from rasm.nodes.geometry.evaluation import attach_modifier
from rasm.nodes.groups.definitions import group_input
from rasm.nodes.groups.functions import node_group
from rasm.nodes.interfaces.socket_types import base_socket
from rasm.nodes.interfaces.sockets import Socket
from rasm.nodes.trees.editing import emptied, new_group_node, new_node, remove_item, tree_of
from rasm.nodes.trees.links import interface_of, links_of, new_link
from rasm.rasters.frames import slope
from rasm.records.faults import accumulated, combined, completed, Fault, Outcome, Reason, typed
from rasm.records.transactions import unwrap
from rasm.textures.errors import TextureReason
from rasm.textures.materials.listing import Channel, Listing, packaged_listing, Plane
from rasm.textures.materials.maps import beside, COVERAGE, MaterialMaps, Window
from rasm.textures.materials.mixtures import Part, TEXELS
from rasm.textures.materials.programs import Raster

# --- [VALUES] ---------------------------------------------------------------------------

_WINDOW: Final = "bake_window"
_FAINT: Final = 1e-5
_CHUNK: Final = 2**17
_TRACING: Final = (bpy.types.ShaderNodeAmbientOcclusion, bpy.types.ShaderNodeRaycast, bpy.types.ShaderNodeScript)

# --- [TYPES] ----------------------------------------------------------------------------


class _Sample(msgspec.Struct, frozen=True):
    """A number that differs between texels, by its place among the lanes a material gives off."""

    index: int


type _Lanes = tuple[float | _Sample, ...]


class _Worn(msgspec.Struct, frozen=True, eq=False):
    """A private copy of a material that gives off its numbers in place of shading, three lanes a pass.

    - `flat`: Its nodes, where one emission of the color `light` stands for every closure and shows one of `passes` at a time
    - `lanes`: Count of its numbers
    - `closures`: Every closure by the share of the surface it covers, with what it states
    - `raised`: Height the material displaces the mesh by, in scene units along the normal
    - `traces`: Whether it sends rays, which find the rest of the scene
    """

    material: bpy.types.Material
    target: bpy.types.ShaderNodeTexImage
    flat: bpy.types.ShaderNodeTree
    light: bpy.types.NodeSocket
    passes: tuple[bpy.types.NodeSocket, ...]
    lanes: int
    closures: tuple[Part[_Lanes], ...]
    raised: _Lanes
    traces: bool

    def show(self, index: int, image: bpy.types.Image, /) -> Outcome[object]:
        """Wires what one pass samples, without a target once the material has no lanes left."""
        self.target.image = image if index < len(self.passes) else None
        cleared = completed(remove_item(self.flat, link) for link in links_of(self.light))
        return cleared.bind(lambda _: completed(new_link(self.flat, source, self.light) for source in self.passes[index : index + 1]))


class _Bake(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """The slots of one tile and what each wears while Cycles samples it. Slots left out wear `blank`, so nothing bakes into an image of theirs."""

    context: bpy.types.Context
    domain: SurfaceDomain
    worn: Mapping[int, _Worn]
    blank: bpy.types.Material
    white_luminance: float
    listing: Listing

    def read(self, properties: Mapping[str, Channel], window: Window, reduction: int, /) -> Generator[float, None, Outcome[Mapping[str, Plane]]]:
        """Bakes a window with one texel more on each side, as the slopes at its edge read the heights there."""
        rows, columns = self.domain.shape
        rooms = (window.left, window.top, columns - window.left - window.width, rows - window.top - window.height)
        left, top, right, below = (reduction * (room >= reduction) for room in rooms)
        grown = Window(window.left - left, window.top - top, left + window.width + right, top + window.height + below)
        middles = tuple(slice(start + reduction // 2, start + extent, reduction) for start, extent in ((grown.top, grown.height), (grown.left, grown.width)))
        slots = numpy.where(self.domain.positions[middles][..., 3] > 0.0, self.domain.slots[middles], 0)
        masks = {worn: numpy.isin(slots, [slot + 1 for slot, held in self.worn.items() if held is worn]) for worn in dict.fromkeys(self.worn.values())}
        texels = {worn: numpy.nonzero(mask) for worn, mask in masks.items() if mask.any()}
        samples = {worn: numpy.empty((len(across), worn.lanes), numpy.float32) for worn, (_, across) in texels.items()}
        covered = numpy.logical_or.reduce(tuple(masks.values()))
        passes = max((len(worn.passes) for worn in texels), default=0)
        with ExitStack() as scope:
            image = _private(scope, bpy_call(self.domain.receiver, bpy.data.images.new, _WINDOW, slots.shape[1], slots.shape[0], float_buffer=True, is_data=True))
            for index in range(passes):
                match image.bind(partial(self._sampled, index, grown, reduction)):
                    case Error(faults):
                        return Error(faults)
                    case Ok(pixels):
                        for worn, at in texels.items():
                            lanes, found = samples[worn][:, 3 * index : 3 * index + 3], pixels[at]
                            lanes[:] = found[:, : lanes.shape[1]]
                            covered[at] &= (found[:, 3] > 0.0) | (lanes.shape[1] == 0)
                yield (index + 1) / (passes + 1)
        pitch = self.domain.pitch * reduction
        inner = numpy.s_[top // reduction : (top + window.height) // reduction, left // reduction : (left + window.width) // reduction]
        planes = ((name, plane[inner]) for name, plane in self._joined(texels, samples, covered, pitch).items())
        maps = MaterialMaps.of(self.listing, planes, pitch=pitch, uv_map=self.domain.uv_map)
        yield 1.0
        return Ok({name: maps[name] for name in properties})

    # --- [CYCLES]

    def _sampled(self, index: int, window: Window, reduction: int, image: bpy.types.Image, /) -> Outcome[Plane]:
        """Runs one pass and leaves the object, its slots and the scene as they were."""
        wired = completed(worn.show(index, image) for worn in dict.fromkeys(self.worn.values()))
        return wired.bind(lambda _: bpy_call(self.domain.receiver, self._rendered, window, reduction)).bind(identity).bind(lambda _: read_pixels(image))

    def _shown(self, slot: int, /) -> bpy.types.Material:
        return self.worn[slot].material if slot in self.worn else self.blank

    def _rendered(self, window: Window, reduction: int, /) -> Outcome[object]:
        context, own, (rows, columns), (across, up) = self.context, len(self.domain.receiver.material_slots), self.domain.shape, self.domain.corner
        if (scene := context.scene) is None or context.view_layer is None or self.domain.receiver.mode != "OBJECT":
            return Error(Fault.of(Reason.UNMET, self.domain.receiver, member="Object Mode in a scene view layer"))
        with ExitStack() as state:
            receiver = _mesh_object(state, context, scene, self.domain.receiver)
            mesh = unwrap(_private(state, typed(bpy.types.Mesh, receiver, receiver.data).bind(copy_id)))
            if mesh.uv_layers.new(name=_WINDOW, do_init=False) is None:
                return Error(Fault.of(Reason.OUTSIDE, receiver, len(mesh.uv_layers), member="at most 7 UV maps, as the bake adds one of its own"))
            unwrap(write(receiver, {"data": mesh, "hide_render": False}, scope=state))
            for index, slot in enumerate(receiver.material_slots):
                unwrap(write(slot, {"link": "OBJECT", "material": self._shown(index)}, scope=state))
            for index, material in enumerate(self.domain.materials[own:], own):
                if material is not None:
                    unwrap(attach_modifier(_dressed.group, receiver, _WINDOW, {"old": material, "new": self._shown(index)}, scope=state))
            scale = (columns / window.width, rows / window.height, 0.0)
            offset = (-(across + window.left / columns) * scale[0], -(up + 1.0 - (window.top + window.height) / rows) * scale[1], 0.0)
            unwrap(attach_modifier(_windowed.group, receiver, _WINDOW, {"uv_map": self.domain.uv_map, "scale": scale, "offset": offset}, scope=state))
            layer = context.view_layer if any(worn.traces for worn in self.worn.values()) else _layer_of(state, scene, receiver)
            prepare_cycles(state, context, scene, layer, receiver, samples=min(reduction**2, 16))
            settings = {"type": "EMIT", "target": "IMAGE_TEXTURES", "save_mode": "INTERNAL", "margin": 0, "use_clear": True, "use_selected_to_active": False, "uv_layer": _WINDOW}
            return call_operator(bpy.ops.object.bake, settings, accept=frozenset({"FINISHED"}))

    # --- [TEXELS]

    def _joined(self, texels: Mapping[_Worn, tuple[NDArray[numpy.intp], ...]], samples: Mapping[_Worn, Plane], covered: NDArray[numpy.bool_], pitch: float, /) -> Mapping[str, Plane]:
        """Joins the closures of every texel into listed properties, and leaves out those of an untouched surface."""
        unit = 1.0 if self.context.scene is None else length_scale(self.context.scene.unit_settings)
        planes = {COVERAGE: covered[..., None].astype(numpy.float32)}
        for worn, (down, across) in texels.items():
            for part in (slice(start, start + _CHUNK) for start in range(0, len(across), _CHUNK)):
                for name, lanes in _properties(worn, samples[worn][part], self.listing, unit, self.white_luminance).items():
                    usual = numpy.array(self.listing.channels[name].unformed, numpy.float32)
                    if name not in planes and (lanes != usual).any():
                        planes[name] = numpy.full((*covered.shape, len(usual)), usual)
                    if name in planes:
                        planes[name][down[part], across[part]] = lanes
        if "height" not in planes:
            return planes
        rise = slope(planes["height"][..., 0], (pitch, pitch), covered=covered) if pitch > 0.0 else numpy.zeros((1, 1, 2), numpy.float32)
        return planes | {name: planes[name] + rise if name in planes else rise for name in ("slope", "coat_slope")} | {"coat_height": planes["height"]}


# --- [OPERATIONS] -----------------------------------------------------------------------


def node_surface(
    scope: ExitStack, context: bpy.types.Context, domain: SurfaceDomain, materials: Mapping[int, bpy.types.Material], /, *, white_luminance: float = 203.0, listing: Listing | None = None
) -> Outcome[Raster]:
    """Reads the materials of some slots, as they stand in the shader editor, as one surface over the texels of a tile.

    Cycles bakes the closures apart, and their areas and numbers are joined at every texel. Relief is what
    displaces the mesh, and slopes add what bump and normal maps tilt beyond it. A window costs one bake
    for every three lanes of the material that varies most. The materials are copied now, so an edit made
    while the surface is read shows in the next bake. Between two steps the scene is as it was.

    Args:
        scope: Holds the copies for as long as the surface is read.
        context: Scene and view layer the object is in.
        domain: Texels of the object.
        materials: Material to bake for each slot.
        white_luminance: Luminance in cd/m² that Blender renders as 1.
        listing: Properties to state, those of this package where unstated.

    Returns:
        The surface, uncovered on every other slot, or the fault of a material without an output.
    """

    def laid(held: Listing, copies: tuple[_Worn, ...], blank: bpy.types.Material, /) -> Raster:
        worn = dict(zip(dict.fromkeys(materials.values()), copies, strict=True))
        bake = _Bake(context=context, domain=domain, worn={slot: worn[material] for slot, material in materials.items()}, blank=blank, white_luminance=white_luminance, listing=held)
        return Raster(listing=held, shape=domain.shape, texel=domain.pitch, uv_map=domain.uv_map, read=bake.read)

    copied = accumulated(_flat(scope, material).bind(partial(_lit, scope, domain.uv_map)) for material in dict.fromkeys(materials.values()))
    return combined(packaged_listing() if listing is None else Ok(listing), copied, _emptied(scope, _WINDOW)).map(laid)


def node_losses(materials: Iterable[bpy.types.Material], /) -> tuple[Fault, ...]:
    """Names the closures of some materials that no listed property describes, with what a bake puts in their place."""

    def causes(material: bpy.types.Material, /) -> tuple[str, ...]:
        with ExitStack() as scope:
            shader = _flat(scope, material).bind(_read).map(lambda read: read[0]).default_value(None)
            return tuple(cause for closure in closures(shader) for cause in closure_openpbr(closure.kind, {str(name): term for name, term in closure.inputs}, members=closure.members)[1])

    return tuple(fault for material in dict.fromkeys(materials) for cause in dict.fromkeys(causes(material)) for fault in Fault.of(TextureReason.APPROXIMATED, material, cause, member="its shading"))


# --- [MATERIALS]


def _private[B: bpy.types.ID](scope: ExitStack, made: Outcome[B], /) -> Outcome[B]:
    """Keeps a new data-block until the scope closes and out of any file saved meanwhile."""
    return build_id(made, lambda block: write(block, {"is_runtime_data": True}).map(lambda _: block), scope)


def _emptied(scope: ExitStack, name: str, /) -> Outcome[bpy.types.Material]:
    return _private(scope, bpy_call(name, bpy.data.materials.new, name)).bind(emptied)


def _flat(scope: ExitStack, material: bpy.types.Material, /) -> Outcome[bpy.types.ShaderNodeTree]:
    """Copies what Cycles renders of a material into a group of its own with one output, and groups, zones and menus opened as Cycles opens them."""

    def opened(copied: bpy.types.Material, /) -> Outcome[bpy.types.ShaderNodeTree]:
        tree = unwrap(tree_of(copied))
        output = tree.get_output_node("CYCLES")
        if not isinstance(output, bpy.types.ShaderNodeOutputMaterial) or output.id_data != tree:
            return Error(Fault.of(Reason.ABSENT, material, member="Material Output"))
        for node in tuple(tree.nodes):
            if isinstance(node, bpy.types.ShaderNodeOutputMaterial | bpy.types.ShaderNodeOutputAOV) and node != output:
                tree.nodes.remove(node)
        output.target = "ALL"
        inlined = copied.inline_shader_nodes()
        return _private(scope, typed(bpy.types.ShaderNodeTree, material, inlined.node_tree).bind(copy_id))

    with ExitStack() as working:
        return bpy_call(material, lambda: build_id(copy_id(material), opened, working)).bind(identity)


def _read(flat: bpy.types.ShaderNodeTree, /) -> Outcome[tuple[Input, Input, Mapping[str, tuple[Socket, bpy.types.NodeSocket]]]]:
    """Reads the surface and the displacement of a flat tree as expressions over the sockets of a group. A color wired in place of a shader is the light it gives off.

    Returns:
        Both, `None` for one nothing states, and each socket by name with the source it stands for.
    """
    wires = dict[tuple[bpy.types.NodeSocket, type[bpy.types.NodeSocket]], tuple[Socket, Expr]]()

    def source(target: bpy.types.NodeSocket, /) -> bpy.types.NodeSocket | None:
        return next((link.from_socket for link in links_of(target) if link.is_valid and not link.is_muted), None)

    def wired(wire: bpy.types.NodeSocket, kind: type[bpy.types.NodeSocket], /) -> Expr:
        name = f"wire_{len(wires)}"
        socket = Socket(key=name, name=name, kind=kind)
        return wires.setdefault((wire, kind), (socket, group_input(socket)))[1]

    def term(target: bpy.types.NodeSocket, /) -> Input:
        """Reads what an input is wired to or its own number, `None` for a direction nothing states."""
        wire, value = source(target), getattr(target, "default_value", None)
        match value:
            case _ if wire is not None:
                return shader(wire) if isinstance(target, bpy.types.NodeSocketShader) else wired(wire, base_socket(type(target)))
            case None | bool() | int() | float():
                return value
            case _:
                lanes = tuple(numpy.asarray(value, numpy.float64).tolist())
                return lanes if any(lanes) or isinstance(target, bpy.types.NodeSocketColor) else None

    @cache
    def shader(wire: bpy.types.NodeSocket, /) -> Expr:
        node, shape = wire.node, bpy.types.NodeSocketShader
        if node is None or not isinstance(wire, shape):
            return Expr(kind=bpy.types.ShaderNodeEmission, inputs=(("Color", wired(wire, base_socket(type(wire)))), ("Strength", 1.0)), socket_type=shape)
        mixing = isinstance(node, bpy.types.ShaderNodeMixShader | bpy.types.ShaderNodeAddShader)
        held = tuple(target for target in node.inputs if target.enabled and not target.is_unavailable)
        members = {name: getattr(node, name) for name in ("distribution", "fresnel_type", "subsurface_method") if hasattr(node, name)}
        return Expr(kind=type(node), inputs=tuple((index if mixing else target.name, term(target)) for index, target in enumerate(held)), members=members, socket_type=shape)

    def read(output: bpy.types.Node, /) -> tuple[Input, Input, Mapping[str, tuple[Socket, bpy.types.NodeSocket]]]:
        surface, offset = (source(inlet(output, name)) for name in ("Surface", "Displacement"))
        ends = None if surface is None else shader(surface), None if offset is None else wired(offset, bpy.types.NodeSocketVector)
        return *ends, {socket.key: (socket, wire) for (wire, _), (socket, _) in wires.items()}

    outputs = (node for node in flat.nodes if isinstance(node, bpy.types.ShaderNodeOutputMaterial))
    return bpy_call(flat, lambda: read(next(outputs)))


def _lit(scope: ExitStack, uv_map: str, flat: bpy.types.ShaderNodeTree, /) -> Outcome[_Worn]:
    """Has a flat tree give off what its closures state in place of shading, through a material of its own. Every lane is weighed by the area of its closure, as light is, so a texel holds the mean of what shows there."""

    def placed(surface: Input, offset: Input, wires: Mapping[str, tuple[Socket, bpy.types.NodeSocket]], /) -> Outcome[_Worn]:
        drawn = dict[tuple[Expr, Input[float]], _Sample]()

        def sampled(lanes: tuple[Input[float], ...], area: Input[float] = 1.0, /) -> _Lanes:
            return tuple(drawn.setdefault((lane, area), _Sample(len(drawn))) if isinstance(lane, Expr) else float(lane) for lane in lanes)

        parts = tuple(Part(sampled((area,)), {name: sampled(lanes, area) for name, lanes in closure_lanes(closure, uv_map).items()}) for closure, area in closures(surface).items())
        raised = sampled((0.0 if offset is None else vector_math("DOT_PRODUCT", offset, geometry_normal()),))
        shown = {f"pass_{order}": combine_xyz(*pack) for order, pack in enumerate(batched(starmap(product, drawn), 3))}

        for node in tuple(flat.nodes):
            if isinstance(node, bpy.types.ShaderNodeOutputMaterial):
                flat.nodes.remove(node)
        light, leaving = unwrap(new_node(flat, bpy.types.ShaderNodeEmission)), unwrap(new_node(flat, bpy.types.NodeGroupOutput))
        unwrap(write(interface_of(flat).new_socket("Surface", in_out="OUTPUT"), {"socket_type": bpy.types.NodeSocketShader.__name__}))
        color = inlet(light, "Color")
        unwrap(write(color, {"default_value": (0.0, 0.0, 0.0, 1.0)}))
        unwrap(new_link(flat, outlet(light), inlet(leaving, 0)))

        def fed() -> tuple[bpy.types.NodeSocket, ...]:
            fields = unwrap(field_tree(scope, shown, tuple(socket for socket, _ in wires.values())).bind(partial(new_group_node, flat)))
            for name, (_, wire) in wires.items():
                unwrap(new_link(flat, wire, inlet(fields, name)))
            return tuple(outlet(fields, index) for index in range(len(shown)))

        passes = fed() if shown else ()

        def worn(material: bpy.types.Material, /) -> Outcome[_Worn]:
            tree = unwrap(tree_of(material))
            ending, target, group = unwrap(new_node(tree, bpy.types.ShaderNodeOutputMaterial)), unwrap(new_node(tree, bpy.types.ShaderNodeTexImage)), unwrap(new_group_node(tree, flat))
            target.select, tree.nodes.active = True, target
            traces = any(isinstance(node, _TRACING) for node in flat.nodes)
            held = _Worn(material=material, target=target, flat=flat, light=color, passes=passes, lanes=len(drawn), closures=parts, raised=raised, traces=traces)
            return new_link(tree, outlet(group), inlet(ending, "Surface")).map(lambda _: held)

        return _emptied(scope, flat.name).bind(worn)

    return _read(flat).bind(lambda read: bpy_call(flat, placed, *read)).bind(identity)


# --- [TEXELS]


def _properties(worn: _Worn, lanes: Plane, listing: Listing, unit: float, white_luminance: float, /) -> Mapping[str, Plane]:
    """States some texels of one material as listed properties, lengths in meters and colors in linear Rec.709."""
    one = numpy.ones((1, 1, 1))

    def drawn(values: _Lanes, area: NDArray[numpy.float64] = one, /) -> NDArray[numpy.float64]:
        """Reads lanes, those that were sampled freed of the area they were weighed by."""

        def lane(value: float | _Sample, /) -> NDArray[numpy.float64]:
            if not isinstance(value, _Sample):
                return one * value
            held = lanes[:, value.index, None, None].astype(numpy.float64)
            return numpy.where(area > _FAINT, held / numpy.maximum(area, _FAINT), held.mean() / max(float(area.mean()), _FAINT))

        return numpy.concatenate(numpy.broadcast_arrays(*map(lane, values)), axis=-1)

    def part(closure: Part[_Lanes], /) -> Part[NDArray[numpy.float64]]:
        area = numpy.maximum(drawn(closure.area), 0.0)
        return Part(area, {name: drawn(values, area) for name, values in closure.terms.items()})

    stated = TEXELS.joined(tuple(map(part, worn.closures)))
    optical = -numpy.log(numpy.clip(stated["transmission_color"], numpy.finfo(numpy.float32).tiny, 1.0))
    down, facings = numpy.array((1.0, -1.0)), {"slope": stated["geometry_normal"], "coat_slope": stated["geometry_coat_normal"]}
    terms = {
        **stated,
        **{name: stated[name] * down for name in ("anisotropy", "coat_anisotropy", "haze_anisotropy")},
        **{name: facing[..., :2] * -down / numpy.maximum(facing[..., 2:], 0.05) for name, facing in facings.items()},
        "height": drawn(worn.raised) * unit,
        "transmission_depth": stated["transmission_depth"] * unit,
        "subsurface_radius_scale": stated["subsurface_reach"] * unit,
        "scattering": numpy.clip(stated["transmission_scatter"] / numpy.maximum(optical, _FAINT), 0.0, 1.0),
        "emission_luminance": stated["emission_luminance"] * white_luminance,
    }
    packed = {"conductor": ("conductor_color", "base_metalness"), "haze": ("haze", "haze_share")}
    sources = {name: packed.get(name, channel.inputs or (name,)) for name, channel in listing.stored.items()}
    linear = numpy.array([Color(axis).from_scene_linear_to_rec709_linear()[:] for axis in numpy.eye(3).tolist()], numpy.float32)

    def plane(name: str, /) -> Plane:
        held = beside(*(terms[term].astype(numpy.float32) for term in sources[name]))
        return (beside(held[..., :3] @ linear, held[..., 3:]) if listing.channels[name].color else held)[:, 0]

    return {name: plane(name) for name, held in sources.items() if terms.keys() >= set(held)}


# --- [SCENE]


@node_group(bpy.types.GeometryNodeTree, members={"is_modifier": True})
def _windowed(
    geometry: Annotated[Expr, bpy.types.NodeSocketGeometry],
    uv_map: Annotated[Expr, bpy.types.NodeSocketString],
    scale: Annotated[Expr, bpy.types.NodeSocketVector],
    offset: Annotated[Expr, bpy.types.NodeSocketVector],
) -> Annotated[Expr, bpy.types.NodeSocketGeometry]:
    """Lays a window of a UV map over the unit square of the layer a bake follows, after every other modifier."""
    chart = vector_math("MULTIPLY_ADD", named_attribute(uv_map, bpy.types.NodeSocketVector), scale, offset)
    inputs = (("Geometry", geometry), ("Name", _WINDOW), ("Value", chart))
    return Expr(kind=bpy.types.GeometryNodeStoreNamedAttribute, inputs=inputs, members={"data_type": "FLOAT2", "domain": "CORNER"}, socket="Geometry", socket_type=bpy.types.NodeSocketGeometry)


@node_group(bpy.types.GeometryNodeTree, members={"is_modifier": True})
def _dressed(
    geometry: Annotated[Expr, bpy.types.NodeSocketGeometry], old: Annotated[Expr, bpy.types.NodeSocketMaterial], new: Annotated[Expr, bpy.types.NodeSocketMaterial]
) -> Annotated[Expr, bpy.types.NodeSocketGeometry]:
    """Gives faces another material than a modifier gave them."""
    return Expr.of(bpy.types.GeometryNodeReplaceMaterial, geometry, old, new, socket_type=bpy.types.NodeSocketGeometry)


def _mesh_object(state: ExitStack, context: bpy.types.Context, scene: bpy.types.Scene, receiver: bpy.types.Object, /) -> bpy.types.Object:
    """Returns the object, or for a curve, a text or a metaball its mesh standing in its place until the scope closes."""
    if isinstance(receiver.data, bpy.types.Mesh):
        return receiver
    with ExitStack() as rendered:
        evaluate_as_rendered(rendered, scene, receiver)
        graph = context.evaluated_depsgraph_get()
        mesh = unwrap(_private(state, Ok(bpy.data.meshes.new_from_object(receiver.evaluated_get(graph), preserve_all_data_layers=True, depsgraph=graph))))
    copied = unwrap(_private(state, Ok(bpy.data.objects.new(receiver.name, mesh))))
    copied.matrix_world = receiver.matrix_world
    scene.collection.objects.link(copied)
    unwrap(write(receiver, {"hide_render": True}, scope=state))
    return copied


def _layer_of(state: ExitStack, scene: bpy.types.Scene, receiver: bpy.types.Object, /) -> bpy.types.ViewLayer:
    """Makes a view layer that leaves out the other collections of the scene, whose meshes every pass would load again."""
    held = unwrap(_private(state, Ok(bpy.data.collections.new(_WINDOW))))
    held.objects.link(receiver)
    scene.collection.children.link(held)
    layer = scene.view_layers.new(_WINDOW)
    state.callback(scene.view_layers.remove, layer)
    for child in layer.layer_collection.children:
        child.exclude = child.collection != held
    return layer


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
