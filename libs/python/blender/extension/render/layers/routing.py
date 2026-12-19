"""View layer pass routing, render pass sources, ID documents, beauty recombination from light passes or light groups, presets, and File Output reconciliation."""

from collections.abc import Callable, Generator, Mapping
from contextlib import contextmanager
import datetime
from enum import auto, Enum
import functools
import itertools
from pathlib import Path
from types import MappingProxyType
from typing import Annotated, ClassVar, Final, Literal, Self

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import Block, Map
import mathutils
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.imaging.files.buffers import Depth, unassociated
from rasm.imaging.files.documents import Document, LayerGroup, PixelLayer
from rasm.imaging.files.images import Deflate, Storage
from rasm.imaging.files.multilayer import Matte, Multilayer, Pass, PassRole
from rasm.imaging.sampling.tiles import rng
from rasm.records import accumulated, Case, combined, content_hash, Fault, Faults, joined, label, Outcome, paired, Reason, Retention, transfer
from rasm.rendering.outputs import Output

from ...commands.invocations import Popup
from ...commands.operators import Answer, Call, Done, Empty, Operator, Unchanged
from ...data.ids.ids import IdName
from ...data.ids.ownership import Ownership, Saved
from ...data.lifecycle.events import runtime
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import Acquisitions, Registrable, Subscription, UnitHandler
from ...data.rna.descriptors import Descriptor, Value
from ...data.rna.paths import RnaPath, rooted, Struct
from ...data.rna.properties import choices, enum_choices, EnumItem, flagged
from ...data.rna.snapshots import assigned, Snapshot
from ...errors import HostReason
from ...nodes.expressions import built, lowered, placed
from ...nodes.graph import Expr, FrameNode, group_input, Link, math, mixed, rgba, Term, xyz
from ...nodes.interface import base_socket, DATA_TYPES, Interface, InterfacePanel, item_key, owned, Socket
from ...nodes.reconcile import Changes, made, NodeGroup, reconciled
from ...scene.cameras import render_views
from ...scene.lights.groups import LightGroupEdits
from ...scene.materials import DataPass
from ...settings.attachments import Attached, Attachment
from ...settings.presets import Preset
from ...ui.layout.rows import ConditionalRow, FUNCTIONS, Layout, OperatorButton, realized, RowDraw
from ...ui.layout.sections import Section
from ...ui.layout.values import Listing, Store
from ..compositor.color_ops import with_alpha
from ..outputs.formats import FileItem, FileItems, OutputFormat
from ..outputs.paths import file_output_path, NodePaths, OutputPath, Pathed, ScenePaths, today
from ..outputs.results import Finish, Layering, Written
from .layers import colors, LAYER_TAG, LayerTag, Role
from .passes import CryptomatteKind, Derived, EMISSION, ENVIRONMENT, Family, layer_listing, layer_of, LightSlot, OCCLUSION, PassFlags, PassRequest, required, synced, used

# --- [TYPES] ----------------------------------------------------------------------------

type Axis = Literal[-3, -2, -1, 1, 2, 3]
type PassFiles = bpy.types.bpy_prop_collection_idprop[PassFile]
type LightPass = Family | Descriptor
type Recombination = Lobes | LightGroups
type TermFilter = Callable[[Key, Expr, Option[Family], Expr], Expr]


class VectorSpace(Enum):
    """Space of a spatial vector pass."""

    WORLD = auto()
    CAMERA = auto()


class FileSplit(Enum):
    """Split of layer passes into files."""

    ONE = auto()
    CLASSES = auto()
    PASSES = auto()


class Recolor(Enum):
    """Colors an ID recolor writes onto layer names."""

    SPREAD = auto()
    SHUFFLE = auto()


# --- [CONSTANTS] ------------------------------------------------------------------------

NUKE_LAYERS: Final = MappingProxyType({"Image": "rgba", "Position": "Pworld", "Depth": "z"})
NUKE_CHANNELS: Final = MappingProxyType({"Depth": "Z"})
NUKE_AXES: Final[Mapping[VectorSpace, tuple[Axis, Axis, Axis]]] = MappingProxyType({VectorSpace.WORLD: (1, 3, -2), VectorSpace.CAMERA: (1, 2, -3)})
TERMS: Final[tuple[tuple[Key, LightPass, str], ...]] = (
    ("diffuse", Family.DIFFUSE, "Diffuse light gain"),
    ("glossy", Family.GLOSSY, "Glossy light gain"),
    ("transmission", Family.TRANSMISSION, "Transmitted light gain"),
    ("volume", Family.VOLUME, "Volume light gain"),
    ("emission", EMISSION, "Gain of emitters seen by camera"),
    ("environment", ENVIRONMENT, "Gain of background seen by camera, dropped under transparent film"),
)
GAIN: Final = Socket(key="gain", kind=bpy.types.NodeSocketFloat, min_value=-32.0, max_value=32.0)
STRENGTH: Final = Socket(key="strength", kind=bpy.types.NodeSocketFloatFactor, description="Ambient occlusion strength over family light", default_value=1.0)
TINT: Final = Socket(key="tint", kind=bpy.types.NodeSocketColor, description="Color multiplying group light", default_value=(1.0, 1.0, 1.0, 1.0))
OCCLUSION_PANEL: Final[Key] = "occlusion"
GROUP: Final[Key] = "group"
WATCHED: Final = tuple(
    (owner, owner.bl_rna.properties[member])
    for owner, members in (
        (bpy.types.ViewLayer, ("use", "name", "pass_cryptomatte_depth", "material_override")),
        (bpy.types.AOV, ("name", "type")),
        (bpy.types.Lightgroup, ("name",)),
        (bpy.types.Object, ("lightgroup", "color", "hide_render", "parent")),
        (bpy.types.World, ("lightgroup",)),
        (bpy.types.Material, ("diffuse_color",)),
        (bpy.types.RenderSettings, ("engine",)),
        (bpy.types.Scene, ("camera",)),
    )
    for member in members
)

# --- [MODELS] ---------------------------------------------------------------------------

# --- [RECOMBINATION]


class Lobes(Case, frozen=True, kw_only=True):
    """Light passes rebuilt under one gain per summed term and ambient occlusion, each term's panel toggling it."""


class LightGroups(Case, frozen=True, kw_only=True):
    """Light-group passes summed under group gains and tints, one panel per group in order."""

    groups: tuple[str, ...] = ()


class Recombined(Case, frozen=True, kw_only=True):
    """View layer's light passes or light groups recombined into beauty."""

    layer: str
    recombination: Recombination = Lobes()

    @property
    def interface(self) -> Interface:
        """Gain panels of the summed terms, each panel's toggle keeping its term."""
        match self.recombination:
            case Lobes():
                return Interface(
                    panels=(
                        *(
                            InterfacePanel.of(key, Interface(inputs=(msgspec.structs.replace(GAIN, description=f"{description} in stops"),)), description=description, toggle=Some(True))
                            for key, _, description in TERMS
                        ),
                        InterfacePanel.of(OCCLUSION_PANEL, Interface(inputs=(STRENGTH,)), description="Ambient occlusion over family light", toggle=Some(False)),
                    )
                )
            case LightGroups(groups=groups):
                return Interface(
                    panels=tuple(
                        InterfacePanel.of(
                            item_key(GROUP, index),
                            Interface(inputs=(msgspec.structs.replace(GAIN, description="Group light in stops"), TINT)),
                            name=name,
                            description="View layer light group",
                            toggle=Some(True),
                        )
                        for index, name in enumerate(groups, 1)
                    )
                )

    def requested(self, flags: PassFlags) -> PassRequest:
        """Requests every family, term, and occlusion pass flag, or Cycles for light groups."""
        match self.recombination:
            case Lobes():
                passes = frozenset().union(*(slot for _, held, _ in TERMS if isinstance(held, Family) for slot in flags.families[held]))
                return PassRequest(layer=self.layer, flags=passes | {held for _, held, _ in TERMS if isinstance(held, Descriptor)} | {OCCLUSION})
            case LightGroups():
                return PassRequest(layer=self.layer, condition=LightGroupEdits.cycles)

    def synced(self, names: tuple[str, ...]) -> Self:
        """Holds the given light group names in order."""
        match self.recombination:
            case LightGroups():
                return msgspec.structs.replace(self, recombination=LightGroups(groups=names))
            case Lobes():
                return self

    def recombined(
        self, outer: Callable[[Key], Expr], render: Expr, scene: bpy.types.Scene, offered: Mapping[str, str], flags: PassFlags, lobe: NodeGroup, filtered: Option[TermFilter] = NOTHING
    ) -> Outcome[Expr]:
        """Builds beauty with render alpha from the layer's Render Layers node, each term gained and, under a term filter, filtered before it sums.

        Args:
            outer: Group input of an interface key under the source.
            render: Render Layers node of the source view layer.
            scene: Scene whose transparent film drops the environment term.
            offered: Socket identifier per enabled Render Layers output name.
            flags: Pass flags naming each family's Render Layers outputs.
            lobe: Shared lobe total group.
            filtered: Filter of each term by key, pass, family, and the Render Layers node its guides read.

        Returns:
            `Ok` of beauty with render alpha. `Error` of every absent pass and `absent` naming the sum when no term is offered.
        """
        sockets = {name: render.at(identifier, bpy.types.NodeSocketColor) for name, identifier in offered.items()}

        def socket(name: str) -> Outcome[Expr]:
            return option.of_optional(sockets.get(name)).to_result_with(functools.partial(Fault.of, Reason.ABSENT, tuple(offered), member=name))

        def gained(source: Expr, key: Key) -> Expr:
            return source * (math("POWER", 2.0, outer(item_key(key, GAIN.key))) * outer(key))

        def total(terms: tuple[Expr, ...], requested: Key) -> Outcome[Expr]:
            return Ok(sum(terms[1:], terms[0])) if terms else Error(Fault.of(Reason.ABSENT, tuple(offered), member=requested))

        def finished(terms: tuple[tuple[Key, Expr, Option[Family]], ...], recombine: Callable[[Mapping[Key, Expr]], Outcome[Expr]]) -> Outcome[Expr]:
            picked = filtered.map(lambda term: {key: term(key, source, family, render) for key, source, family in terms}).default_with(lambda: {key: source for key, source, _ in terms})
            return combined(lambda alpha, color: with_alpha(color, alpha), socket("Alpha"), recombine(picked))

        match self.recombination:
            case Lobes():
                kept = tuple((key, held) for key, held, _ in TERMS if not (held is ENVIRONMENT and scene.render.film_transparent))
                families = tuple((key, held) for key, held in kept if isinstance(held, Family))

                def term(key: Key, held: LightPass) -> Option[Outcome[tuple[Key, Expr, Option[Family]]]]:
                    match held:
                        case Descriptor():
                            return Some(socket(held.prop.name).map(lambda node: (key, node, NOTHING)))
                        case family:
                            return lobed(flags.families[family], sockets, lobe).map(lambda node: Ok((key, node, Some(family))))

                def lobes(terms: Mapping[Key, Expr]) -> Outcome[Expr]:
                    strength = math("MULTIPLY", outer(OCCLUSION_PANEL), outer(item_key(OCCLUSION_PANEL, STRENGTH.key)))
                    light = total(tuple(gained(terms[key], key) for key, _ in families if key in terms), ", ".join(key for key, _ in families))
                    return light.map(lambda lit: sum((gained(terms[key], key) for key, held in kept if not isinstance(held, Family)), mixed(strength, lit, terms[OCCLUSION_PANEL], blend="MULTIPLY")))

                occluded = socket(OCCLUSION.prop.name).map(lambda source: (OCCLUSION_PANEL, source, NOTHING))
                return accumulated((*(answer for key, held in kept for answer in term(key, held).to_list()), occluded)).bind(lambda terms: finished(terms, lobes))
            case LightGroups(groups=groups):

                def grouped(terms: Mapping[Key, Expr]) -> Outcome[Expr]:
                    tinted = tuple(gained(mixed(1.0, terms[name], outer(item_key(GROUP, index, TINT.key)), blend="MULTIPLY"), item_key(GROUP, index)) for index, name in enumerate(groups, 1))
                    return total(tinted, "groups")

                return accumulated(socket(f"Combined_{name}") for name in groups).bind(lambda found: finished(tuple((name, source, NOTHING) for name, source in zip(groups, found)), grouped))


# --- [SETTINGS]


class PassFile(bpy.types.PropertyGroup):
    """File choice of the source the row names."""

    use_output: Annotated[bool, bpy.props.BoolProperty(name="File", description="Write the pass, skipped when off", default=True)]
    output: Annotated[
        str,
        bpy.props.EnumProperty(
            name="Output", description="Output class file holding pass", items=choices((member.name, label(member.name.lower()), "") for member in Output if member is not Output.PREVIEW)
        ),
    ]


class Routing(bpy.types.PropertyGroup):
    """Routing of view layer passes into files."""

    split: Annotated[str, bpy.props.EnumProperty(name="Files", description="One file, a file per output class, or a file per pass", items=enum_choices(FileSplit))]
    nuke: Annotated[bool, bpy.props.BoolProperty(name="Nuke", description="Write the layer names and axes Nuke reads, host names when off")]
    normals: Annotated[str, bpy.props.EnumProperty(name="Normals", description="Normal pass space", items=enum_choices(VectorSpace))]
    totals: Annotated[set[str], bpy.props.EnumProperty(name="Totals", description="Light families summed into one layer each", options={"ENUM_FLAG"}, items=enum_choices(Family))]
    derived: Annotated[set[str], bpy.props.EnumProperty(name="Derived", description="Light sums and depth layers built from passes", options={"ENUM_FLAG"}, items=enum_choices(Derived))]
    ids: Annotated[set[str], bpy.props.EnumProperty(name="ID Colors", description="Cryptomatte kinds drawn as one color per name", options={"ENUM_FLAG"}, items=enum_choices(CryptomatteKind))]
    files: Annotated[PassFiles, bpy.props.CollectionProperty(type=PassFile, name="Passes", description="File choice per pass")]


ROUTING: Final = Attachment(key="passes", form=Routing, owner=bpy.types.ViewLayer)


class Recoloring(bpy.types.PropertyGroup):
    """Colors an ID recolor writes."""

    mode: Annotated[str, bpy.props.EnumProperty(name="Colors", description="Evenly spaced hues, or the held colors shuffled among names", items=enum_choices(Recolor))]


class FileSocket(msgspec.Struct, frozen=True, kw_only=True):
    """Source identity, requested filename, term, socket type and storage class of a File Output item."""

    key: Key
    name: str
    term: Expr
    socket_type: type[bpy.types.NodeSocket]
    dimensions: Option[int]
    output: Output


class FileOutput(msgspec.Struct, frozen=True, kw_only=True):
    """Sources, output class, and node format of one File Output node."""

    output: Output
    format: OutputFormat
    sources: tuple[FileSocket, ...]


class LayerPlan(msgspec.Struct, frozen=True, kw_only=True):
    """Frame key and plan per File Output key of one used view layer."""

    frame: Key
    file_outputs: Mapping[Key, FileOutput]


class PassPreset(msgspec.Struct, frozen=True, kw_only=True):
    """Pass flags and routing saved together."""

    flags: Snapshot
    routing: Snapshot


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [IDS]


def named_entities(layer: bpy.types.ViewLayer, entity: CryptomatteKind) -> tuple[tuple[str, bpy.types.Object | bpy.types.Material, tuple[float, float, float]], ...]:
    """Returns name, block, and scene-linear color per Cryptomatte name of a layer in name order."""
    shown = (item for item in layer.objects if not item.hide_render and item.data is not None)
    roots: dict[bpy.types.Object, bpy.types.Object] = {}

    def root(item: bpy.types.Object) -> bpy.types.Object:
        def climb(current: Option[bpy.types.Object], _: None) -> Option[bpy.types.Object]:
            return current.filter(lambda parent: parent not in roots).bind(lambda parent: option.of_optional(parent.parent))

        ancestors = itertools.accumulate(itertools.repeat(None), climb, initial=Some(item))
        path = tuple(parent for ancestor in itertools.takewhile(option.is_some, ancestors) for parent in ancestor.to_list())
        top = roots.get(path[-1], path[-1])
        roots.update(dict.fromkeys(path, top))
        return top

    blocks: dict[str, bpy.types.Object | bpy.types.Material]
    match entity:
        case CryptomatteKind.OBJECT:
            blocks = {item.name: item for item in shown}
        case CryptomatteKind.ASSET:
            blocks = {top.name: top for top in map(root, shown)}
        case _:
            blocks = {held.name: held for held in ((layer.material_override,) if layer.material_override else (slot.material for item in shown for slot in item.material_slots if slot.material))}
    return tuple(
        (name, block, (float(red), float(green), float(blue)))
        for name, block in sorted(blocks.items())
        for red, green, blue, _ in (numpy.asarray(block.diffuse_color if isinstance(block, bpy.types.Material) else block.color),)
    )


def located_matte(scene: bpy.types.Scene, matte: Matte, layer: Option[str] = NOTHING) -> Outcome[tuple[bpy.types.ViewLayer, CryptomatteKind]]:
    """Resolves the matte's native namespace, or a routed file's known layer and bare pass name."""
    owner, _, bare = matte.name.rpartition(".")
    absent = functools.partial(Fault.of, Reason.ABSENT, matte.file.path, member=matte.name)
    return (
        layer
        .map(lambda name: layer_of(scene, name))
        .default_with(lambda: layer_of(scene, owner).map_error(lambda _: absent()))
        .filter_with(lambda held: owner in {"", held.name}, lambda _: absent())
        .bind(lambda held: CryptomatteKind.named(bare).to_result_with(absent).map(lambda entity: (held, entity)))
    )


@Operator.of(Recoloring)
def ids_recolor(call: Call[Recoloring]) -> Outcome[Answer]:
    """Set evenly spaced hues on layer ID names, or shuffle their colors among them."""
    mode = Recolor[call.properties.mode]

    def chosen(held: tuple[tuple[float, float, float], ...]) -> tuple[tuple[float, float, float], ...]:
        match mode:
            case Recolor.SPREAD:
                return colors(len(held), saturation=1.0, value=1.0)
            case Recolor.SHUFFLE:
                shuffled = list(held)
                rng(content_hash(Routing, arrays=(numpy.asarray(held),))).shuffle(shuffled)
                return tuple(shuffled)

    def painted(layer: bpy.types.ViewLayer, routing: Routing) -> Outcome[Answer]:
        match flagged(CryptomatteKind, routing.ids):
            case kinds if not kinds:
                return Ok(Unchanged(reason=f"{layer.name} draws no ID colors"))
            case kinds:
                return accumulated(
                    entity.color.write(block, (*color, (block.diffuse_color if isinstance(block, bpy.types.Material) else block.color)[3]))
                    for entity in kinds
                    for rows in (named_entities(layer, entity),)
                    for (_, block, _), color in zip(rows, chosen(tuple(color for _, _, color in rows)))
                ).map(lambda priors: Done() if any(prior.is_some() for prior in priors) else Unchanged(reason=f"{layer.name} ID colors hold chosen colors"))

    return rooted(bpy.types.ViewLayer, call.context).bind(lambda layer: ROUTING.read(call.identity, layer).bind(lambda routing: painted(layer, routing)))


def exported(scene: bpy.types.Scene, file: Written, identity: Identity) -> Outcome[None]:
    """Writes one ID layer file per matte of a written multilayer file, one layer per matte name a scene block colors, refusing a path equal to source."""

    def painted(path: OutputPath, matte: Matte, layer: bpy.types.ViewLayer, entity: CryptomatteKind) -> Outcome[str]:
        shown = {name: color for name, _, color in named_entities(layer, entity)}
        known = {name: shown[name] for name in matte.ids if name in shown}
        spec = matte.file.parts[matte.ranks[0].part]
        return (
            matte.view
            .or_else(file.view)
            .map(lambda name: option.of_optional(scene.render.views.get(name)).to_result_with(functools.partial(Fault.of, Reason.ABSENT, scene.render.views, member=name)).map(Some))
            .default_value(Ok(NOTHING))
            .bind(lambda view: path.literal(layer.name, Output.MATTE, Some(entity.pass_name), scene.frame_current, suffix=Some(f"{view.map(lambda held: held.file_suffix).default_value('')}.exr")))
            .map(str)
            .filter_with(lambda target: target != file.path, lambda target: Fault.of(HostReason.TAKEN, target, member=file.path))
            .bind(
                lambda target: Multilayer.written(
                    Path(target),
                    tuple((Pass(layer=name, channels=("R", "G", "B", "A"), role=PassRole.COLOR),) for name in known),
                    Storage(depth=Depth.HALF, compression=Some(Deflate())),
                    (spec.width, spec.height),
                    identity.manifest.stamp,
                    lambda held: matte.filled(frozenset({held.layer}), numpy.asarray(known[held.layer])),
                )
            )
            .map(str)
        )

    def matted(path: OutputPath, matte: Matte) -> Outcome[str]:
        return located_matte(scene, matte, file.layer).bind(lambda pair: painted(path, matte, *pair))

    return joined(
        lambda bound, mattes: accumulated(matted(bound, matte) for matte in mattes),
        ScenePaths().bound(identity).bind(lambda pathed: pathed.path(scene, today())),
        Multilayer.read(Path(file.path)).bind(lambda frame: Matte.found(frame, header=next(iter(frame.parts.values())))),
    ).map(lambda _: None)


def document(_identity: Identity, scene: bpy.types.Scene, frame: Multilayer, depth: Depth) -> Outcome[Document]:
    """Builds the ID document of a written frame, one layer group per matte and one layer per matte name in its block's display color."""
    first = next(iter(frame.parts.values()))
    size = (first.height, first.width)

    def grouped(index: int, matte: Matte) -> Outcome[tuple[LayerGroup, Option[NDArray[numpy.float32]]]]:
        spec = matte.file.parts[matte.ranks[0].part]
        part_size = (spec.height, spec.width)

        def cover(name: str, color: tuple[float, float, float]) -> Outcome[tuple[str, tuple[float, float, float], NDArray[numpy.float32]]]:
            shown = mathutils.Color(color).from_scene_linear_to_srgb()
            return matte.coverage(frozenset({name})).map(lambda plane: (name, (shown.r, shown.g, shown.b), plane))

        def covered(layer: bpy.types.ViewLayer, entity: CryptomatteKind) -> Outcome[tuple[tuple[str, tuple[float, float, float], NDArray[numpy.float32]], ...]]:
            return accumulated(cover(name, color) for name, _, color in named_entities(layer, entity))

        def layered(name: str, color: tuple[float, float, float], plane: NDArray[numpy.float32]) -> Outcome[PixelLayer]:
            return combined(
                lambda coded, alpha: PixelLayer(name=name, color=coded, alpha=alpha), depth.coded(numpy.broadcast_to(numpy.asarray(color, dtype=numpy.float32), (*part_size, 3))), depth.coded(plane)
            )

        return located_matte(scene, matte).bind(
            lambda pair: covered(*pair).bind(
                lambda rows: accumulated(itertools.starmap(layered, rows)).map(
                    lambda layers: (
                        LayerGroup(name=matte.view.map(lambda view: f"{matte.name} ({view})").default_value(matte.name), visible=index == 0, layers=layers),
                        Some(sum((plane[..., None] * numpy.asarray((*color, 1.0), dtype=numpy.float32) for _, color, plane in rows), start=numpy.zeros((*part_size, 4), numpy.float32)))
                        if index == 0
                        else NOTHING,
                    )
                )
            )
        )

    return Matte.found(frame, header=first).bind(
        lambda mattes: accumulated(itertools.starmap(grouped, enumerate(mattes))).bind(
            lambda groups: depth.coded(unassociated(next((composite for _, composite in groups), NOTHING).default_with(lambda: numpy.zeros((*size, 4), numpy.float32)))).map(
                lambda composite: Document(layers=tuple(group for group, _ in groups), composite=composite, colorspace="sRGB", density=scene.render.ppm_factor / scene.render.ppm_base)
            )
        )
    )


# --- [LOBES]


SOCKET_ALIASES: Final[Mapping[str, str]] = MappingProxyType({"use_pass_volume_direct": "Volume Direct"})


def lobe_group() -> Outcome[NodeGroup]:
    """Builds shared lobe total group, `(direct + indirect) * color`."""
    interface = Interface(
        outputs=(Socket(key="total", kind=bpy.types.NodeSocketColor),),
        inputs=tuple(Socket(key=slot, kind=bpy.types.NodeSocketColor, default_value=(1.0, 1.0, 1.0, 1.0) if slot is LightSlot.COLOR else (0.0, 0.0, 0.0, 1.0)) for slot in LightSlot),
    )
    terms = {slot: group_input(slot, bpy.types.NodeSocketColor) for slot in LightSlot}
    return built("lobe_total", interface, {"total": (terms[LightSlot.DIRECT] + terms[LightSlot.INDIRECT]) * terms[LightSlot.COLOR]}, bpy.types.CompositorNodeTree)


def lobed(slots: tuple[frozenset[Descriptor], frozenset[Descriptor], frozenset[Descriptor]], offered: Mapping[str, Term], group: NodeGroup) -> Option[Expr]:
    """Places lobe group over live Render Layers outputs named by a family's flags (including EEVEE `Volume Direct` alias), `Nothing` without direct or indirect output."""

    def socket_names(flag: Descriptor) -> tuple[str, ...]:
        alias = SOCKET_ALIASES.get(flag.prop.identifier)
        return (flag.prop.name, alias) if alias is not None and alias != flag.prop.name else (flag.prop.name,)

    linked: dict[str, Term] = {
        slot: offered[name] for slot, flags in zip(LightSlot, slots, strict=True) for name in sorted({candidate for flag in flags for candidate in socket_names(flag)}) if name in offered
    }
    return Some(placed(group, linked, "total")) if linked.keys() & {LightSlot.DIRECT, LightSlot.INDIRECT} else NOTHING


# --- [AXES]


def turned(vector: Expr, axes: tuple[Axis, Axis, Axis], camera: Option[bpy.types.Object]) -> Expr:
    """Converts vector to reader axes, in camera space when given a camera."""
    rotated = camera.map(
        lambda held: Expr(
            kind=bpy.types.FunctionNodeRotateVector,
            inputs=(
                ("Vector", vector),
                (
                    "Rotation",
                    Expr(
                        kind=bpy.types.FunctionNodeInvertRotation,
                        inputs=(("Rotation", Expr(kind=bpy.types.GeometryNodeObjectInfo, inputs=(("Object", IdName.of(held)),), socket="Rotation")),),
                        socket="Rotation",
                    ),
                ),
            ),
            socket="Vector",
            socket_type=bpy.types.NodeSocketVector,
        )
    ).default_value(vector)
    names: Mapping[int, Literal["X", "Y", "Z"]] = {1: "X", 2: "Y", 3: "Z"}
    return rotated if axes == (1, 2, 3) else xyz(*(-rotated[names[-axis]] if axis < 0 else rotated[names[axis]] for axis in axes))


def sources(scene: bpy.types.Scene, layer: bpy.types.ViewLayer, rendered: Expr, live: bpy.types.Node, routing: Routing, role: Role, group: NodeGroup) -> Outcome[tuple[FileSocket, ...]]:
    """Returns sources layer files write in socket order, derived layers and ID images after, each kept by its file row's `use_output`."""
    families = PassFlags.of().families
    offered = {socket.name: socket for socket in live.outputs if socket.enabled and socket.name != "Alpha" and base_socket(type(socket)) in DATA_TYPES}
    outputs = {name: msgspec.structs.replace(rendered, socket=socket.identifier, socket_type=type(socket)) for name, socket in offered.items()}
    spaces = {"Normal": VectorSpace[routing.normals], "Position": VectorSpace.WORLD, DataPass.POSITION.name.lower(): VectorSpace.WORLD, DataPass.REFERENCE.name.lower(): VectorSpace.WORLD}
    rows = {row.name: row for row in routing.files}

    def key(owner: type[object], member: str | None) -> Key:
        return f"i{content_hash(owner, member).hex()}"

    def missing(name: str) -> Faults:
        return Fault.of(Reason.ABSENT, live.outputs, member=name)

    def sourced(expr: Expr, socket_key: Key, name: str, socket_type: type[bpy.types.NodeSocket], output: Output, dimensions: Option[int] = NOTHING) -> tuple[FileSocket, ...]:
        listed = option.of_optional(rows.get(name))
        return (
            ()
            if listed.filter(lambda row: not row.use_output).is_some()
            else (FileSocket(key=socket_key, name=name, term=expr, socket_type=socket_type, dimensions=dimensions, output=listed.map(lambda row: Output[row.output]).default_value(output)),)
        )

    def oriented(name: str) -> Outcome[Expr]:
        read = outputs[name]
        match spaces.get(name), routing.nuke:
            case VectorSpace.CAMERA, nuke:
                return (
                    option
                    .of_optional(scene.camera)
                    .to_result_with(lambda: Fault.of(Reason.ABSENT, scene, member="camera"))
                    .map(lambda held: turned(read, NUKE_AXES[VectorSpace.CAMERA] if nuke else (1, 2, 3), Some(held)))
                )
            case VectorSpace() as space, True:
                return Ok(turned(read, NUKE_AXES[space], NOTHING))
            case None, True if name == "Vector":
                return Ok(rgba(read["Blue"], read["Alpha"], read["Red"], read["Green"]))
            case _:
                return Ok(read)

    def passed(name: str, socket: bpy.types.NodeSocket) -> Outcome[tuple[FileSocket, ...]]:
        carrier = base_socket(type(socket))
        dimensions = (
            Descriptor.resolve(socket, ("default_value",), bpy.types.FloatProperty).map(lambda member: Some(member.prop.array_length)) if carrier is bpy.types.NodeSocketVector else Ok(NOTHING)
        )
        classed = (
            Output.MATTE
            if any(name.startswith(entity.pass_name) and name.removeprefix(entity.pass_name).isdigit() for entity in CryptomatteKind)
            else Output.DATA
            if role is Role.DATA or carrier is not bpy.types.NodeSocketColor
            else Output.BEAUTY
        )
        return combined(lambda expr, dim: sourced(expr, key(type(live), socket.identifier), name, carrier, classed, dim), oriented(name), dimensions)

    def totaled(family: Family) -> Outcome[tuple[FileSocket, ...]]:
        return (
            lobed(families[family], outputs, group)
            .to_result_with(lambda: missing(family.total))
            .map(lambda summed: sourced(summed, key(type(family), family.name), family.total, bpy.types.NodeSocketColor, Output.BEAUTY))
        )

    def derived(kind: Derived) -> Outcome[tuple[FileSocket, ...]]:
        match kind:
            case Derived.DEPTH_MAP | Derived.INVERSE_DEPTH:
                return (
                    option
                    .of_optional(outputs.get("Depth"))
                    .to_result_with(lambda: missing("Depth"))
                    .map(lambda read: Expr(kind=bpy.types.CompositorNodeNormalize, inputs=(("Value", read),)) if kind is Derived.DEPTH_MAP else 1.0 / read)
                    .map(lambda term: sourced(term, key(Derived, kind.name), kind.label, bpy.types.NodeSocketFloat, Output.DATA))
                )
            case _:
                empty = frozenset[Descriptor]()
                slots = ((direct if kind is Derived.DIRECT_LIGHT else empty, indirect if kind is Derived.INDIRECT_LIGHT else empty, color) for direct, indirect, color in families.values())
                lit = tuple(found for held in slots for found in lobed(held, outputs, group).to_list())
                return Ok(sourced(sum(lit[1:], lit[0]), key(Derived, kind.name), kind.label, bpy.types.NodeSocketColor, Output.BEAUTY) if lit else ())

    def identified(entity: CryptomatteKind) -> Outcome[tuple[FileSocket, ...]]:
        source = f"{layer.name}.{entity.pass_name}"
        return accumulated(
            Ok((Expr(kind=bpy.types.CompositorNodeCryptomatteV2, members={"source": "RENDER", "scene": IdName.of(scene), "layer_name": source, "matte_id": name}, socket="Matte"), color))
            if "," not in name and name == name.strip()
            else Error(Fault.of(Reason.INVALID, name, f"{source} matte IDs split at commas and trim spaces"))
            for name, _, color in named_entities(layer, entity)
        ).map(
            lambda covers: (
                sourced(
                    with_alpha(functools.reduce(Expr.__add__, (cover * (*color, 1.0) for cover, color in covers)), functools.reduce(Expr.__add__, (cover for cover, _ in covers))),
                    key(type(entity), entity.name),
                    f"{entity.label} IDs",
                    bpy.types.NodeSocketColor,
                    Output.MATTE,
                )
                if covers
                else ()
            )
        )

    return accumulated((
        *itertools.starmap(passed, offered.items()),
        *map(totaled, flagged(Family, routing.totals)),
        *map(derived, flagged(Derived, routing.derived)),
        *map(identified, flagged(CryptomatteKind, routing.ids)),
    )).map(lambda parts: tuple(source for part in parts for source in part))


# --- [FILES]


def file_outputs(found: tuple[FileSocket, ...], split: FileSplit) -> Outcome[tuple[FileOutput, ...]]:
    """Splits layer sources into File Output nodes, one multilayer file unless split, each node in its output class's EXR."""
    match split:
        case FileSplit.ONE:
            classed: tuple[tuple[Output, tuple[FileSocket, ...]], ...] = ((Output.BEAUTY, found),) if found else ()
        case FileSplit.CLASSES | FileSplit.PASSES:
            classed = tuple((output, held) for output in Output if output is not Output.PREVIEW for held in (tuple(source for source in found if source.output is output),) if held)
    return accumulated(OutputFormat.exr(output, layered=split is not FileSplit.PASSES).map(lambda chosen: FileOutput(output=output, format=chosen, sources=held)) for output, held in classed)


def file_node(pathed: Pathed, path: OutputPath, layer: str, file_output: FileOutput, key: Key, *, nuke: bool) -> Outcome[Expr]:
    """Builds File Output node under `key` in its node format, data items of a file per pass overriding it with full-float EXR, items under the names the host stores."""
    data = OutputFormat.exr(Output.DATA, layered=False).to_option().filter(lambda _: not file_output.format.layered)

    def item(source: FileSocket, requested: str) -> FileItem:
        overridden = data.filter(lambda _: source.socket_type is not bpy.types.NodeSocketColor)
        return FileItem(
            name=requested,
            socket_type=DATA_TYPES[source.socket_type],
            vector_socket_dimensions=source.dimensions.default_value(msgspec.UNSET),
            override_node_format=overridden.map(lambda _: True).default_value(msgspec.UNSET),
            save_as_render=overridden.map(lambda _: False).default_value(msgspec.UNSET),
            format=overridden.default_value(msgspec.UNSET),
        )

    def node(paths: NodePaths) -> Expr:
        content = FileItems(items={source.key: item(source, requested) for source, requested in zip(file_output.sources, paths.items)})
        members = dict[str | RnaPath, Value](itertools.chain(((member.path, held) for member, held in paths.members.items()), file_output.format.members(("format",)).items()))
        return Expr(kind=bpy.types.CompositorNodeOutputFile, inputs=tuple((source.key, source.term) for source in file_output.sources), members=members, content=Some(content), key=Some(key))

    return pathed.node(
        path, layer, file_output.output, tuple(NUKE_LAYERS.get(source.name, source.name) if nuke else source.name for source in file_output.sources), layered=file_output.format.layered
    ).map(node)


# --- [SERVICES] -------------------------------------------------------------------------


class PassRouting(msgspec.Struct, frozen=True, kw_only=True):
    """`RoutingRow` bound to an identity, with the attachments its plans read."""

    identity: Identity
    routing: Attached[Routing]
    pathed: Pathed
    layers: Attached[LayerTag]
    lobe: NodeGroup

    def held(self, scene: bpy.types.Scene) -> Option[bpy.types.NodeTree]:
        """Returns routing tree identity holds for scene."""
        return RoutingRow.ownership.found(self.identity, of=Some(scene))

    def file_node(self, scene: bpy.types.Scene, view: str, file_output: FileOutput, key: Key) -> Outcome[Expr]:
        """Builds one File Output node of a view layer under its routing at today's scene path."""
        return layer_of(scene, view).bind(lambda layer: self.pathed.path(scene, today()).bind(lambda path: file_node(self.pathed, path, view, file_output, key, nuke=self.routing.struct(layer).nuke)))

    def framed(
        self, scene: bpy.types.Scene, held: dict[Key, bpy.types.Node], path: Outcome[OutputPath], prefix: Key, layer: bpy.types.ViewLayer
    ) -> Outcome[tuple[FrameNode, tuple[Link, ...], LayerPlan]]:
        """Plans frame, Render Layers node, sources, and File Output nodes of one used layer, the output path read only by File Output nodes."""
        render_key = f"{prefix}_render"
        rendered = Expr(kind=bpy.types.CompositorNodeRLayers, members={"scene": IdName.of(scene), "layer": layer.name}, key=Some(render_key))
        routing, record = self.routing.struct(layer), self.layers.struct(layer)

        def planned(plan: Mapping[Key, FileOutput]) -> Outcome[tuple[FrameNode, tuple[Link, ...], LayerPlan]]:
            return (
                (path.bind(lambda at: accumulated(file_node(self.pathed, at, layer.name, file_output, key, nuke=routing.nuke) for key, file_output in plan.items())) if plan else Ok(()))
                .bind(lambda files: lowered(bpy.types.CompositorNodeTree, rendered, *files))
                .map(
                    lambda merged: (
                        FrameNode(members={"label": layer.name, "use_custom_color": True, "color": record.color.from_scene_linear_to_srgb()[:]}, nodes=merged.nodes),
                        merged.links,
                        LayerPlan(frame=prefix, file_outputs=plan),
                    )
                )
            )

        return (
            option
            .of_optional(held.get(render_key))
            .map(lambda live: sources(scene, layer, rendered, live, routing, Role[record.role], self.lobe))
            .default_value(Ok(()))
            .bind(lambda found: file_outputs(found, FileSplit[routing.split]))
            .bind(lambda found: planned(MappingProxyType({f"{prefix}_{file_output.output.name.lower()}_{'layered' if file_output.format.layered else 'exr'}": file_output for file_output in found})))
        )

    def planned(self, scene: bpy.types.Scene, tree: Option[bpy.types.NodeTree], path: Outcome[OutputPath]) -> Outcome[tuple[NodeGroup, dict[bpy.types.ViewLayer, LayerPlan]]]:
        """Plans scene routing group, reading offered sockets from held tree."""
        held = tree.map(lambda found: owned(found, self.identity)).default_value({})
        layers = used(scene)
        return accumulated(self.framed(scene, held, path, f"layer_{index}", layer) for index, layer in enumerate(layers)).bind(
            lambda frames: built(
                RoutingRow.ownership.key,
                Interface(outputs=(Socket(key="result", name="Image", kind=bpy.types.NodeSocketColor),), inputs=(Socket(key="image", kind=bpy.types.NodeSocketColor),)),
                {"result": group_input("image", bpy.types.NodeSocketColor)},
                bpy.types.CompositorNodeTree,
            ).map(
                lambda group: (
                    msgspec.structs.replace(
                        group,
                        graph=msgspec.structs.replace(
                            group.graph,
                            nodes={**group.graph.nodes, **{plan.frame: frame for frame, _, plan in frames}},
                            links=tuple(dict.fromkeys((*group.graph.links, *(link for _, links, _ in frames for link in links)))),
                        ),
                    ),
                    {layer: plan for layer, (_, _, plan) in zip(layers, frames)},
                )
            )
        )

    def reconciled(self, scene: bpy.types.Scene, context: bpy.types.Context, path: Outcome[OutputPath]) -> Outcome[Changes]:
        """Reconciles passes, AOVs, the light groups scene emitters name, and routing to scene settings, called after overrides apply or revert."""
        flags = PassFlags.of()

        def rebuilt(first: NodeGroup) -> Outcome[Changes]:
            return made(first, self.identity, of=Some(scene)).bind(lambda tree: self.planned(scene, Some(tree), path).bind(lambda planned: reconciled(planned[0], tree, self.identity)))

        return (
            required(
                scene,
                context,
                tuple(
                    PassRequest(layer=layer.name, flags=flags.enabled_for(flagged(Family, routing.totals), flagged(Derived, routing.derived), flagged(CryptomatteKind, routing.ids)))
                    for layer in used(scene)
                    for routing in (self.routing.struct(layer),)
                ),
            )
            .bind(lambda _: synced(scene, self.identity))
            .bind(lambda _: self.planned(scene, self.held(scene), path))
            .bind(lambda first: rebuilt(first[0]))
        )

    def placed(self, scene: bpy.types.Scene, path: OutputPath) -> Outcome[OutputPath]:
        """Stores path as the scene's render path, then reconciles routing to it."""
        return self.pathed.placed(scene, path).bind(lambda _: self.reconciled(scene, bpy.context, Ok(path))).map(lambda _: path)

    def refreshed(self, context: bpy.types.Context, day: datetime.date) -> Outcome[None]:
        """Reconciles every editable scene with stored layer routing at `day`, owned runtime scenes skipped."""

        def refresh(scene: bpy.types.Scene) -> Outcome[Changes]:
            return self.reconciled(scene, context, self.pathed.path(scene, day))

        return rooted(bpy.types.BlendData, context).bind(
            lambda data: accumulated(
                refresh(scene) for scene in data.scenes if scene.is_editable if not runtime(self.identity, scene) if any(self.routing.stored(layer) for layer in scene.view_layers)
            ).map(lambda _: None)
        )

    def watched(self, body: Callable[[], Outcome[None]] | None = None) -> tuple[Subscription, ...]:
        """Builds subscriptions queueing routing refreshes, one per pass flag, watched setting, and runtime attachment member."""
        groups = tuple((form, prop) for form in (self.routing.form, self.pathed.attached.form, self.layers.form) for prop in form.bl_rna.properties if prop.is_runtime)
        callback = body if body is not None else lambda: self.refreshed(bpy.context, today())
        return tuple(Subscription(owner=owner, setting=prop, body=callback) for owner, prop in (*((owner, flag.prop) for owner, flag in PassFlags.of().every), *WATCHED, *groups))

    def listing(self) -> Listing[PassPreset]:
        """Returns pass presets over layer flags and routing, applied to every used layer."""
        flags = PassFlags.of()
        families = flags.families
        selection = Some(tuple(flag for _, flag in flags.every))
        eevee = frozenset().union(
            *(direct | color for direct, _, color in (families[Family.DIFFUSE], families[Family.GLOSSY], families[Family.TRANSMISSION])),
            families[Family.VOLUME][0] & frozenset(flag for owner, flag in flags.every if owner is bpy.types.ViewLayerEEVEE),
        )
        common = frozenset({EMISSION, ENVIRONMENT})
        shadows = frozenset(flag for _, flag in flags.every if flag.prop.identifier in {"use_pass_transparent", "use_pass_shadow"})
        recipes = (
            ("lightray_rebuild", common | flags.lobes, (), (Derived.DIRECT_LIGHT, Derived.INDIRECT_LIGHT)),
            ("material_rebuild", common | flags.lobes, tuple(Family), ()),
            ("multipass_breakdown", common | flags.lobes, (), ()),
            ("eevee_material_rebuild", common | eevee, (Family.DIFFUSE, Family.GLOSSY, Family.TRANSMISSION, Family.VOLUME), ()),
            ("eevee_multipass", common | eevee | shadows | {OCCLUSION}, (), ()),
        )

        def stock(enabled: frozenset[Descriptor], totals: tuple[Family, ...], derived: tuple[Derived, ...]) -> PassPreset:
            return PassPreset(
                flags=Snapshot.of(bpy.types.ViewLayer, {flag.path: flag in enabled for _, flag in flags.every}),
                routing=Snapshot.of(self.routing.form, {("totals",): tuple(sorted(str(member.name) for member in totals)), ("derived",): tuple(sorted(str(member.name) for member in derived))}),
            )

        def captured(layer: bpy.types.ViewLayer) -> Outcome[PassPreset]:
            return combined(lambda layer_flags, routing: PassPreset(flags=layer_flags, routing=routing), Snapshot.capture(layer, selection), Snapshot.capture(self.routing.struct(layer)))

        def same(current: PassPreset, value: PassPreset) -> bool:
            return not transfer(current.flags.tree, value.flags.tree) and not transfer(current.routing.tree, value.routing.tree)

        def applied(value: PassPreset, layer: bpy.types.ViewLayer) -> Outcome[object]:
            return paired(value.flags.apply(layer).outcome, value.routing.apply(self.routing.struct(layer)).outcome)

        return layer_listing(msgspec.structs.replace(RoutingRow.presets, stock={name: stock(enabled, totals, derived) for name, enabled, totals, derived in recipes}), captured, same, applied)


class RoutingRow(ConditionalRow, frozen=True):
    """Row of pass routing, its layering the ID document export of a written frame."""

    key: ClassVar[Key] = ROUTING.key
    prerequisites: ClassVar[tuple[Registrable, ...]] = (ROUTING, LAYER_TAG, ScenePaths.attachment)
    presets: ClassVar[Preset[PassPreset]] = Preset(key=key, decoder=msgspec.json.Decoder(PassPreset))
    ownership: ClassVar[Ownership[bpy.types.CompositorNodeTree]] = Ownership(kind=bpy.types.CompositorNodeTree, key=key, saved=Saved.USED)
    layering: ClassVar[Layering] = Layering(key=key, document=document)
    title: ClassVar[str] = label(key)

    @staticmethod
    def bound(identity: Identity) -> Outcome[PassRouting]:
        """Binds attachments and the lobe group."""
        return combined(
            lambda routing, pathed, layers, lobe: PassRouting(identity=identity, routing=routing, pathed=pathed, layers=layers, lobe=lobe),
            ROUTING.bound(identity),
            ScenePaths().bound(identity),
            LAYER_TAG.bound(identity),
            lobe_group(),
        )

    def written(self, scene: bpy.types.Scene, frame: int, identity: Identity, animation: Option[bool]) -> Outcome[tuple[Written, ...]]:
        """Reads routed native filenames and formats under the producing call's animation mode, none without a routing tree."""

        def files(routing: PassRouting, layer: bpy.types.ViewLayer, live: bpy.types.CompositorNodeOutputFile, file_output: FileOutput) -> Outcome[tuple[Written, ...]]:
            nuke = routing.routing.struct(layer).nuke

            def targeted() -> tuple[tuple[bpy.types.ImageFormatSettings, Option[bpy.types.NodeCompositorFileOutputItem], Map[str, str]], ...]:
                stored = FileItems.held(live, identity)
                items = tuple((source, item) for source in file_output.sources for item in option.of_optional(stored.get(source.key)).to_list())
                settings = live.format
                return (
                    ((settings, NOTHING, Map.of_seq((item.name, source.name) for source, item in items)),)
                    if settings.file_format == "OPEN_EXR_MULTILAYER"
                    else tuple((item.format if item.override_node_format else settings, Some(item), Map.of_seq((("", source.name),))) for source, item in items)
                )

            def written_at(settings: bpy.types.ImageFormatSettings, item: Option[bpy.types.NodeCompositorFileOutputItem], passes: Map[str, str]) -> Outcome[tuple[Written, ...]]:
                individual = settings.views_format == "INDIVIDUAL" or (settings.file_format == "OPEN_EXR_MULTILAYER" and settings.views_format != "MULTIVIEW")
                views = tuple(map(Some, render_views(scene.render))) if scene.render.use_multiview and individual else (NOTHING,)
                return accumulated(
                    file_output_path(scene, live, settings, frame, animation=animation, item=item, view=view).map(
                        lambda file: Written.of(
                            str(file), settings, file_output.output, NUKE_CHANNELS if nuke else MappingProxyType({}), Some(layer.name), passes, view=view.map(lambda held: held.name)
                        )
                    )
                    for view in views
                ).map(lambda found: tuple(file for held in found for file in held.to_list()))

            return accumulated(itertools.starmap(written_at, targeted())).map(lambda found: tuple(file for group in found for file in group))

        def collected(routing: PassRouting, tree: bpy.types.NodeTree) -> Outcome[tuple[Written, ...]]:
            held = owned(tree, identity)
            keys = {node: key for key, node in held.items()}
            current = routing.pathed.path(scene, today())
            return (
                accumulated(
                    layer_of(scene, source.layer).bind(lambda layer: routing.framed(scene, held, current, prefix, layer).map(lambda frame_plan: (layer, frame_plan[2])))
                    for source in held.values()
                    if isinstance(source, bpy.types.CompositorNodeRLayers)
                    for parent in option.of_optional(source.parent).to_list()
                    for prefix in option.of_optional(keys.get(parent)).to_list()
                )
                .bind(
                    lambda plans: accumulated(
                        files(routing, layer, live, file_output)
                        for layer, plan in plans
                        for key, file_output in plan.file_outputs.items()
                        for live in (held.get(key),)
                        if isinstance(live, bpy.types.CompositorNodeOutputFile)
                    )
                )
                .map(lambda parts: tuple(itertools.chain.from_iterable(parts)))
            )

        return self.bound(identity).bind(lambda routing: routing.held(scene).map(functools.partial(collected, routing)).default_value(Ok(())))

    @staticmethod
    def commands(identity: Identity) -> tuple[Operator[Empty] | Operator[Recoloring] | Operator[bpy.types.PropertyGroup], ...]:
        """Returns the routing commands, the file row search listing the context layer's unlisted sources."""
        return (passes_update, ids_recolor, adding(identity.package))

    def drawn(self, identity: Identity) -> Outcome[RowDraw]:
        """Draws the routing commands over the preset rows."""
        buttons = (
            OperatorButton(target=passes_update),
            OperatorButton(target=ids_recolor, function=FUNCTIONS["operator_enum"], keywords={"property": "mode"}),
            OperatorButton(target=adding(identity.package)),
        )
        return self.bound(identity).bind(
            lambda routing: realized((Layout(rows=buttons, container=Some(lambda layout: layout.grid_flow(row_major=True, even_columns=True))), routing.listing()), identity)
        )

    @contextmanager
    def acquisitions(self, identity: Identity) -> Generator[Outcome[Acquisitions]]:
        """Returns routing acquisitions with msgbus notifications deferred to the main-thread scheduler."""
        bound = self.bound(identity)
        match bound:
            case Ok(routing):
                with identity.scheduler.deferred(lambda: routing.refreshed(bpy.context, today()).map(lambda _: NOTHING)) as schedule:

                    def queued() -> Outcome[None]:
                        schedule()
                        return Ok(None)

                    yield Ok((
                        self.ownership,
                        routing.lobe,
                        *self.commands(identity),
                        routing.listing(),
                        *(UnitHandler(handlers=handlers, body=lambda: routing.refreshed(bpy.context, today())) for handlers in (bpy.app.handlers.load_post, bpy.app.handlers.save_post)),
                        *routing.watched(queued),
                    ))
            case Error(faults):
                yield Error(faults)

    def section(self, retention: Option[Callable[[Identity], Outcome[Retention]]] = NOTHING) -> Section[Routing]:
        """Returns File Output section over context layer routing store."""
        return Section(key=self.key, title=Some("File Output"), rows=(self,), store=Some(Store(attachment=ROUTING, retention=retention)))


# --- [COMMANDS] -------------------------------------------------------------------------


def unlisted(identity: Identity, context: bpy.types.Context) -> Outcome[tuple[FileSocket, ...]]:
    """Returns context layer sources no file row holds."""

    def searched(routing: PassRouting, layer: bpy.types.ViewLayer, scene: bpy.types.Scene) -> Outcome[tuple[FileSocket, ...]]:
        taken = {row.name for row in routing.routing.struct(layer).files}
        return routing.planned(scene, routing.held(scene), routing.pathed.path(scene, today())).map(
            lambda planned: tuple(
                source for plan in option.of_optional(planned[1].get(layer)).to_list() for file_output in plan.file_outputs.values() for source in file_output.sources if source.name not in taken
            )
        )

    return joined(searched, RoutingRow.bound(identity), rooted(bpy.types.ViewLayer, context), rooted(bpy.types.Scene, context))


@Operator.of(Empty)
def passes_update(call: Call[Empty]) -> Outcome[Answer]:
    """Reconcile scene pass routing and File Output nodes."""
    return joined(lambda row, scene: row.reconciled(scene, call.context, row.pathed.path(scene, today())), RoutingRow.bound(call.identity), rooted(bpy.types.Scene, call.context)).map(lambda _: Done())


def pass_file_add(call: Call[bpy.types.PropertyGroup]) -> Outcome[Answer]:
    """Add file choice for a layer pass."""
    name = call.properties.name

    def added(source: FileSocket) -> Outcome[Answer]:
        return (
            rooted(bpy.types.ViewLayer, call.context)
            .bind(lambda layer: ROUTING.read(call.identity, layer))
            .bind(lambda routing: assigned(routing.files.add(), {("name",): name, ("output",): source.output.name}))
            .map(lambda _: Done())
        )

    return (
        unlisted(call.identity, call.context)
        .bind(lambda found: Block.of_seq(found).filter(lambda source: source.name == name).try_head().to_result_with(lambda: Fault.of(Reason.ABSENT, call.context.view_layer, member=name)))
        .bind(added)
        if name
        else Ok(Unchanged(reason="Every layer pass has a file row"))
    )


@functools.cache
def adding(package: str) -> Operator[bpy.types.PropertyGroup]:
    """Builds the file row command of an extension once, its search listing the context layer's unlisted sources."""

    def items(_owner: Struct, context: bpy.types.Context | None) -> tuple[EnumItem, ...]:
        found = option.of_optional(context).map(lambda held: Identity.read(package).bind(lambda identity: unlisted(identity, held)).default_value(())).default_value(())
        return choices((source.name, source.name, f"{source.output.name.title()} pass") for source in found)

    form: type[bpy.types.PropertyGroup] = type(
        "PassName",
        (bpy.types.PropertyGroup,),
        {"__doc__": "Source name a file row adds from sources no row holds.", "__annotations__": {"name": bpy.props.EnumProperty(name="Pass", description="Pass the file row names", items=items)}},
    )
    return Operator(form=form, invoke=Some(Popup(functools.partial(bpy.types.WindowManager.invoke_search_popup))), primary=Some("name"), run=pass_file_add)


# --- [COMPOSITION] ----------------------------------------------------------------------

ids_export: Final = Finish(run=exported, formats=frozenset({"OPEN_EXR_MULTILAYER"}))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "NUKE_CHANNELS",
    "ROUTING",
    "TERMS",
    "FileOutput",
    "FileSocket",
    "FileSplit",
    "LayerPlan",
    "LightGroups",
    "LightPass",
    "Lobes",
    "PassFile",
    "PassPreset",
    "PassRouting",
    "Recolor",
    "Recoloring",
    "Recombination",
    "Recombined",
    "Routing",
    "RoutingRow",
    "TermFilter",
    "VectorSpace",
    "document",
    "exported",
    "file_node",
    "file_outputs",
    "ids_export",
    "ids_recolor",
    "lobe_group",
    "lobed",
    "pass_file_add",
    "passes_update",
    "sources",
]
