"""The active material's design as rows of a panel, the menus that add its steps in the node editor, and design files opened and saved."""

from collections.abc import Callable
from functools import partial
from typing import Final, TYPE_CHECKING

from bl_ui.node_add_menu import NodeMenu
from bl_ui.space_node import NODE_MT_add, NODE_MT_swap
import bpy
from expression import Ok, option
from expression.collections import seq
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.keymaps import Keymap
from rasm.addons.layout.buttons import Button
from rasm.addons.menus import Append, Menu
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.files import OpenFiles, SaveFile
from rasm.addons.operators.operator import Call, Draw, Operator, OperatorType
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.registration.declarations import Declarations
from rasm.addons.screens.areas import AreaQuery
from rasm.addons.screens.node_editor import NodeEditor
from rasm.datablocks.operators import OperatorValue
from rasm.datablocks.rna.conditions import ACTIVE_OBJECT
from rasm.datablocks.rna.structs import BpyStruct
from rasm.materials.designs.baking import bake_material_design, bake_shader_nodes, export_material_atlas, export_material_textures, import_material_atlas, receiving_maps
from rasm.materials.designs.definitions import Offered, shared_definitions
from rasm.materials.designs.live import LIVE, live_updates
from rasm.materials.designs.materials import MaterialDesign
from rasm.materials.designs.nodes import draw_stage, GroupNode, InputSocket, OutputNode, StageNode, TREE
from rasm.materials.designs.stages import (
    add_design_stage,
    enter_design_group,
    follow_design_field,
    lay_material_design,
    measure_design_relief,
    move_design_stage,
    paint_design_picture,
    release_design_control,
    remove_design_stage,
    show_design_control,
    vary_material_design,
)
from rasm.materials.designs.trees import DesignTree
from rasm.materials.designs.work import finish_material_work, LIBRARY, stop_material_work, WORK
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.names import label
from rasm.textures.materials.designs import Design
from rasm.textures.materials.listing import Listing, packaged_listing, Stage

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums


# --- [TYPES] ----------------------------------------------------------------------------


class DesignRows(msgspec.Struct, frozen=True):
    """Design of the active material: its stages and fields, how it bakes, and what it is saved as."""

    listing: Callable[[], Outcome[Listing]] = packaged_listing

    def declarations(self, addon: Addon, /) -> Declarations:
        """Registers the classes designs are saved with, the menus that add nodes, and every command the rows press."""
        commands = (
            add_design_stage,
            lay_material_design,
            vary_material_design,
            move_design_stage,
            remove_design_stage,
            measure_design_relief,
            follow_design_field,
            release_design_control,
            show_design_control,
            paint_design_picture,
            open_material_design,
            save_material_design,
            edit_material_design,
            bake_material_design,
            bake_shader_nodes,
            export_material_textures,
            export_material_atlas,
            import_material_atlas,
            finish_material_work,
            stop_material_work,
        )
        return (shared_definitions(self.listing), LIBRARY, WORK, *commands, Keymap("Node Editor", (({"type": "TAB"}, enter_design_group),)), *live_updates(addon), *_menus(addon, self.listing))

    @staticmethod
    def drawn(_addon: Addon, /) -> Outcome[Draw[BpyStruct]]:
        """Reads the design of the material the panel shows at each redraw."""
        return Ok(_drawn)


# --- [VALUES] ---------------------------------------------------------------------------

_SUFFIX: Final = ".json"

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [PANEL]


def _drawn(layout: bpy.types.UILayout, context: bpy.types.Context, _holder: BpyStruct, addon: Addon, /) -> None:
    def press(under: bpy.types.UILayout, command: OperatorType, title: str = "", /, icon: "rna_enums.IconItems | None" = None, **values: OperatorValue) -> None:
        Button(OperatorCall(command, values), text=title, icon=icon).draw(under, context, addon)

    def connect(node: StageNode | GroupNode, row: bpy.types.UILayout, path: str, /) -> None:
        if isinstance(node, StageNode) and path in node.pictures:
            press(row, paint_design_picture, "Paint", node=node.name, control=path)
            return
        socket = next((held for held in node.inputs if held.identifier == path), None)
        if socket is not None and (socket.is_linked or isinstance(node, StageNode)):
            press(row, release_design_control, node=node.name, control=path)
        elif isinstance(node, StageNode):
            press(row, show_design_control, node=node.name, control=path)
        press(row, follow_design_field, node=node.name, control=path)

    def step(node: StageNode | GroupNode, place: tuple[int, int] | None, /, *, measured: bool) -> None:
        header, body = layout.panel(f"{node.id_data.name if node.id_data is not None else ''}.{node.name}", default_closed=isinstance(node, StageNode))
        icon = "MOD_DISPLACE" if measured else "NODETREE" if isinstance(node, GroupNode) else "NONE"
        header.label(text=": ".join(filter(None, (node.label, node.draw_label()))), translate=False, icon=icon)
        if place is not None:
            at, count = place
            seq.iter(lambda way: press(header, move_design_stage, "", way[1], node=node.name, direction=way[0]))(
                way for way, shown in (((-1, "TRIA_UP"), at > 0), ((1, "TRIA_DOWN"), at + 1 < count)) if shown
            )
        press(header, remove_design_stage, node=node.name)
        if body is None:
            return
        if place is not None:
            actions = body.row(align=True)
            press(actions, add_design_stage, "Add After", after=node.name)
            press(actions, measure_design_relief, "Measure Relief Here", node=node.name)
        if isinstance(node, StageNode):
            draw_stage(body, context, node, partial(connect, node))
            return
        body.template_ID(node, "node_tree")
        for socket in node.inputs:
            if isinstance(socket, InputSocket):
                row = body.row(align=True)
                socket.draw(context, row.column(), node, socket.name)
                connect(node, row, socket.identifier)
        node.draw_buttons_ext(context, body)

    def shown(tree: DesignTree, /) -> None:
        relief = next((link.from_node for link in tree.links if isinstance(link.to_node, OutputNode) and link.to_socket is not None and link.to_socket.identifier == "relief"), None)
        for run in tree.runs:
            for at, node in enumerate(run):
                step(node, (at, len(run)), measured=node == relief)
        fields = tuple(node for node in tree.nodes if isinstance(node, StageNode) and node.is_field)
        if fields:
            layout.label(text="Fields")
            seq.iter(lambda node: step(node, None, measured=False))(fields)

    design = MaterialDesign.active(context).to_option().to_optional()
    tree = None if design is None else design.design_tree
    if design is not None:
        layout.template_ID(design, "tree", text="Design")
    row = layout.row(align=True)
    press(row, add_design_stage, "Add Stage")
    press(row, lay_material_design, "Lay Design")
    press(row, open_material_design, "Open")
    if tree is not None:
        press(row, edit_material_design, "Edit Nodes")
        if tree.library is not None or tree.users > 1:
            press(layout, vary_material_design, "Vary on This Object")
        shown(tree)
    if design is not None:
        _bake_settings(layout, context, design)
    if (work := WORK[addon]).running:
        row = layout.row(align=True)
        row.progress(factor=work.share, text="Forming")
        press(row, stop_material_work)
    if message := LIVE[addon].message:
        layout.label_multiline(text=message)
    row = layout.row(align=True)
    if tree is None:
        press(row, bake_shader_nodes, "Bake Shader Nodes")
    else:
        row.prop(design, "use_live", icon="PLAY")
        press(row, bake_material_design, "Draft", draft=True)
        press(row, bake_material_design, "Bake")
        press(row, bake_material_design, "Next Sample", advance=True)
        press(layout, save_material_design, "Save Design")
    seq.iter(lambda pair: press(layout, *pair))(((export_material_textures, "Export Texture Set"), (export_material_atlas, "Export Baked Planes"), (import_material_atlas, "Import Baked Planes")))


def _bake_settings(layout: bpy.types.UILayout, context: bpy.types.Context, design: MaterialDesign, /) -> None:
    header, body = layout.panel("material_design_bake", default_closed=True)
    header.label(text="Bake")
    if body is not None:
        body.use_property_split = True
        receiving_maps(body, context, design)
        seq.iter(partial(body.prop, design))(("space", "origin", "rotation", "columns", "rows", "pitch", "margin", "use_adaptive_subdivision", "use_surroundings"))
        around = body.column()
        around.active = design.use_surroundings
        seq.iter(partial(around.prop, design))(("surroundings", "excluded"))


# --- [MENUS]


def _menus(addon: Addon, listing: Callable[[], Outcome[Listing]], /) -> tuple[Append | Menu, ...]:
    """Lists every stage and field under its role, and every design of the file, in the menus that add a node and swap one for another."""

    def placed(menu: type[NodeMenu], layout: bpy.types.UILayout, kind: str, title: str, settings: dict[str, str], /) -> None:
        operator = menu.node_operator(layout, kind, label=title, translate=False)
        for name, value in settings.items() if operator is not None else ():
            setting = operator.settings.add()
            setting.name, setting.value = name, value

    def entry(menu: type[NodeMenu], stage: Stage, /) -> Draw[BpyStruct]:
        def drawn(layout: bpy.types.UILayout, context: bpy.types.Context, _holder: BpyStruct, _addon: Addon) -> None:
            title = label(stage.name)
            placed(menu, layout, StageNode.bl_idname, title, {"stage": repr(stage.name)})
            for name in stage.bases if getattr(context, "is_menu_search", False) else ():
                placed(menu, layout, StageNode.bl_idname, f"{title} \N{BLACK RIGHT-POINTING SMALL TRIANGLE} {label(name)}", {"stage": repr(stage.name), "base": repr(name)})

        return drawn

    def designs(menu: type[NodeMenu], /) -> Draw[BpyStruct]:
        def drawn(layout: bpy.types.UILayout, context: bpy.types.Context, _holder: BpyStruct, _addon: Addon) -> None:
            space = context.space_data
            edited = space.edit_tree if isinstance(space, bpy.types.SpaceNodeEditor) else None
            for tree in bpy.data.node_groups:
                if isinstance(tree, DesignTree) and (edited is None or not tree.lays(edited)):
                    path = tree.name if tree.library is None else (tree.name, tree.library.filepath)
                    placed(menu, layout, GroupNode.bl_idname, tree.name, {"node_tree": f"bpy.data.node_groups[{path!r}]"})

        return drawn

    def listed(key: str, menu: type[NodeMenu], /) -> tuple[Append, Menu]:
        stages = sorted(listing().map(lambda held: tuple(held.stages.values())).default_value(()), key=lambda stage: (stage.role, stage.name))
        entries = (*((stage.role.value, entry(menu, stage)) for stage in stages), ("design", designs(menu)))
        held = Menu.grouped(entries, key=key, description="Stages, fields and shared designs of a material design", title="Material", condition=Offered(), search=True)

        def shown(layout: bpy.types.UILayout, context: bpy.types.Context, _holder: BpyStruct, _addon: Addon) -> None:
            space = context.space_data
            if isinstance(space, bpy.types.SpaceNodeEditor) and space.tree_type == TREE:
                layout.menu(addon.name(bpy.types.Menu, key))
                menu.node_operator(layout, OutputNode.bl_idname)

        return Append(target=menu, items=(shown,), condition=Offered()), held

    return tuple(item for pair in (listed("add_design_node", NODE_MT_add), listed("swap_design_node", NODE_MT_swap)) for item in pair)


# --- [FILES]


def _active_tree(call: Call, /) -> Outcome[DesignTree]:
    return MaterialDesign.active(call.context).bind(lambda design: design.required)


@Operator.of(condition=ACTIVE_OBJECT & Offered(), invoke=OpenFiles(extensions=lambda _: (_SUFFIX,)), icon="FILE_FOLDER")
def open_material_design(call: Call) -> Outcome[OperatorResult]:
    """Opens a design file on the active object as a new material, its stages and fields as nodes and its chains as shared designs."""
    path = call.paths[0]
    receiver = option.of_optional(call.context.active_object).to_result_with(lambda: Fault.of(Reason.ABSENT, call.context, member="active object"))
    opened = LIBRARY[call.addon].library().bind(lambda library: Design.read(library, path))
    return opened.bind(lambda design: receiver.bind(lambda item: MaterialDesign.place(call.context, item, design, name=label(path.stem)))).map(lambda _: Finished())


@Operator.of(condition=Offered(), invoke=SaveFile(extensions=lambda _: (_SUFFIX,)), icon="FILE_TICK")
def save_material_design(call: Call) -> Outcome[OperatorResult]:
    """Writes the design of the active material to a file that states every value, painted images beside it."""
    design = LIBRARY[call.addon].library().bind(lambda library: _active_tree(call).bind(lambda tree: tree.design(library)))
    return design.bind(lambda held: held.written(call.paths[0])).map(lambda path: Finished.wrote((path,)))


@Operator.of(condition=Offered(), icon="NODETREE")
def edit_material_design(call: Call) -> Outcome[OperatorResult]:
    """Shows the nodes of the active material's design in the largest node editor, or in the largest editor where none is open."""
    editor = AreaQuery(space=bpy.types.SpaceNodeEditor).largest().or_else_with(lambda _: AreaQuery().largest(where=lambda at: at.area != call.context.area))
    return _active_tree(call).bind(lambda tree: editor.bind(lambda at: NodeEditor.open(at, tree))).bind(lambda shown: shown.frame()).map(lambda _: Finished())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["DesignRows"]
