"""View layer commands, material presets and settings panels."""

from enum import auto, Enum
from functools import partial
from itertools import count
from typing import Annotated, Final

import bpy
from expression import Ok, Some

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Empty, Operator
from rasm.addons.commands.results import Answer, answered, Done, Unchanged
from rasm.datablocks.ids.scopes import Scenes, ViewLayers
from rasm.datablocks.rna.enums import enum_choices
from rasm.datablocks.rna.paths import rooted
from rasm.datablocks.rna.writes import written
from rasm.datablocks.snapshots.assignments import Applied
from rasm.datablocks.snapshots.records import Snapshot
from rasm.editors.layout.buttons import OperatorButton
from rasm.editors.layout.controls import Property
from rasm.editors.layout.lists.items import ItemList
from rasm.editors.layout.members import Member
from rasm.editors.layout.rows import FUNCTIONS, Layout
from rasm.editors.layout.sections import Section
from rasm.editors.layout.tables import SettingsTable
from rasm.materials.shading.presets import Clay, material, Utility
from rasm.records.faults import accumulated, combined, joined, Outcome
from rasm.render_jobs.outputs import Fields, NumberKey, OutputName, TextKey
from rasm.render_outputs.view_layers.collections import view_layer_split
from rasm.render_outputs.view_layers.selection import soloed, used
from rasm.render_outputs.view_layers.tags import colors, LAYER_TAG, moved_layer, Palette, Role, SATURATION, toggled_override, VALUE

# --- [TYPES] ---------------------------------------------------------------------------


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


# --- [MODELS] --------------------------------------------------------------------------


class Renaming(bpy.types.PropertyGroup):
    """Rename of every layer by its list position."""

    template: Annotated[str, bpy.props.StringProperty(name="Names", description="Layer name grammar holding {order:<width>} and {layer}", default="{order:2}_{layer}")]
    scope: Annotated[str, bpy.props.EnumProperty(name="Scenes", description="Scenes rename reaches", items=enum_choices(RenameScope))]


class Tinting(bpy.types.PropertyGroup):
    """Tag colors written from a palette."""

    palette: Annotated[str, bpy.props.EnumProperty(name="Palette", description="Palette tags take in list order", items=enum_choices(Palette))]
    saturation: Annotated[float, bpy.props.FloatProperty(name="Saturation", description="Saturation of every spectrum hue", subtype="FACTOR", min=0.0, max=1.0, default=SATURATION)]
    value: Annotated[float, bpy.props.FloatProperty(name="Value", description="Brightness of every spectrum hue", subtype="FACTOR", min=0.0, max=1.0, default=VALUE)]


class Overriding(bpy.types.PropertyGroup):
    """Setup material override toggled on the active layer."""

    setup: Annotated[str, bpy.props.EnumProperty(name="Setup", description="Owned surface setup the override applies", items=enum_choices(Setup))]


class Clipboard(bpy.types.PropertyGroup):
    """Settings copied off the active layer and the layers a paste reaches."""

    part: Annotated[str, bpy.props.EnumProperty(name="Part", description="View layer settings or collection states the copy takes", items=enum_choices(Part))]
    scope: Annotated[str, bpy.props.EnumProperty(name="Layers", description="View layers the paste writes", items=enum_choices(PasteScope))]


# --- [OPERATIONS] -----------------------------------------------------------------------
# --- [COMMANDS]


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

    def planned(grammar: OutputName, scene: bpy.types.Scene) -> Outcome[tuple[tuple[bpy.types.ViewLayer, str], ...]]:
        return accumulated(
            grammar.compose(
                Fields(
                    texts={TextKey.LAYER: grammar.parse(layer.name).to_option().map(lambda fields: fields.texts.get(TextKey.LAYER, layer.name)).default_value(layer.name)},
                    numbers={NumberKey.ORDER: index},
                )
            ).map(lambda name: (layer, name))
            for index, layer in enumerate(scene.view_layers, 1)
        )

    def renamed(plan: tuple[tuple[tuple[bpy.types.ViewLayer, str], ...], ...]) -> Outcome[int]:
        changes = tuple((layer, name) for rows in plan for layer, name in rows if name != layer.name)
        occupied = {name for rows in plan for layer, target in rows for name in (layer.name, target)}
        temporary = (label for number in count() if (label := f"_{number}_") not in occupied)
        return (
            accumulated(written(layer, ("name",), spare) for (layer, _), spare in zip(changes, temporary))
            .bind(lambda _: accumulated(written(layer, ("name",), target) for layer, target in changes))
            .map(lambda priors: sum(prior.is_some() for prior in priors))
        )

    scenes: Outcome[tuple[bpy.types.Scene, ...]]
    match RenameScope[call.properties.scope]:
        case RenameScope.SCENE:
            scenes = rooted(bpy.types.Scene, call.context).map(lambda scene: (scene,))
        case RenameScope.FILE:
            scenes = rooted(bpy.types.BlendData, call.context).map(lambda data: tuple(data.scenes))

    return (
        joined(lambda output_name, found: accumulated(planned(output_name, scene) for scene in found), OutputName.of(call.properties.template), scenes)
        .bind(renamed)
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


@Operator.of(Overriding)
def view_layer_override(call: Call[Overriding]) -> Outcome[Answer]:
    """Toggle a setup material override on the active layer, the data setup writing the layer's data role with it."""

    def overridden(layer: bpy.types.ViewLayer) -> Outcome[None]:
        setup: Utility | Clay = Setup[call.properties.setup].value
        identity = call.identity

        def assigned_role(*, enabled: bool) -> Outcome[None]:
            match setup:
                case Utility():
                    return LAYER_TAG.read(identity, layer).bind(lambda group: written(group, ("role",), (Role.DATA if enabled else Role.BEAUTY).name)).map(lambda _: None)
                case Clay():
                    return Ok(None)

        return material(setup, identity).bind(partial(toggled_override, layer)).bind(lambda enabled: assigned_role(enabled=enabled))

    return rooted(bpy.types.ViewLayer, call.context).bind(overridden).map(lambda _: Done())


# --- [COMPOSITION] ----------------------------------------------------------------------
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


# --- [EXPORTS] -------------------------------------------------------------------------

__all__ = [
    "LAYERS",
    "OVERRIDES",
    "Clipboard",
    "Overriding",
    "Part",
    "PasteScope",
    "RenameScope",
    "Renaming",
    "Setup",
    "Tinting",
    "view_layer_copy",
    "view_layer_override",
    "view_layer_paste",
    "view_layer_rename",
    "view_layer_solo",
    "view_layer_tint",
]
