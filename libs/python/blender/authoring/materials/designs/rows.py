"""The active material's design as rows of a panel, and the menus that add its stages in the node editor."""

from collections.abc import Callable
from functools import partial
from typing import Final, TYPE_CHECKING

from bl_ui.node_add_menu import NodeMenu
from bl_ui.space_node import NODE_MT_add, NODE_MT_swap
import bpy
from expression import Ok, Some
from expression.collections import seq
import msgspec

from rasm.addons.commands.operators import Command
from rasm.addons.commands.placements import Placement
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import acquired_rows, Acquisitions, Declaration
from rasm.datablocks.operators import OperatorValue
from rasm.datablocks.rna.structs import BpyStruct
from rasm.editors.elements.menus import Append, Menu, Submenus
from rasm.editors.elements.panels import EditorRegion, Panel
from rasm.editors.layout.buttons import operator_button
from rasm.editors.layout.rows import RowDraw
from rasm.editors.layout.sections import Section
from rasm.materials.designs.baking import active_design, bake_material_design, export_material_atlas, export_material_textures, import_material_atlas, LIBRARY, MaterialDesign, receiving_maps
from rasm.materials.designs.files import edit_material_design, open_material_design, save_material_design
from rasm.materials.designs.nodes import ControlSocket, draw_stage, OutputNode, StageNode
from rasm.materials.designs.stages import add_design_stage, follow_design_field, measure_design_relief, move_design_stage, release_design_control, remove_design_stage
from rasm.materials.designs.trees import design_classes, DesignTree
from rasm.records.faults import Outcome
from rasm.records.names import label
from rasm.textures.materials.listing import Listing, packaged_listing, Stage

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class DesignRows(msgspec.Struct, frozen=True):
    """Design of the active material: its stages and fields, how it bakes, and what it is saved as."""

    listing: Callable[[], Outcome[Listing]] = packaged_listing

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Property each material keeps its design under."""
        return (MaterialDesign.attachment,)

    def acquisitions(self, identity: Identity, /) -> Acquisitions:
        """Registers the design tree with its nodes and menus, and every command the rows press."""
        commands = (
            add_design_stage,
            move_design_stage,
            remove_design_stage,
            measure_design_relief,
            follow_design_field,
            release_design_control,
            open_material_design,
            save_material_design,
            edit_material_design,
            bake_material_design,
            export_material_textures,
            export_material_atlas,
            import_material_atlas,
        )
        return (*design_classes(identity, self.listing), *acquired_rows((LIBRARY, *commands, *_menus(identity, self.listing))))

    @staticmethod
    def drawn(identity: Identity, /) -> Outcome[RowDraw]:
        """Binds the rows to the extension that owns the designs."""
        return Ok(partial(_drawn, identity))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [PANEL]


def _drawn(identity: Identity, layout: bpy.types.UILayout, _holder: BpyStruct, context: bpy.types.Context, /) -> None:
    def press(under: bpy.types.UILayout, command: Command, title: str = "", /, icon: "rna_enums.IconItems | None" = None, **values: OperatorValue) -> None:
        identity.telemetry.faulted(operator_button(under, identity, Placement(command, values), {"text": title, "icon": icon or command.icon.default_value("NONE")}))

    def connect(node: StageNode, row: bpy.types.UILayout, socket: ControlSocket, /) -> None:
        if socket.is_linked:
            press(row, release_design_control, node=node.name, control=socket.identifier)
        press(row, follow_design_field, node=node.name, control=socket.identifier)

    def stage(node: StageNode, place: tuple[int, int] | None, /, *, measured: bool) -> None:
        header, body = layout.panel(f"{node.id_data.name if node.id_data is not None else ''}.{node.name}", default_closed=True)
        header.label(text=": ".join(filter(None, (node.label, label(node.stage)))), translate=False, icon="MOD_DISPLACE" if measured else "NONE")
        if place is not None:
            at, count = place
            seq.iter(lambda step: press(header, move_design_stage, "", step[1], node=node.name, direction=step[0]))(
                step for step, shown in (((-1, "TRIA_UP"), at > 0), ((1, "TRIA_DOWN"), at + 1 < count)) if shown
            )
        press(header, remove_design_stage, node=node.name)
        if body is not None:
            if place is not None:
                actions = body.row(align=True)
                press(actions, add_design_stage, "Add After", after=node.name)
                press(actions, measure_design_relief, "Measure Relief Here", node=node.name)
            draw_stage(body, context, node, partial(connect, node))

    def shown(tree: DesignTree, design: MaterialDesign, /) -> None:
        relief = next((link.from_node for link in tree.links if isinstance(link.to_node, OutputNode) and link.to_socket is not None and link.to_socket.identifier == "relief"), None)
        for run in tree.chains:
            for at, node in enumerate(run):
                stage(node, (at, len(run)), measured=node == relief)
        fields = tuple(node for node in tree.nodes if isinstance(node, StageNode) and node.is_field)
        if fields:
            layout.label(text="Fields")
            for node in fields:
                stage(node, None, measured=False)
        _bake_settings(layout, context, design)
        row = layout.row(align=True)
        press(row, bake_material_design, "Draft", draft=True)
        press(row, bake_material_design, "Bake")
        press(row, bake_material_design, "Next Sample", advance=True)
        seq.iter(lambda pair: press(layout, *pair))(((save_material_design, "Save Design"), (export_material_textures, "Export Texture Set"), (export_material_atlas, "Export Baked Planes")))

    match active_design(identity, context):
        case Ok((_, design)):
            layout.template_ID(design, "tree", text="Design")
            row = layout.row(align=True)
            press(row, add_design_stage, "Add Stage")
            press(row, open_material_design, "Open")
            if (tree := design.design_tree) is not None:
                press(row, edit_material_design, "Edit Nodes")
                shown(tree, design)
        case _:
            press(layout, add_design_stage, "Add Stage")
            press(layout, open_material_design, "Open Design")
    press(layout, import_material_atlas, "Import Baked Planes")
    seq.iter(lambda fault: layout.label_multiline(text=fault.message))(packaged_listing().swap().default_value(()))


def _bake_settings(layout: bpy.types.UILayout, context: bpy.types.Context, design: MaterialDesign, /) -> None:
    header, body = layout.panel("material_design_bake", default_closed=True)
    header.label(text="Bake")
    if body is not None:
        body.use_property_split = True
        receiving_maps(body, context, design)
        seq.iter(partial(body.prop, design))(("space", "origin", "rotation", "columns", "rows", "pitch", "margin", "use_adaptive_subdivision", "use_surroundings"))
        reach = body.column()
        reach.active = design.use_surroundings
        reach.prop(design, "surroundings")


# --- [MENUS]


def _menus(identity: Identity, listing: Callable[[], Outcome[Listing]], /) -> tuple[Append | Menu, ...]:
    """Lists every stage and field under its role in the menus that add a node and swap one for another."""
    tree, kind = identity.name(bpy.types.NodeTree, "material_design"), identity.name(bpy.types.Node, "design_stage")
    output = identity.name(bpy.types.Node, "design_output")

    def entry(menu: type[NodeMenu], stage: Stage, /) -> RowDraw:
        def placed(layout: bpy.types.UILayout, title: str, settings: dict[str, str], /) -> None:
            operator = menu.node_operator(layout, kind, label=title, translate=False)
            for name, value in settings.items():
                setting = operator.settings.add()
                setting.name, setting.value = name, repr(value)

        def drawn(layout: bpy.types.UILayout, _holder: BpyStruct, context: bpy.types.Context) -> None:
            title = label(stage.name)
            placed(layout, title, {"stage": stage.name})
            if getattr(context, "is_menu_search", False):
                seq.iter(lambda name: placed(layout, f"{title} \N{BLACK RIGHT-POINTING SMALL TRIANGLE} {label(name)}", {"stage": stage.name, "base": name}))(stage.bases)

        return drawn

    def listed(key: str, menu: type[NodeMenu], /) -> tuple[Append, Menu]:
        stages = sorted(listing().map(lambda held: tuple(held.stages.values())).default_value(()), key=lambda stage: (stage.role, stage.name))
        held = Menu(
            key=key, description="Stages and fields of a material design", title=Some("Material"), body=Submenus(entries=tuple((stage.role.value, entry(menu, stage)) for stage in stages), search=True)
        )

        def shown(layout: bpy.types.UILayout, _holder: BpyStruct, context: bpy.types.Context) -> None:
            space = context.space_data
            if isinstance(space, bpy.types.SpaceNodeEditor) and space.tree_type == tree:
                layout.menu(identity.name(bpy.types.Menu, key))
                menu.node_operator(layout, output)

        return Append(target=menu, rows=(shown,)), held

    return tuple(item for pair in (listed("add_design_node", NODE_MT_add), listed("swap_design_node", NODE_MT_swap)) for item in pair)


# --- [COMPOSITION] ----------------------------------------------------------------------

MATERIAL_PANEL: Final = Panel(section=Section(key="material_design", title=Some("Design"), rows=(DesignRows(),), opened=True), at=EditorRegion(space="PROPERTIES", region="WINDOW", context="material"))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MATERIAL_PANEL", "DesignRows"]
