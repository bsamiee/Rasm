"""View layer commands, material presets and settings panels."""

from enum import auto, Enum
from functools import partial
from itertools import count
from typing import Annotated, Final

import bpy
from expression import Ok, Some
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.datablocks.ids.scopes import Scenes, ViewLayers
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.writes import WriteReport, written
from rasm.datablocks.snapshots.records import Snapshot
from rasm.editors.layout.buttons import OperatorButton
from rasm.editors.layout.controls import Property
from rasm.editors.layout.lists.items import ItemList
from rasm.editors.layout.members import Member
from rasm.editors.layout.rows import FUNCTIONS, Layout
from rasm.editors.layout.sections import Section
from rasm.editors.layout.tables import SettingsTable
from rasm.materials.overrides import Clay, material, Utility
from rasm.records.faults import accumulated, combined, Outcome
from rasm.render_jobs.outputs import Fields, NumberKey, OutputName, TextKey
from rasm.render_outputs.view_layers.collections import view_layer_split
from rasm.render_outputs.view_layers.selection import soloed, used
from rasm.render_outputs.view_layers.tags import colors, LAYER_TAG, moved_layer, Palette, Role, SATURATION, toggled_override, VALUE

# --- [TYPES] ----------------------------------------------------------------------------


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


class Renaming(bpy.types.PropertyGroup):
    """Rename of every layer by its list position."""

    template: Annotated[str, bpy.props.StringProperty(name="Names", description="Layer name grammar holding {order:<width>} and {layer}", default="{order:2}_{layer}")]
    scope: Annotated[str, bpy.props.EnumProperty(name="Scenes", description="Scenes rename reaches", items=enum_items(RenameScope))]


class Tinting(bpy.types.PropertyGroup):
    """Tag colors written from a palette."""

    palette: Annotated[str, bpy.props.EnumProperty(name="Palette", description="Palette tags take in list order", items=enum_items(Palette))]
    saturation: Annotated[float, bpy.props.FloatProperty(name="Saturation", description="Saturation of every spectrum hue", subtype="FACTOR", min=0.0, max=1.0, default=SATURATION)]
    value: Annotated[float, bpy.props.FloatProperty(name="Value", description="Brightness of every spectrum hue", subtype="FACTOR", min=0.0, max=1.0, default=VALUE)]


class Overriding(bpy.types.PropertyGroup):
    """Setup material override toggled on the active layer."""

    setup: Annotated[str, bpy.props.EnumProperty(name="Setup", description="Owned surface setup the override applies", items=enum_items(Setup))]


class Clipboard(bpy.types.PropertyGroup):
    """Settings copied off the active layer and the layers a paste reaches."""

    part: Annotated[str, bpy.props.EnumProperty(name="Part", description="View layer settings or collection states the copy takes", items=enum_items(Part))]
    scope: Annotated[str, bpy.props.EnumProperty(name="Layers", description="View layers the paste writes", items=enum_items(PasteScope))]


# --- [OPERATIONS] -----------------------------------------------------------------------


@Operator.of(Clipboard, options=frozenset())
def view_layer_copy(call: Call[Clipboard]) -> Outcome[OperatorResult]:
    """Copy active view layer settings or its collection states."""
    part = Part[call.properties.part]
    return (
        combined(
            context_member(call.context, bpy.types.ViewLayer).bind(lambda layer: Snapshot.capture(layer if part is Part.LAYER else layer.layer_collection, owned=call.addon.owns)),
            context_member(call.context, bpy.types.WindowManager),
        )
        .map(lambda view_layer, window_manager: view_layer.copied(window_manager))
        .map(lambda _: Finished())
    )


@Operator.of(Clipboard)
def view_layer_paste(call: Call[Clipboard]) -> Outcome[OperatorResult]:
    """Paste copied view layer settings or collection states into the view layers the scope reaches."""

    def reached(scene: bpy.types.Scene, active: bpy.types.ViewLayer) -> tuple[bpy.types.ViewLayer, ...]:
        match PasteScope[call.properties.scope]:
            case PasteScope.ACTIVE:
                return (active,)
            case PasteScope.USED:
                return used(scene)
            case PasteScope.ALL:
                return tuple(scene.view_layers)

    return (
        combined(context_member(call.context, bpy.types.WindowManager), context_member(call.context, bpy.types.Scene), context_member(call.context, bpy.types.ViewLayer))
        .bind(lambda window_manager, scene, view_layer: Snapshot.pasted(window_manager, tuple(owner for layer in reached(scene, view_layer) for owner in (layer, layer.layer_collection))))
        .bind(lambda outcomes: Finished.of(WriteReport.join(outcomes), unchanged="View layers match clipboard"))
    )


@Operator.of()
def view_layer_solo(call: Call) -> Outcome[OperatorResult]:
    """Render active view layer alone."""
    return context_member(call.context, bpy.types.ViewLayer).map(lambda layer: Finished() if soloed(layer) else Cancelled(reason=f"{layer.name} renders alone"))


@Operator.of(Renaming)
def view_layer_rename(call: Call[Renaming]) -> Outcome[OperatorResult]:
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
            scenes = context_member(call.context, bpy.types.Scene).map(lambda scene: (scene,))
        case RenameScope.FILE:
            scenes = context_member(call.context, bpy.types.BlendData).map(lambda data: tuple(data.scenes))

    return (
        combined(OutputName.of(call.properties.template), scenes)
        .bind(lambda output_name, found: accumulated(planned(output_name, scene) for scene in found))
        .bind(renamed)
        .map(lambda count: Finished(reports=(("INFO", f"Renamed {count} view layers"),)) if count else Cancelled(reason="View layers hold their composed names"))
    )


@Operator.of(Tinting)
def view_layer_tint(call: Call[Tinting]) -> Outcome[OperatorResult]:
    """Set view layer tags from palette in list order."""
    held = call.properties
    return combined(context_member(call.context, bpy.types.Scene), LAYER_TAG.bound(call.addon)).bind(
        lambda scene, bound: accumulated(
            written(bound.struct(layer), ("color",), color)
            for layer, color in zip(scene.view_layers, colors(len(scene.view_layers), Palette[held.palette], saturation=held.saturation, value=held.value))
        ).map(lambda priors: Finished() if any(prior.is_some() for prior in priors) else Cancelled(reason=f"View layers of {scene.name} hold palette tags"))
    )


@Operator.of(Overriding)
def view_layer_override(call: Call[Overriding]) -> Outcome[OperatorResult]:
    """Toggle a setup material override on the active layer, the data setup writing the layer's data role with it."""

    def overridden(layer: bpy.types.ViewLayer) -> Outcome[None]:
        setup: Utility | Clay = Setup[call.properties.setup].value
        addon = call.addon

        def assigned_role(*, enabled: bool) -> Outcome[None]:
            match setup:
                case Utility():
                    return LAYER_TAG.read(addon, layer).bind(lambda group: written(group, ("role",), (Role.DATA if enabled else Role.BEAUTY).name)).map(lambda _: None)
                case Clay():
                    return Ok(None)

        return material(setup, addon).bind(partial(toggled_override, layer)).bind(lambda enabled: assigned_role(enabled=enabled))

    return context_member(call.context, bpy.types.ViewLayer).bind(overridden).map(lambda _: Finished())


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

# --- [EXPORTS] --------------------------------------------------------------------------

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
