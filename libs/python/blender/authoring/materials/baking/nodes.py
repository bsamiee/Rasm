"""What live shader nodes state over the texels of an object, baked by Cycles window by window on any machine."""

from collections.abc import Generator, Iterable, Iterator, Mapping
from contextlib import ExitStack
from functools import cache, partial
from itertools import batched, chain, starmap
from math import tau
from typing import Annotated, Final, TypeIs

import bpy
from expression import Error, identity, Ok
from mathutils import Color
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.blocks import build_id, copy_id
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.structs import struct_at
from rasm.datablocks.rna.values import length_scale
from rasm.datablocks.rna.writes import write
from rasm.image_data.pixels import read_pixels
from rasm.materials.baking.cycles import field_tree
from rasm.materials.baking.positions import evaluate_as_rendered, SurfaceDomain
from rasm.materials.surfaces.closures import closure_openpbr
from rasm.materials.surfaces.inputs import arithmetic, product
from rasm.materials.surfaces.normals import geometry_normal, tangent_normal
from rasm.nodes.expressions.values import combine_xyz, Expr, Input, vector_math, vector_rotate
from rasm.nodes.geometry.attributes import named_attribute
from rasm.nodes.geometry.evaluation import attach_modifier
from rasm.nodes.groups.definitions import group_input
from rasm.nodes.groups.functions import node_group
from rasm.nodes.interfaces.socket_types import base_socket
from rasm.nodes.interfaces.sockets import Socket
from rasm.nodes.trees.editing import new_group_node, new_node, tree_of
from rasm.nodes.trees.links import links_of, new_link
from rasm.rasters.analysis.texture import height_slope
from rasm.records.faults import accumulated, combined, completed, Fault, Outcome, Reason
from rasm.records.transactions import unwrap
from rasm.textures.errors import TextureReason
from rasm.textures.materials.listing import Channel, Listing, packaged_listing, Plane
from rasm.textures.materials.maps import COVERAGE, MaterialMaps, Window
from rasm.textures.materials.mixtures import joined, LIGHT, Part, TERMS
from rasm.textures.materials.programs import Raster

# --- [VALUES] ---------------------------------------------------------------------------

_WINDOW: Final = "bake_window"
_RAISED: Final = "raised"
_FAINT: Final = 1e-5
_CHUNK: Final = 2**18
_COLORS: Final = ("base_color", "conductor", "edge_tint", "specular_color", "transmission_color", "subsurface_color", "coat_color", "fuzz_color", "emission_color")
_TRACING: Final = (bpy.types.ShaderNodeAmbientOcclusion, bpy.types.ShaderNodeRaycast, bpy.types.ShaderNodeScript)

# --- [TYPES] ----------------------------------------------------------------------------

type _Lit = tuple[bpy.types.ShaderNodeEmission, Mapping[int, bpy.types.NodeSocket]]


class _Sample(msgspec.Struct, frozen=True):
    """A number that differs between texels, by its place among the lanes a material gives off."""

    index: int


class _Closure(msgspec.Struct, frozen=True, eq=False):
    """A closure by the share of the surface it covers and what it states, lane by lane."""

    area: float | _Sample
    terms: Mapping[str, tuple[float | _Sample, ...]]


class _Worn(msgspec.Struct, frozen=True, eq=False):
    """A private copy of a material that gives off its numbers in place of shading, three lanes a pass.

    - `lit`: Emission standing for each closure, with the output it shows in each pass
    - `raised`: Height the material displaces the mesh by, in scene units along the normal
    - `traces`: Whether it sends rays, which find the rest of the scene
    """

    material: bpy.types.Material
    target: bpy.types.ShaderNodeTexImage
    lit: tuple[_Lit, ...]
    lanes: int
    closures: tuple[_Closure, ...]
    raised: float | _Sample
    traces: bool

    def show(self, index: int, image: bpy.types.Image, /) -> Outcome[None]:
        """Wires what one pass samples, without a target once the material has no lanes left."""
        self.target.image = image if 3 * index < self.lanes else None

        def wired(light: bpy.types.ShaderNodeEmission, outputs: Mapping[int, bpy.types.NodeSocket], /) -> Outcome[object]:
            tree, inlet = light.id_data, light.inputs["Color"]
            for link in links_of(inlet):
                tree.links.remove(link)
            return new_link(tree, outputs[index], inlet) if index in outputs else Ok(None)

        return completed(starmap(wired, self.lit)).map(lambda _: None)


class _Bake(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """The slots of one tile and what each wears while Cycles samples it.

    - `blank`: What slots left out wear, so nothing bakes into an image of theirs
    - `added`: Material of each slot that a modifier adds to those of the object
    """

    context: bpy.types.Context
    domain: SurfaceDomain
    worn: Mapping[int, _Worn]
    blank: bpy.types.Material
    added: Mapping[int, bpy.types.Material]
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
        passes = max((-(-worn.lanes // 3) for worn in texels), default=0)
        with ExitStack() as scope:
            image = _private(scope, bpy_call(self.domain.receiver, bpy.data.images.new, _WINDOW, slots.shape[1], slots.shape[0], float_buffer=True, is_data=True)) if passes else None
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
        context, (rows, columns), (across, up) = self.context, self.domain.shape, self.domain.corner
        if (scene := context.scene) is None or context.view_layer is None or self.domain.receiver.mode != "OBJECT":
            return Error(Fault.of(Reason.UNMET, self.domain.receiver, member="Object Mode in a scene view layer"))
        with ExitStack() as state:
            receiver = _mesh_object(state, context, scene, self.domain.receiver)
            mesh = unwrap(_private(state, copy_id(receiver.data)))
            if mesh.uv_layers.new(name=_WINDOW, do_init=False) is None:
                return Error(Fault.of(Reason.OUTSIDE, receiver, len(mesh.uv_layers), member="at most 7 UV maps, as the bake adds one of its own"))
            unwrap(write(receiver, {"data": mesh, "hide_render": False}, scope=state))
            for index, slot in enumerate(receiver.material_slots):
                unwrap(write(slot, {"link": "OBJECT", "material": self._shown(index)}, scope=state))
            for index, material in self.added.items():
                unwrap(attach_modifier(_dressed.group, receiver, _WINDOW, {"old": material, "new": self._shown(index)}, scope=state))
            scale = (columns / window.width, rows / window.height, 0.0)
            offset = (-(across + window.left / columns) * scale[0], -(up + 1.0 - (window.top + window.height) / rows) * scale[1], 0.0)
            unwrap(attach_modifier(_windowed.group, receiver, _WINDOW, {"uv_map": self.domain.uv_map, "scale": scale, "offset": offset}, scope=state))
            unwrap(write(scene.render, {"engine": "CYCLES"}, scope=state))
            for cycles in struct_at(scene, "cycles", bpy.types.PropertyGroup).to_list():
                sampling = {"samples": min(reduction**2, 16), "use_adaptive_sampling": False, "film_exposure": 1.0, "sample_clamp_direct": 0.0, "sample_clamp_indirect": 0.0}
                unwrap(write(cycles, sampling, scope=state))
            layer = context.view_layer if any(worn.traces for worn in self.worn.values()) else _layer_of(state, scene, receiver)
            unwrap(write(layer, {"material_override": None}, scope=state))
            state.enter_context(context.temp_override(screen=None, view_layer=layer, active_object=receiver, object=receiver, selected_objects=[receiver]))
            settings = {"type": "EMIT", "target": "IMAGE_TEXTURES", "save_mode": "INTERNAL", "margin": 0, "use_clear": True, "use_selected_to_active": False, "uv_layer": _WINDOW}
            return call_operator(bpy.ops.object.bake, settings, accept=frozenset({"FINISHED"}))

    # --- [TEXELS]

    def _joined(self, texels: Mapping[_Worn, tuple[NDArray[numpy.intp], ...]], samples: Mapping[_Worn, Plane], covered: NDArray[numpy.bool_], pitch: float, /) -> dict[str, Plane]:
        """Joins the closures of every texel into listed properties, and leaves out those of an untouched surface."""
        channels, unit = self.listing.channels, 1.0 if self.context.scene is None else length_scale(self.context.scene.unit_settings)
        planes = {COVERAGE: covered[..., None].astype(numpy.float32)}
        for worn, (down, across) in texels.items():
            for part in (slice(start, start + _CHUNK) for start in range(0, len(across), _CHUNK)):
                for name, lanes in _properties(worn, samples[worn][part], unit, self.white_luminance).items():
                    if name not in planes:
                        usual = numpy.array(channels[name].unformed, numpy.float32) if name in channels else None
                        if usual is None or (lanes == usual).all():
                            continue
                        planes[name] = numpy.full((*covered.shape, len(usual)), usual)
                    planes[name][down[part], across[part]] = lanes
        rise = height_slope(planes["height"][..., 0], covered, pitch) if "height" in planes and pitch > 0.0 else 0.0
        relief = {name: planes.get(name, 0.0) + rise for name in ("slope", "coat_slope") if name in planes or "height" in planes}
        return planes | relief | ({"coat_height": planes["height"]} if "height" in planes else {})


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

    def laid(held: Listing, copies: tuple[tuple[bpy.types.Material, _Worn], ...], blank: bpy.types.Material, evaluated: bpy.types.Object, /) -> Raster:
        worn, own = dict(copies), len(domain.receiver.material_slots)
        shown = evaluated.data.materials if isinstance(evaluated.data, bpy.types.Mesh) else ()
        bake = _Bake(
            context=context,
            domain=domain,
            worn={slot: worn[material] for slot, material in materials.items()},
            blank=blank,
            added={slot: material.original for slot, material in enumerate(shown) if slot >= own and material is not None},
            white_luminance=white_luminance,
            listing=held,
        )
        return Raster(listing=held, shape=domain.shape, texel=domain.pitch, uv_map=domain.uv_map, read=bake.read)

    copies = accumulated(_flat(scope, material).bind(partial(_lit, scope, domain.uv_map)).map(lambda worn, material=material: (material, worn)) for material in dict.fromkeys(materials.values()))
    evaluated = bpy_call(domain.receiver, lambda: domain.receiver.evaluated_get(context.evaluated_depsgraph_get()))
    return combined(packaged_listing() if listing is None else Ok(listing), copies, _emptied(scope, _WINDOW), evaluated).map(laid)


def node_losses(materials: Iterable[bpy.types.Material], /) -> tuple[Fault, ...]:
    """Names the closures of some materials that no listed property describes, with what a bake puts in their place."""

    def causes(material: bpy.types.Material, /) -> tuple[str, ...]:
        with ExitStack() as scope:
            found = _flat(scope, material).map(
                lambda flat: tuple(cause for output in _outputs(flat) for outlet, _, area in _covering(output.inputs["Surface"], 1.0) if area != 0.0 for cause in closure_terms(outlet)[1])
            )
            return found.default_value(())

    return tuple(fault for material in dict.fromkeys(materials) for cause in dict.fromkeys(causes(material)) for fault in Fault.of(TextureReason.APPROXIMATED, material, cause, member="its shading"))


# --- [MATERIALS]


def _private[B: bpy.types.ID](scope: ExitStack, made: Outcome[B], /) -> Outcome[B]:
    """Keeps a new data-block until the scope closes and out of any file saved meanwhile."""
    return build_id(made, lambda block: write(block, {"is_runtime_data": True}).map(lambda _: block), scope)


def _emptied(scope: ExitStack, name: str, /) -> Outcome[bpy.types.Material]:
    made = _private(scope, bpy_call(name, bpy.data.materials.new, name))
    return made.bind(lambda material: tree_of(material).map(lambda tree: tree.nodes.clear()).map(lambda _: material))


def _outputs(tree: bpy.types.NodeTree, /) -> tuple[bpy.types.ShaderNodeOutputMaterial, ...]:
    return tuple(node for node in tree.nodes if isinstance(node, bpy.types.ShaderNodeOutputMaterial))


def _flat(scope: ExitStack, material: bpy.types.Material, /) -> Outcome[bpy.types.ShaderNodeTree]:
    """Copies what Cycles renders of a material into a group of its own, with groups, zones and menus opened as Cycles opens them."""

    def opened(copied: bpy.types.Material, /) -> Outcome[bpy.types.ShaderNodeTree]:
        tree = unwrap(tree_of(copied))
        output = tree.get_output_node("CYCLES")
        if output is None or output.id_data != tree:
            return Error(Fault.of(Reason.ABSENT, material, member="Material Output"))
        for node in tuple(tree.nodes):
            if isinstance(node, bpy.types.ShaderNodeOutputMaterial | bpy.types.ShaderNodeOutputAOV) and node != output:
                tree.nodes.remove(node)
        output.target = "ALL"
        inlined = copied.inline_shader_nodes()
        return _private(scope, copy_id(inlined.node_tree))

    with ExitStack() as working:
        return bpy_call(material, lambda: build_id(copy_id(material), opened, working)).bind(identity)


def _lit(scope: ExitStack, uv_map: str, flat: bpy.types.ShaderNodeTree, /) -> Outcome[_Worn]:
    """Puts an emission where each closure of a flat tree stood, over a group that gives its lanes of each pass, and wears the tree through a material of its own."""

    def placed() -> Outcome[_Worn]:
        (output,) = _outputs(flat)
        flat.interface.new_socket("Surface", in_out="OUTPUT", socket_type="NodeSocketShader")
        whole, leaving = (unwrap(new_node(flat, kind)) for kind in (bpy.types.ShaderNodeAddShader, bpy.types.NodeGroupOutput))
        shading, beside = whole.inputs
        for link in links_of(output.inputs["Surface"]):
            unwrap(new_link(flat, link.from_socket, shading))
        unwrap(new_link(flat, whole.outputs[0], leaving.inputs[0]))

        found = dict[bpy.types.NodeSocket, tuple[float | None, tuple[bpy.types.NodeSocket, ...]]]()
        for outlet, target, area in _covering(shading, 1.0):
            held, targets = found.get(outlet, (0.0, ()))
            found[outlet] = (None if held is None or area is None else held + area, (*targets, target))
        rows = [(area, targets, *_stated(uv_map, outlet)) for outlet, (area, targets) in found.items() if area != 0.0]
        for link in links_of(output.inputs["Displacement"]):
            offset = Socket(key="Offset", kind=bpy.types.NodeSocketVector)
            rows.append((1.0, (beside,), {_RAISED: (vector_math("DOT_PRODUCT", group_input(offset), geometry_normal()),)}, {"Offset": (offset, link.from_socket)}))

        drawn = tuple(
            (index, lane) for index, (area, _, terms, _) in enumerate(rows) for lane in (*((None,) if area is None else ()), *dict.fromkeys(filter(_is_drawn, chain.from_iterable(terms.values()))))
        )
        places = {key: _Sample(place) for place, key in enumerate(drawn)}
        closures = tuple(
            _Closure(places[index, None] if area is None else area, {name: tuple(places[index, lane] if _is_drawn(lane) else lane for lane in lanes) for name, lanes in terms.items()})
            for index, (area, _, terms, _) in enumerate(rows)
        )
        lit = tuple(_light(scope, flat, targets, linked, _shown(drawn, index)) for index, (_, targets, _, linked) in enumerate(rows))
        flat.nodes.remove(output)

        def worn(material: bpy.types.Material, /) -> Outcome[_Worn]:
            tree = unwrap(tree_of(material))
            ending, target = (unwrap(new_node(tree, kind)) for kind in (bpy.types.ShaderNodeOutputMaterial, bpy.types.ShaderNodeTexImage))
            target.select, tree.nodes.active = True, target
            wired = new_group_node(tree, flat).bind(lambda node: new_link(tree, node.outputs[0], ending.inputs["Surface"]))
            return wired.map(
                lambda _: _Worn(
                    material=material,
                    target=target,
                    lit=lit,
                    lanes=len(drawn),
                    closures=tuple(held for held in closures if _RAISED not in held.terms),
                    raised=next((held.terms[_RAISED][0] for held in closures if _RAISED in held.terms), 0.0),
                    traces=any(isinstance(node, _TRACING) for node in flat.nodes),
                )
            )

        return _emptied(scope, flat.name).bind(worn)

    return bpy_call(flat, placed).bind(identity)


def _is_drawn(lane: Input | None, /) -> TypeIs[Expr]:
    return isinstance(lane, Expr)


def _shown(drawn: tuple[tuple[int, Input[float] | None], ...], owner: int, /) -> dict[int, Expr]:
    """Lanes one closure gives off in each pass, 1 where a lane is the area it covers and 0 where it belongs to another."""
    packs = ((order, pack) for order, pack in enumerate(batched(drawn, 3)) if any(index == owner for index, _ in pack))
    return {order: combine_xyz(*((1.0 if lane is None else lane) if index == owner else 0.0 for index, lane in pack)) for order, pack in packs}


def _light(
    scope: ExitStack, flat: bpy.types.ShaderNodeTree, targets: tuple[bpy.types.NodeSocket, ...], linked: Mapping[str, tuple[Socket, bpy.types.NodeSocket]], shown: Mapping[int, Expr], /
) -> _Lit:
    light = unwrap(new_node(flat, bpy.types.ShaderNodeEmission))
    light.inputs["Color"].default_value = (0.0, 0.0, 0.0, 1.0)
    for target in targets:
        unwrap(new_link(flat, light.outputs[0], target))
    if not shown:
        return light, {}
    group = field_tree(scope, {f"pass{order}": lanes for order, lanes in shown.items()}, tuple(socket for socket, _ in linked.values()))
    node = unwrap(group.bind(partial(new_group_node, flat)))
    for name, (_, wire) in linked.items():
        unwrap(new_link(flat, wire, node.inputs[name]))
    return light, dict(zip(shown, node.outputs, strict=False))


# --- [CLOSURES]


def _covering(inlet: bpy.types.NodeSocket, area: float | None, /) -> Iterator[tuple[bpy.types.NodeSocket, bpy.types.NodeSocket, float | None]]:
    """Follows the shaders a socket mixes and adds down to their closures, with the input each one feeds and the share it covers there, `None` where that differs between texels."""
    for link in links_of(inlet):
        match link.from_node:
            case bpy.types.ShaderNodeMixShader() as node:
                factor, *shaders = node.inputs
                share = None if links_of(factor) else min(max(factor.default_value, 0.0), 1.0)
                for held, part in zip(shaders, (None, None) if share is None else (1.0 - share, share), strict=True):
                    yield from _covering(held, None if area is None or part is None else area * part)
            case bpy.types.ShaderNodeAddShader() as node:
                for held in node.inputs:
                    yield from _covering(held, area)
            case _ if link.from_socket is not None:
                yield link.from_socket, inlet, area


def closure_terms(outlet: bpy.types.NodeSocket, /) -> tuple[dict[str, Input], tuple[str, ...], Mapping[str, tuple[Socket, bpy.types.NodeSocket]]]:
    """States a live closure in OpenPBR's terms, and a color wired in its place as the light it gives off.

    Returns:
        Terms over the sockets of a group, what they leave out, and the socket behind each of them with what is wired to it.
    """
    if isinstance(outlet, bpy.types.NodeSocketShader) and outlet.node is not None:
        inputs, linked = _closure_inputs(outlet.node)
        members = {name: getattr(outlet.node, name) for name in ("distribution", "fresnel_type", "subsurface_method") if hasattr(outlet.node, name)}
        return *closure_openpbr(type(outlet.node), inputs, members=members), linked
    color = Socket(key="Color", kind=base_socket(type(outlet)))
    return {"emission_color": group_input(color), "emission_luminance": 1.0}, (), {"Color": (color, outlet)}


def _closure_inputs(node: bpy.types.Node, /) -> tuple[dict[str, Input], dict[str, tuple[Socket, bpy.types.NodeSocket]]]:
    """Reads the inputs of a closure by name, a direction nothing states as `None`.

    Returns:
        Each input's number, or an expression over the group socket that stands for what is linked to it, then that socket beside the linked source.
    """
    live = tuple(inlet for inlet in node.inputs if inlet.enabled and not inlet.is_unavailable)
    sources = {inlet.name: link.from_socket for inlet in live for link in links_of(inlet) if link.is_valid and not link.is_muted and link.from_socket is not None}
    linked = {inlet.name: (Socket(key=inlet.name, name=inlet.name, kind=base_socket(type(inlet))), sources[inlet.name]) for inlet in live if inlet.name in sources}

    def held(inlet: bpy.types.NodeSocket, /) -> Input:
        value: object = getattr(inlet, "default_value", None)
        if value is None or isinstance(value, bool | int | float):
            return value
        lanes = tuple(numpy.asarray(value, numpy.float64).tolist())
        return lanes if any(lanes) or isinstance(inlet, bpy.types.NodeSocketColor) else None

    return {inlet.name: group_input(linked[inlet.name][0]) if inlet.name in linked else held(inlet) for inlet in live}, linked


def _stated(uv_map: str, outlet: bpy.types.NodeSocket, /) -> tuple[dict[str, tuple[Input[float], ...]], Mapping[str, tuple[Socket, bpy.types.NodeSocket]]]:
    """States a closure lane by lane, its directions in the frame of the UV map. Terms of one value share their lanes, so a bake samples them once."""
    terms, _, linked = closure_terms(outlet)
    outward = geometry_normal()
    u, v = (tangent_normal(axis, uv_map=uv_map, signed=True) for axis in ((1.0, 0.0, 0.0), (0.0, 1.0, 0.0)))

    @cache
    def lanes(term: Input, count: int, /) -> tuple[Input[float], ...]:
        match term:
            case Expr(socket_type=bpy.types.NodeSocketColor):
                return tuple(term[name] for name in ("Red", "Green", "Blue")[:count])
            case Expr(socket_type=bpy.types.NodeSocketVector):
                return tuple(term[name] for name in ("X", "Y", "Z")[:count])
            case tuple():
                return tuple(map(float, term[:count]))
            case _:
                return (term if isinstance(term, Expr) else float(term),) * count

    def stretched(lobe: str, tangent: Input, turns: Input[float], /) -> tuple[Input[float], ...]:
        """Turns the stretch of a highlight into a vector at twice its angle from U. Without a tangent it runs around the object's own Z."""
        amount = terms.get(f"{lobe}_roughness_anisotropy", 0.0)
        if amount == 0.0:
            return 0.0, 0.0
        axis = Expr.of(bpy.types.ShaderNodeTangent, socket_type=bpy.types.NodeSocketVector, members={"direction_type": "RADIAL", "axis": "Z"}) if tangent is None else tangent
        turned = axis if turns == 0.0 else vector_rotate(axis, product(turns, tau), outward)
        angle = arithmetic("MULTIPLY", 2.0, arithmetic("ARCTAN2", vector_math("DOT_PRODUCT", turned, v), vector_math("DOT_PRODUCT", turned, u)))
        return tuple(product(amount, arithmetic(part, angle)) for part in ("COSINE", "SINE"))

    stated = {name: lanes(terms[name], len(usual)) for name, usual in TERMS.items() if terms.get(name) is not None}
    if not stated.keys() - LIGHT:
        return stated, linked
    radius, spread = terms.get("subsurface_radius"), terms.get("subsurface_radius_scale")
    return {
        **stated,
        **{name: tuple(vector_math("DOT_PRODUCT", normal, axis) for axis in (u, v, outward)) for name in ("geometry_normal", "geometry_coat_normal") if (normal := terms.get(name)) is not None},
        "stretch": stretched("specular", terms.get("geometry_tangent"), terms.get("tangent_turns", 0.0)),
        "coat_stretch": stretched("coat", terms.get("geometry_coat_tangent"), 0.0),
        **({"subsurface_reach": tuple(product(lane, radius) for lane in lanes(spread, 3))} if radius is not None and spread is not None else {}),
        "dispersion": (arithmetic("DIVIDE", terms.get("transmission_dispersion_scale", 0.0), terms.get("transmission_dispersion_abbe_number", 20.0)),),
    }, linked


# --- [TEXELS]


def _properties(worn: _Worn, lanes: Plane, unit: float, white_luminance: float, /) -> dict[str, Plane]:
    """States some texels of one material as listed properties, lengths in meters and colors in linear Rec.709."""
    one = numpy.ones((1, 1), numpy.float32)

    def drawn(value: float | _Sample, area: Plane, /) -> Plane:
        """Reads a lane, one that was sampled freed of the area it was weighed by."""
        if not isinstance(value, _Sample):
            return numpy.array([[value]], numpy.float32)
        lane = lanes[:, value.index, None]
        return numpy.where(area > _FAINT, lane / numpy.maximum(area, _FAINT), lane.mean() / max(float(area.mean()), _FAINT))

    def part(closure: _Closure, /) -> Part:
        area = numpy.maximum(drawn(closure.area, one), 0.0)
        return Part(area, {name: numpy.concatenate(numpy.broadcast_arrays(*(drawn(value, area) for value in values)), axis=-1) for name, values in closure.terms.items()})

    linear = numpy.array([Color(axis).from_scene_linear_to_rec709_linear()[:] for axis in numpy.eye(3).tolist()], numpy.float32)
    stated = joined(tuple(map(part, worn.closures)))
    optical = -numpy.log(numpy.clip(stated["transmission_color"][:, :3], numpy.finfo(numpy.float32).tiny, 1.0))
    colors = {name: numpy.concatenate((stated[name][:, :3] @ linear, stated[name][:, 3:]), axis=-1) for name in _COLORS}
    colors["emission_color"][:, 3] *= white_luminance
    lengths = {"height": drawn(worn.raised, one), "transmission_depth": stated["transmission_depth"], "subsurface_radius_scale": stated["subsurface_reach"]}
    facings = {"slope": stated["geometry_normal"], "coat_slope": stated["geometry_coat_normal"]}
    return {
        **{name: plane for name, plane in stated.items() if name not in {"transmission_scatter", "subsurface_reach", "geometry_normal", "geometry_coat_normal"}},
        **colors,
        "scattering": numpy.clip(stated["transmission_scatter"] / numpy.maximum(optical, _FAINT), 0.0, 1.0) @ linear,
        **{name: length * unit for name, length in lengths.items()},
        **{name: facing[:, :2] * numpy.array((-1.0, 1.0), numpy.float32) / numpy.maximum(facing[:, 2:], 0.05) for name, facing in facings.items()},
    }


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
