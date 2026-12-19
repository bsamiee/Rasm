"""View layers: the layer list with tags and roles, setup overrides, collection restrictions, palette tints, renames, splits, and the settings clipboard."""

from collections.abc import Mapping
import colorsys
from contextlib import ExitStack
from enum import auto, Enum
from functools import partial, reduce
from types import MappingProxyType
from typing import Annotated, Final

import bpy
from expression import Ok, Option, option, Some
from expression.collections import Block
from expression.extra.result import catch
import mathutils
import networkx
import numpy

from rasm.records.faults import accumulated, combined, Fault, joined, Outcome, Reason
from rasm.rendering.outputs import Fields, NumberKey, OutputName, TextKey

from ...commands.operators import Answer, answered, Call, Done, Empty, Operator, Unchanged
from ...commands.placements import Placement
from ...data.ids.ownership import retained
from ...data.lifecycle.identity import Identity
from ...data.rna.conditions import Scenes, ViewLayers
from ...data.rna.descriptors import Descriptor, Value, written
from ...data.rna.enums import choices, enum_choices
from ...data.rna.paths import rooted
from ...data.rna.snapshots import Applied, Snapshot
from ...errors import HostReason
from ...scene.collections import walked
from ...scene.materials import Clay, material, Utility
from ...settings.attachments import Attachment
from ...ui.layout.lists import ItemList
from ...ui.layout.members import Member
from ...ui.layout.rows import FUNCTIONS, Layout, operator_button, OperatorButton, Property, RowContent
from ...ui.layout.sections import Section
from ...ui.layout.tables import SettingsTable, TreeTable
from .passes import layer_of, soloed, used

# --- [TYPES] ----------------------------------------------------------------------------


class Extent(Enum):
    """Collections a restriction edit reaches."""

    ONE = auto()
    CHILDREN = auto()
    ISOLATE = auto()


class Role(Enum):
    """View layer purpose."""

    BEAUTY = auto()
    DATA = auto()


class Palette(Enum):
    """Tag palette: hues spaced on the color wheel, or a published color-blind safe palette valued by its sRGB hex colors."""

    SPECTRUM = ""
    DESIGN_LIBRARY = "648FFF 785EF0 DC267F FE6100 FFB000"
    WONG = "000000 E69F00 56B4E9 009E73 F0E442 0072B2 D55E00 CC79A7"
    TOL = "332288 117733 44AA99 88CCEE DDCC77 CC6677 AA4499 882255"


class RenameScope(Enum):
    """Scenes a rename reaches."""

    SCENE = auto()
    FILE = auto()


class Setup(Enum):
    """Material override a layer toggles, valued by its owned surface setup."""

    CLAY = Clay()
    DATA = Utility()


class Part(Enum):
    """Settings the clipboard copies off the active layer."""

    LAYER = auto()
    COLLECTIONS = auto()


class PasteScope(Enum):
    """View layers a paste reaches."""

    ACTIVE = auto()
    USED = auto()
    ALL = auto()


# --- [CONSTANTS] ------------------------------------------------------------------------

SATURATION: Final = 0.7
VALUE: Final = 0.36
RESTRICTIONS: Final[Mapping[str, Descriptor[bpy.types.BoolProperty]]] = MappingProxyType({
    prop.identifier: Descriptor(root=bpy.types.LayerCollection, prop=prop) for prop in bpy.types.LayerCollection.bl_rna.properties if isinstance(prop, bpy.types.BoolProperty) and not prop.is_readonly
})
FLAGS: Final = choices((member.prop.identifier, member.prop.name, member.prop.description) for member in RESTRICTIONS.values())

# --- [MODELS] ---------------------------------------------------------------------------


class CollectionState(bpy.types.PropertyGroup):
    """Restriction value of a collection in one view layer."""

    layer: Annotated[str, bpy.props.StringProperty(name="View Layer", description="View layer the edit writes")]
    collection: Annotated[int, bpy.props.IntProperty(name="Collection", description="Session identifier of the collection the edit writes")]
    flag: Annotated[str, bpy.props.EnumProperty(name="Restriction", description="Restriction the edit writes", items=FLAGS)]
    value: Annotated[bool, bpy.props.BoolProperty(name="Value", description="Restriction value written")]
    extent: Annotated[str, bpy.props.EnumProperty(name="Extent", description="Collections the edit reaches", items=enum_choices(Extent))]


class LayerTag(bpy.types.PropertyGroup):
    """Purpose and tag of a view layer."""

    role: Annotated[str, bpy.props.EnumProperty(name="Role", description="Beauty layers form image, data layers hold data passes and mattes", items=enum_choices(Role))]
    color: Annotated[
        mathutils.Color,
        bpy.props.FloatVectorProperty(
            name="Tag", description="Layer color in lists and on its nodes", subtype="COLOR", min=0.0, max=1.0, default=mathutils.Color((VALUE,) * 3).from_srgb_to_scene_linear()[:]
        ),
    ]


class Renaming(bpy.types.PropertyGroup):
    """Rename of every layer by its list position."""

    template: Annotated[str, bpy.props.StringProperty(name="Names", description="Layer name grammar holding {order:<width>} and {layer}", default="{order:2}_{layer}")]
    scope: Annotated[str, bpy.props.EnumProperty(name="Scenes", description="Scenes rename reaches", items=enum_choices(RenameScope))]


class Tinting(bpy.types.PropertyGroup):
    """Tag colors written from a palette."""

    palette: Annotated[str, bpy.props.EnumProperty(name="Palette", description="Palette tags take in list order", items=enum_choices(Palette))]
    saturation: Annotated[float, bpy.props.FloatProperty(name="Saturation", description="Saturation of every spectrum hue", subtype="FACTOR", min=0.0, max=1.0, default=SATURATION)]
    value: Annotated[float, bpy.props.FloatProperty(name="Value", description="Brightness of every spectrum hue", subtype="FACTOR", min=0.0, max=1.0, default=VALUE)]


class Splitting(bpy.types.PropertyGroup):
    """Split of top-level collections into layers."""

    others: Annotated[str, bpy.props.EnumProperty(name="Others", description="Restriction other top-level collections take in a new layer", items=FLAGS, default="indirect_only")]


class Overriding(bpy.types.PropertyGroup):
    """Setup material override toggled on the active layer."""

    setup: Annotated[str, bpy.props.EnumProperty(name="Setup", description="Owned surface setup the override applies", items=enum_choices(Setup))]


class Clipboard(bpy.types.PropertyGroup):
    """Settings copied off the active layer and the layers a paste reaches."""

    part: Annotated[str, bpy.props.EnumProperty(name="Part", description="View layer settings or collection states the copy takes", items=enum_choices(Part))]
    scope: Annotated[str, bpy.props.EnumProperty(name="Layers", description="View layers the paste writes", items=enum_choices(PasteScope))]


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [RESTRICTIONS]


def applied_restriction(scene: bpy.types.Scene, *, layer: str, collection: int, flag: Descriptor[bpy.types.BoolProperty], value: bool, extent: Extent) -> Outcome[int]:
    """Writes a restriction value onto the collection with session identifier in the named layer, returning changed layer collection count."""

    def wrote(held: bpy.types.ViewLayer, target: bpy.types.LayerCollection, ancestors: tuple[bpy.types.LayerCollection, ...]) -> Outcome[int]:
        writes: tuple[tuple[bpy.types.LayerCollection, bool], ...]
        match extent:
            case Extent.ONE:
                writes = ((target, value),)
            case Extent.CHILDREN:
                writes = tuple((node, value) for node, _ in walked(target))
            case Extent.ISOLATE:
                kept = frozenset(node for node, _ in walked(target)) | frozenset(ancestors)
                writes = tuple((node, value == (node in kept)) for node, parents in walked(held.layer_collection) if parents)
        return accumulated(flag.write(node, state) for node, state in writes if node != held.layer_collection).map(lambda prior: sum(each.is_some() for each in prior))

    def located(held: bpy.types.ViewLayer) -> Outcome[int]:
        return (
            Block
            .of_seq((node, ancestors) for node, ancestors in walked(held.layer_collection) if node.collection.session_uid == collection)
            .try_head()
            .to_result_with(lambda: Fault.of(Reason.ABSENT, held.layer_collection, member=collection))
            .bind(lambda path: wrote(held, *path))
        )

    return layer_of(scene, layer).bind(located)


def collection_grid(context: bpy.types.Context) -> tuple[tuple[str, ...], tuple[tuple[int, bpy.types.Collection, tuple[Option[bpy.types.LayerCollection], ...]], ...]]:
    """Returns the context scene's layer names and collection branches, one cell per view layer in scene order."""
    layers = tuple(layer for scene in option.of_optional(context.scene).to_list() for layer in scene.view_layers)
    cells = tuple({node.collection.session_uid: node for node, _ in reversed(tuple(walked(layer.layer_collection)))} for layer in layers)
    return tuple(layer.name for layer in layers), tuple(
        (len(ancestors) - 1, node.collection, tuple(option.of_optional(held.get(node.collection.session_uid)) for held in cells))
        for root in layers[:1]
        for node, ancestors in walked(root.layer_collection)
        if ancestors
    )


# --- [LAYERS]


def moved_layer(context: bpy.types.Context, current: int, row: int) -> Outcome[None]:
    """Moves the context scene's view layer at `current` to `row`."""
    return rooted(bpy.types.Scene, context).bind(
        lambda scene: catch(scene.view_layers.move, exception=RuntimeError)(current, row).map(lambda _: None).map_error(partial(Fault.of, HostReason.REFUSED, scene.view_layers))
    )


def colors(count: int, palette: Palette = Palette.SPECTRUM, *, saturation: float = SATURATION, value: float = VALUE) -> tuple[tuple[float, float, float], ...]:
    """Returns scene-linear palette colors in list order, a published palette cycled and the spectrum spacing hues evenly on the color wheel."""
    encoded = (
        tuple(colorsys.hsv_to_rgb(index / count, saturation, value) for index in range(count))
        if palette is Palette.SPECTRUM
        else tuple(map(tuple, numpy.resize(numpy.frombuffer(bytes.fromhex(palette.value), numpy.uint8).reshape(-1, 3), (count, 3)) / 255))
    )
    return tuple((red, green, blue) for red, green, blue in (mathutils.Color(rgb).from_srgb_to_scene_linear()[:] for rgb in encoded))


# --- [COMMANDS]


def seeded_extent(_properties: CollectionState, event: bpy.types.Event, _identity: Identity) -> dict[str, Value]:
    """Seeds the restriction extent from held modifiers, Ctrl to isolate and Shift to include children."""
    return {"extent": (Extent.ISOLATE if event.ctrl else Extent.CHILDREN if event.shift else Extent.ONE).name}


@Operator.of(CollectionState, options=frozenset({"INTERNAL", "UNDO"}), seed=Some(seeded_extent))
def collection_state(call: Call[CollectionState]) -> Outcome[Answer]:
    """Set collection restriction, Ctrl to isolate, Shift to include children."""
    held = call.properties
    return (
        rooted(bpy.types.Scene, call.context)
        .bind(lambda scene: applied_restriction(scene, layer=held.layer, collection=held.collection, flag=RESTRICTIONS[held.flag], value=held.value, extent=Extent[held.extent]))
        .map(lambda count: Done(notes=(("INFO", f"Wrote {count} collection flags"),)) if count else Unchanged(reason="Collection flags hold requested value"))
    )


@Operator.of(Clipboard, options=frozenset())
def view_layer_copy(call: Call[Clipboard]) -> Outcome[Answer]:
    """Copy active view layer settings or its collection states."""
    part = Part[call.properties.part]
    return combined(
        lambda view_layer, window_manager: view_layer.copied(window_manager),
        rooted(bpy.types.ViewLayer, call.context).bind(lambda layer: Snapshot.capture(layer if part is Part.LAYER else layer.layer_collection, owned=call.identity.owns)),
        rooted(bpy.types.WindowManager, call.context),
    ).map(lambda _: Done())


@Operator.of(Clipboard)
def view_layer_paste(call: Call[Clipboard]) -> Outcome[Answer]:
    """Paste copied view layer settings or collection states into the view layers the scope reaches."""

    def reached(scene: bpy.types.Scene, active: bpy.types.ViewLayer) -> tuple[bpy.types.ViewLayer, ...]:
        match PasteScope[call.properties.scope]:
            case PasteScope.ACTIVE:
                return (active,)
            case PasteScope.USED:
                return used(scene)
            case PasteScope.ALL:
                return tuple(scene.view_layers)

    return joined(
        lambda window_manager, scene, view_layer: Snapshot.pasted(window_manager, tuple(owner for layer in reached(scene, view_layer) for owner in (layer, layer.layer_collection))),
        rooted(bpy.types.WindowManager, call.context),
        rooted(bpy.types.Scene, call.context),
        rooted(bpy.types.ViewLayer, call.context),
    ).bind(lambda outcomes: answered(Applied.join(outcomes), "View layers match clipboard"))


@Operator.of(Empty)
def view_layer_solo(call: Call[Empty]) -> Outcome[Answer]:
    """Render active view layer alone."""
    return rooted(bpy.types.ViewLayer, call.context).map(lambda layer: Done() if soloed(layer) else Unchanged(reason=f"{layer.name} renders alone"))


@Operator.of(Renaming)
def view_layer_rename(call: Call[Renaming]) -> Outcome[Answer]:
    """Name view layers by list position and base name."""

    def renamed(grammar: OutputName, scene: bpy.types.Scene) -> Outcome[int]:
        layers = tuple(scene.view_layers)
        occupied = {layer.name: index for index, layer in enumerate(layers)}

        def stepped(names: tuple[str, ...]) -> Outcome[int]:
            graph: networkx.DiGraph[int, dict[str, object], dict[str, object]] = networkx.DiGraph()
            graph.add_nodes_from(range(len(layers)))
            graph.add_edges_from((holder, index) for index, name in enumerate(names) if (holder := occupied.get(name, index)) != index)
            groups = tuple(networkx.strongly_connected_components(graph))
            steps = (
                step
                for group in networkx.topological_sort(networkx.condensation(graph, groups))
                for first in (min(groups[group]),)
                for order in (tuple(networkx.dfs_preorder_nodes(graph.subgraph(groups[group]), first)),)
                for step in (*(((first, "." if layers[first].name.startswith("_") else "_", False),) if len(order) > 1 else ()), *((index, names[index], True) for index in (*order[1:], first)))
            )
            return reduce(lambda done, step: done.bind(lambda count: written(layers[step[0]], ("name",), step[1]).map(lambda prior: count + (step[2] and prior.is_some()))), steps, Ok(0))

        return accumulated(
            grammar.compose(
                Fields(
                    texts={TextKey.LAYER: grammar.parse(layer.name).to_option().bind(lambda fields: option.of_optional(fields.texts.get(TextKey.LAYER))).default_value(layer.name)},
                    numbers={NumberKey.ORDER: index + 1},
                )
            )
            for index, layer in enumerate(layers)
        ).bind(stepped)

    scenes: Outcome[tuple[bpy.types.Scene, ...]]
    match RenameScope[call.properties.scope]:
        case RenameScope.SCENE:
            scenes = rooted(bpy.types.Scene, call.context).map(lambda scene: (scene,))
        case RenameScope.FILE:
            scenes = rooted(bpy.types.BlendData, call.context).map(lambda data: tuple(data.scenes))

    return (
        joined(lambda output_name, found: accumulated(renamed(output_name, scene) for scene in found), OutputName.of(call.properties.template), scenes)
        .map(sum)
        .map(lambda count: Done(notes=(("INFO", f"Renamed {count} view layers"),)) if count else Unchanged(reason="View layers hold their composed names"))
    )


@Operator.of(Tinting)
def view_layer_tint(call: Call[Tinting]) -> Outcome[Answer]:
    """Set view layer tags from palette in list order."""
    held = call.properties
    return joined(
        lambda scene, bound: accumulated(
            written(bound.struct(layer), ("color",), color)
            for layer, color in zip(scene.view_layers, colors(len(scene.view_layers), Palette[held.palette], saturation=held.saturation, value=held.value))
        ).map(lambda priors: Done() if any(prior.is_some() for prior in priors) else Unchanged(reason=f"View layers of {scene.name} hold palette tags")),
        rooted(bpy.types.Scene, call.context),
        LAYER_TAG.bound(call.identity),
    )


@Operator.of(Splitting)
def view_layer_split(call: Call[Splitting]) -> Outcome[Answer]:
    """Add a view layer per top-level collection no layer isolates, the others under the chosen flag, removing every added layer on fault."""
    flag = RESTRICTIONS[call.properties.others]

    def split(scene: bpy.types.Scene) -> Outcome[Answer]:
        isolated = frozenset(
            only.collection
            for layer in scene.view_layers
            for active in (tuple(child for child in layer.layer_collection.children if flag.read(child) is False),)
            if len(active) == 1
            for only in active
        )
        with ExitStack() as rollback:

            def made(collection: bpy.types.Collection) -> Outcome[str]:
                layer = scene.view_layers.new(collection.name)
                rollback.callback(scene.view_layers.remove, layer)
                return applied_restriction(scene, layer=layer.name, collection=collection.session_uid, flag=flag, value=False, extent=Extent.ISOLATE).map(lambda _: layer.name)

            added = retained(accumulated(map(made, tuple(collection for collection in scene.collection.children if collection not in isolated))), rollback)
        return added.map(lambda names: Done(notes=tuple(("INFO", f"Added {name}") for name in names)) if names else Unchanged(reason="Each top-level collection has a layer isolating it"))

    return rooted(bpy.types.Scene, call.context).bind(split)


@Operator.of(Overriding)
def view_layer_override(call: Call[Overriding]) -> Outcome[Answer]:
    """Toggle a setup material override on the active layer, the data setup writing the layer's data role with it."""

    def overridden(layer: bpy.types.ViewLayer) -> Outcome[None]:
        setup: Utility | Clay = Setup[call.properties.setup].value
        identity = call.identity

        def toggled(held: bpy.types.Material) -> Outcome[None]:
            on = layer.material_override != held
            layer.material_override = held if on else None
            match setup:
                case Utility():
                    return LAYER_TAG.read(identity, layer).bind(lambda group: written(group, ("role",), (Role.DATA if on else Role.BEAUTY).name)).map(lambda _: None)
                case Clay():
                    return Ok(None)

        return material(setup, identity).bind(toggled)

    return rooted(bpy.types.ViewLayer, call.context).bind(overridden).map(lambda _: Done())


# --- [COMPOSITION] ----------------------------------------------------------------------


def restriction_rows(identity: Identity) -> Outcome[tuple[RowContent, ...]]:
    """Builds the restriction grid, each cell pressing the restriction command of its layer and collection."""

    def toggled(line: bpy.types.UILayout, layer: str, cell: bpy.types.LayerCollection, collection: bpy.types.Collection) -> Outcome[None]:
        line.active = cell.is_visible
        return accumulated(
            operator_button(
                line,
                identity,
                Placement(collection_state, {"layer": layer, "collection": collection.session_uid, "flag": member.prop.identifier, "value": not on}),
                {"text": "", "icon": member.prop.icon, "depress": on},
            )
            for member in RESTRICTIONS.values()
            for on in (bool(member.read(cell)),)
        ).map(lambda _: None)

    return Ok((TreeTable(tree=collection_grid, cell=toggled, marks=(Property(target=Member(root=bpy.types.Collection, path=("hide_render",)), keywords={"text": "", "icon_only": True}),)),))


LAYER_TAG: Final = Attachment(key="layer", form=LayerTag, owner=bpy.types.ViewLayer)
LAYERS: Final = Section(
    key="layers",
    title=Some("View Layers"),
    rows=(
        Layout(
            rows=(
                ItemList(
                    key="layers",
                    collection=Member(root=bpy.types.Scene, path=("view_layers",)),
                    active=Some(Member(root=bpy.types.Window, path=("view_layer",))),
                    attachment=Some(LAYER_TAG),
                    cells=(Property(target=Member(root=bpy.types.ViewLayer, path=("use",)), keywords={"text": ""}),),
                    move=Some(moved_layer),
                ),
            ),
            prerequisites=(LAYER_TAG,),
        ),
        lambda layout, _holder, _context: layout.separator(type="LINE"),
        Layout(
            rows=(
                *(OperatorButton(target=command) for command in (view_layer_solo, view_layer_rename, view_layer_tint, view_layer_split)),
                *(
                    OperatorButton(target=command, function=FUNCTIONS["operator_enum"], keywords={"property": member})
                    for command, member in ((view_layer_override, "setup"), (view_layer_copy, "part"), (view_layer_paste, "scope"))
                ),
            ),
            container=Some(lambda layout: layout.grid_flow(row_major=True, even_columns=True)),
        ),
    ),
)
OVERRIDES: Final = Section(
    key="layer_overrides",
    rows=(
        SettingsTable(
            scope=ViewLayers(),
            settings=(
                ("use",),
                ("material_override",),
                ("world_override",),
                ("samples",),
                *(
                    (prop.identifier,)
                    for prop in bpy.types.ViewLayer.bl_rna.properties
                    if isinstance(prop, bpy.types.BoolProperty) and not prop.is_readonly and prop.identifier.startswith("use_") and not prop.identifier.startswith("use_pass_")
                ),
                ("cycles", "use_denoising"),
            ),
        ),
        SettingsTable(scope=Scenes(), settings=(("cycles", "samples"),)),
    ),
)
COLLECTIONS: Final = Section(key="collection_states", title=Some("Collections"), rows=(Layout(builder=Some(restriction_rows), prerequisites=(collection_state,)),))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "COLLECTIONS",
    "LAYERS",
    "LAYER_TAG",
    "OVERRIDES",
    "Clipboard",
    "CollectionState",
    "LayerTag",
    "Overriding",
    "Palette",
    "Renaming",
    "Role",
    "Splitting",
    "Tinting",
    "collection_state",
    "colors",
    "view_layer_copy",
    "view_layer_override",
    "view_layer_paste",
    "view_layer_rename",
    "view_layer_solo",
    "view_layer_split",
    "view_layer_tint",
]
