"""Commands that build a design step by step, join shared ones, connect controls to fields, and open and save design files."""

from contextlib import ExitStack
from typing import Annotated, Final, override

import bpy
from expression import Error, Ok, option

from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.files import OpenFiles, SaveFile
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.screens.areas import AreaQuery
from rasm.addons.screens.node_editor import NodeEditor
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.conditions import ACTIVE_OBJECT, Condition
from rasm.datablocks.rna.structs import BpyStruct
from rasm.materials.designs.controls import stated
from rasm.materials.designs.definitions import LIBRARY, Offered, offered_listing
from rasm.materials.designs.materials import active_item, MaterialDesign, scene_unit
from rasm.materials.designs.nodes import GroupNode, StageNode, TREE
from rasm.materials.designs.trees import design_trees, DesignTree
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.names import label
from rasm.records.transactions import commit
from rasm.textures.materials.designs import Design
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.listing import Listing, Role

# --- [VALUES] ---------------------------------------------------------------------------

_SUFFIX: Final = ".json"

# --- [TYPES] ----------------------------------------------------------------------------


class StageChoice(bpy.types.PropertyGroup):
    """Stage or design to lay as a step, and the step it follows."""

    stage: Annotated[str, bpy.props.StringProperty(name="Stage", options={"SKIP_SAVE"}, search=lambda _owner, _context, _text: _offered(surfaces=True))]
    after: Annotated[str, bpy.props.StringProperty(name="After", options={"HIDDEN", "SKIP_SAVE"})]


class DesignChoice(bpy.types.PropertyGroup):
    """Design to lay as one step, one of this file or one the library ships, and the step it follows."""

    design: Annotated[str, bpy.props.StringProperty(name="Design", options={"SKIP_SAVE"}, search=lambda _owner, context, _text: _layable(context))]
    after: Annotated[str, bpy.props.StringProperty(name="After", options={"HIDDEN", "SKIP_SAVE"})]


class StepChoice(bpy.types.PropertyGroup):
    """Step of the active design, how far it moves in its run, and the control or input of it that a field meets."""

    node: Annotated[str, bpy.props.StringProperty(name="Step", options={"HIDDEN"})]
    direction: Annotated[int, bpy.props.IntProperty(name="Direction", min=-1, max=1, options={"HIDDEN"})]
    control: Annotated[str, bpy.props.StringProperty(name="Control", options={"HIDDEN"})]
    field: Annotated[
        str, bpy.props.StringProperty(name="Field", description="Field already in the design, or a kind to add", options={"SKIP_SAVE"}, search=lambda _owner, context, _text: _fields(context))
    ]


class InDesignEditor(Condition, frozen=True, kw_only=True):
    """Whether the editor shows the nodes of a design with a shared design active."""

    @override
    def holds(self, context: bpy.types.Context, item: BpyStruct | None = None) -> bool:
        space = context.space_data
        shown = isinstance(space, bpy.types.SpaceNodeEditor) and space.tree_type == TREE and space.edit_tree is not None
        return shown and (isinstance(space.edit_tree.nodes.active, GroupNode) or len(space.path) > 1)

    @property
    @override
    def message(self) -> str:
        return "a shared design active in the node editor"


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [CHOICES]


def _offered(*, surfaces: bool) -> tuple[tuple[str, str], ...]:
    """Lists stages or fields with their presets, each under its role and its source."""

    def rows(listing: Listing, /) -> tuple[tuple[str, str], ...]:
        return tuple(
            (name, label(stage.role)) if preset is None else (f"{name}.{preset.name}", " · ".join(filter(None, (label(stage.role), preset.source))))
            for name, stage in sorted(listing.stages.items(), key=lambda row: (row[1].role, row[0]))
            if surfaces is (stage.role is not Role.FIELD)
            for preset in (None, *stage.settings)
        )

    return offered_listing().map(rows).default_value(())


def _layable(context: bpy.types.Context, /) -> tuple[tuple[str, str], ...]:
    own = MaterialDesign.active(context).map(lambda design: design.design_tree).default_value(None)
    trees = ((tree.name, "This File" if tree.library is None else tree.library.name) for tree in design_trees() if own is None or not tree.lays(own))
    return (*trees, *((name, "Library") for name in offered_listing().map(lambda listing: tuple(listing.chains)).default_value(())))


def _fields(context: bpy.types.Context, /) -> tuple[tuple[str, str], ...]:
    tree = MaterialDesign.active(context).map(lambda design: design.design_tree).default_value(None)
    held = () if tree is None else (node for node in tree.nodes if isinstance(node, StageNode) and node.role is Role.FIELD)
    return (*((node.name, node.label or label(node.stage)) for node in held), *_offered(surfaces=False))


# --- [LOOKUP]


def _staged(call: Call[StepChoice], /) -> Outcome[tuple[DesignTree, StageNode | GroupNode]]:
    """Finds the step a command names in the active material's design."""
    name = call.properties.node

    def found(tree: DesignTree, /) -> Outcome[tuple[DesignTree, StageNode | GroupNode]]:
        node = tree.nodes.get(name)
        return Ok((tree, node)) if isinstance(node, StageNode | GroupNode) else Error(Fault.of(Reason.ABSENT, tree, member=name))

    return MaterialDesign.active(call.context).bind(lambda design: design.required).bind(lambda tree: tree.editable).bind(found)


def _after(tree: DesignTree, name: str, /) -> StageNode | GroupNode | None:
    node = tree.nodes.get(name)
    return node if isinstance(node, StageNode | GroupNode) else None


def _grown(context: bpy.types.Context, name: str, /) -> Outcome[DesignTree]:
    """Finds the design of the active material, or gives the active object a new material with an empty one."""

    def started(receiver: bpy.types.Object, /) -> Outcome[DesignTree]:
        with ExitStack() as scope:
            made = DesignTree.new(name, scene_unit(context), scope)
            return commit(made.bind(lambda tree: MaterialDesign.place(context, receiver, tree).map(lambda _: tree)), scope)

    match MaterialDesign.active(context).map(lambda design: design.design_tree):
        case Ok(DesignTree() as tree):
            return tree.editable
        case _:
            return active_item(context).bind(started)


def _known(name: str, /) -> Outcome[str]:
    """Checks that the listing has a stage or field."""
    return offered_listing().bind(lambda listing: Ok(name).filter_with(listing.stages.__contains__, lambda missing: Fault.of(Reason.ABSENT, "listing", member=missing)))


# --- [STEPS]


@Operator.of(StageChoice, condition=ACTIVE_OBJECT & Offered(), invoke=Popup.dialog(), icon="ADD")
def add_design_stage(call: Call[StageChoice]) -> Outcome[OperatorResult]:
    """Adds a stage to the active material's design, or starts a new material from it."""
    form = call.properties
    name, _, base = form.stage.partition(".")
    grown = _known(name).bind(lambda _: _grown(call.context, label(name)))
    return grown.map(lambda tree: tree.add(name, base, after=_after(tree, form.after))).map(lambda _: Finished())


@Operator.of(DesignChoice, condition=ACTIVE_OBJECT & Offered(), invoke=Popup.dialog(), icon="NODETREE")
def lay_material_design(call: Call[DesignChoice]) -> Outcome[OperatorResult]:
    """Lays another design as one step of the active material's design, with its named fields open to change here."""
    form = call.properties
    held = next((tree for tree in design_trees() if tree.name == form.design), None)

    def opened(library: MaterialLibrary, /) -> Outcome[DesignTree]:
        chain = library.listing.chains.get(form.design)
        if chain is None:
            return Error(Fault.of(Reason.ABSENT, "library", member=form.design))
        held = {"formed": chain} if isinstance(chain, list) else {"formed": stated(chain, "stages"), "fields": stated(chain, "fields") or {}}
        with ExitStack() as scope:
            made = DesignTree.new(form.design, scene_unit(call.context), scope)
            return commit(Design.read(library, held).bind(lambda read: made.bind(lambda tree: tree.place(read).map(lambda _: tree))), scope)

    def laid(tree: DesignTree, shared: DesignTree, /) -> Outcome[GroupNode]:
        return Error(Fault.of(Reason.INVALID, tree, f"{shared.name} lays it already")) if shared.lays(tree) else Ok(tree.lay(shared, after=_after(tree, form.after)))

    found = Ok(held) if held is not None else LIBRARY[call.addon]().bind(opened)
    return found.bind(lambda shared: _grown(call.context, shared.name).bind(lambda tree: laid(tree, shared))).map(lambda _: Finished())


@Operator.of(condition=ACTIVE_OBJECT & Offered(), icon="DUPLICATE")
def vary_material_design(call: Call) -> Outcome[OperatorResult]:
    """Gives the active object a material of its own over the design it wears, to change on this object alone while the rest follows the design."""
    return active_item(call.context).bind(lambda item: MaterialDesign.active(call.context).bind(lambda design: design.vary(call.context, item))).map(lambda _: Finished())


@Operator.of(StepChoice, icon="X")
def remove_design_stage(call: Call[StepChoice]) -> Outcome[OperatorResult]:
    """Removes a step, what stood before it feeding what came after."""
    return _staged(call).bind(lambda found: found[0].remove(found[1])).map(lambda _: Finished())


@Operator.of(StepChoice, icon="SORTSIZE")
def move_design_stage(call: Call[StepChoice]) -> Outcome[OperatorResult]:
    """Moves a step one place in its run, keeping its values and the controls that follow fields."""
    return _staged(call).bind(lambda found: found[0].move(found[1], call.properties.direction)).map(lambda _: Finished())


@Operator.of(StepChoice, icon="MOD_DISPLACE")
def measure_design_relief(call: Call[StepChoice]) -> Outcome[OperatorResult]:
    """Measures the relief just after this step, and forms the remaining steps above it."""
    return _staged(call).map(lambda found: found[0].measure_after(found[1])).map(lambda _: Finished())


# --- [FIELDS]


@Operator.of(StepChoice, invoke=Popup.dialog(), icon="DRIVER")
def follow_design_field(call: Call[StepChoice]) -> Outcome[OperatorResult]:
    """Lets a control follow a field of the design, or a new one added beside it."""
    form = call.properties

    def followed(tree: DesignTree, node: StageNode | GroupNode, /) -> Outcome[None]:
        held, (name, _, base) = tree.nodes.get(form.field), form.field.partition(".")
        field = Ok(held) if isinstance(held, StageNode) else _known(name).map(lambda _: tree.add(name, base))
        return field.bind(lambda source: tree.follow(node, form.control, source))

    return _staged(call).bind(lambda found: followed(*found)).map(lambda _: Finished())


@Operator.of(StepChoice, icon="UNLINKED")
def release_design_control(call: Call[StepChoice]) -> Outcome[OperatorResult]:
    """Returns a control to its own value and takes its socket off the node."""
    return _staged(call).bind(lambda found: found[0].release(found[1], call.properties.control)).map(lambda _: Finished())


@Operator.of(StepChoice, icon="NODE_SEL")
def show_design_control(call: Call[StepChoice]) -> Outcome[OperatorResult]:
    """Gives a control a socket on its node, to drag a link from a field onto."""

    def shown(node: StageNode | GroupNode, /) -> Outcome[object]:
        held = node.socket(call.properties.control) if isinstance(node, StageNode) else None
        return option.of_optional(held).to_result_with(lambda: Fault.of(Reason.ABSENT, node, member=call.properties.control))

    return _staged(call).bind(lambda found: shown(found[1])).map(lambda _: Finished())


@Operator.of(StepChoice, condition=ACTIVE_OBJECT & Offered(), icon="BRUSH_DATA")
def paint_design_picture(call: Call[StepChoice]) -> Outcome[OperatorResult]:
    """Starts painting the picture a field reads: its image where it has one, else an attribute of the mesh, made and named after the field where none is chosen."""
    path, tools = call.properties.control, call.context.tool_settings

    def painted(tree: DesignTree, node: StageNode | GroupNode, receiver: bpy.types.Object, /) -> Outcome[str]:
        slot, mesh = next((held for held in node.pictures if held.name == path), None) if isinstance(node, StageNode) else None, receiver.data
        if slot is None or not isinstance(mesh, bpy.types.Mesh) or tools is None:
            return Error(Fault.of(Reason.ABSENT, node, member=path) if slot is None else Fault.of(Reason.ABSENT, receiver, member="mesh to paint on"))
        if slot.image is not None and not slot.attribute:
            tools.image_paint.mode, tools.image_paint.canvas = "IMAGE", slot.image
            return Ok("TEXTURE_PAINT")
        name = slot.attribute or tree.names[node]
        held = mesh.color_attributes.get(name) or mesh.color_attributes.new(name, "FLOAT_COLOR", "POINT")
        mesh.color_attributes.active_color, slot.attribute = held, held.name
        return Ok("VERTEX_PAINT")

    started = _staged(call).bind(lambda found: active_item(call.context).bind(lambda receiver: painted(*found, receiver)))
    return started.bind(lambda mode: call_operator(bpy.ops.object.mode_set, {"mode": mode})).map(lambda _: Finished())


# --- [EDITOR]


@Operator.of(condition=InDesignEditor(), options=frozenset())
def enter_design_group(call: Call) -> None:
    """Shows the nodes of the active shared design, or goes back to the design that lays it."""
    space = call.context.space_data
    if isinstance(space, bpy.types.SpaceNodeEditor) and space.edit_tree is not None:
        match space.edit_tree.nodes.active:
            case GroupNode(node_tree=DesignTree() as tree) as node:
                space.path.append(tree, node=node)
            case _:
                space.path.pop()


@Operator.of(condition=Offered(), icon="NODETREE")
def edit_material_design(call: Call) -> Outcome[OperatorResult]:
    """Shows the nodes of the active material's design in the largest node editor, or in the largest editor where none is open."""
    editor = AreaQuery(space=bpy.types.SpaceNodeEditor).largest().or_else_with(lambda _: AreaQuery().largest(where=lambda at: at.area != call.context.area))
    tree = MaterialDesign.active(call.context).bind(lambda design: design.required)
    return tree.bind(lambda held: editor.bind(lambda at: NodeEditor.open(at, held))).bind(lambda shown: shown.frame()).map(lambda _: Finished())


# --- [FILES]


@Operator.of(condition=ACTIVE_OBJECT & Offered(), invoke=OpenFiles(extensions=lambda _: (_SUFFIX,)), icon="FILE_FOLDER")
def open_material_design(call: Call) -> Outcome[OperatorResult]:
    """Opens a design file on the active object as a new material, its stages and fields as nodes and its chains as shared designs."""
    path = call.paths[0]
    opened = LIBRARY[call.addon]().bind(lambda library: Design.read(library, path))
    return opened.bind(lambda design: active_item(call.context).bind(lambda item: MaterialDesign.place(call.context, item, design, name=label(path.stem)))).map(lambda _: Finished())


@Operator.of(condition=Offered(), invoke=SaveFile(extensions=lambda _: (_SUFFIX,)), icon="FILE_TICK")
def save_material_design(call: Call) -> Outcome[OperatorResult]:
    """Writes the design of the active material to a file that states every value, painted images beside it."""
    tree = MaterialDesign.active(call.context).bind(lambda design: design.required)
    design = LIBRARY[call.addon]().bind(lambda library: tree.bind(lambda held: held.design(library)))
    return design.bind(lambda held: held.write(call.paths[0])).map(lambda path: Finished.wrote((path,)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
