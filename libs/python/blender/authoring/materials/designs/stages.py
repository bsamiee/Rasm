"""Commands that add, join, order and connect the stages, fields and shared designs of a design from any editor."""

from contextlib import ExitStack
from typing import Annotated, override

import bpy
from expression import Error, NOTHING, Ok, option

from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.bindings.listing import named
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.conditions import ACTIVE_OBJECT, Condition
from rasm.datablocks.rna.structs import BpyStruct
from rasm.materials.designs.controls import stated
from rasm.materials.designs.definitions import Offered, offered_listing
from rasm.materials.designs.materials import MaterialDesign, scene_unit
from rasm.materials.designs.nodes import GroupNode, StageNode, TREE
from rasm.materials.designs.trees import DesignTree
from rasm.materials.designs.work import LIBRARY
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.names import label
from rasm.records.transactions import commit
from rasm.textures.materials.designs import Design
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.listing import Listing, Role

# --- [TYPES] ----------------------------------------------------------------------------


class StageChoice(bpy.types.PropertyGroup):
    """Stage to add, with the preset it starts from, and the step it follows."""

    stage: Annotated[str, bpy.props.StringProperty(name="Stage", options={"SKIP_SAVE"}, search=lambda _owner, _context, _text: _offered(surfaces=True))]
    after: Annotated[str, bpy.props.StringProperty(name="After", options={"HIDDEN", "SKIP_SAVE"})]


class DesignChoice(bpy.types.PropertyGroup):
    """Design to lay as one step, one of this file or one the library ships, and the step it follows."""

    design: Annotated[str, bpy.props.StringProperty(name="Design", options={"SKIP_SAVE"}, search=lambda _owner, context, _text: _layable(context))]
    after: Annotated[str, bpy.props.StringProperty(name="After", options={"HIDDEN", "SKIP_SAVE"})]


class StageMove(bpy.types.PropertyGroup):
    """Step of the active design, and how far it moves in its run."""

    node: Annotated[str, bpy.props.StringProperty(name="Step", options={"HIDDEN"})]
    direction: Annotated[int, bpy.props.IntProperty(name="Direction", min=-1, max=1, options={"HIDDEN"})]


class FieldChoice(bpy.types.PropertyGroup):
    """Field one control or input follows, a node of the design or a new one."""

    node: Annotated[str, bpy.props.StringProperty(name="Step", options={"HIDDEN"})]
    control: Annotated[str, bpy.props.StringProperty(name="Control", options={"HIDDEN"})]
    field: Annotated[
        str, bpy.props.StringProperty(name="Field", description="Field already in the design, or a kind to add", options={"SKIP_SAVE"}, search=lambda _owner, context, _text: _fields(context))
    ]


class InDesignEditor(Condition, frozen=True, kw_only=True):
    """Whether the editor shows the nodes of a design with a shared design active."""

    @override
    def holds(self, context: bpy.types.Context, item: BpyStruct | None = None) -> bool:
        match context.space_data:
            case bpy.types.SpaceNodeEditor(tree_type=kind, edit_tree=bpy.types.NodeTree() as tree) if kind == TREE:
                return isinstance(tree.nodes.active, GroupNode) or len(context.space_data.path) > 1
            case _:
                return False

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
    trees = ((tree.name, "This File" if tree.library is None else tree.library.name) for tree in bpy.data.node_groups if isinstance(tree, DesignTree) and (own is None or not tree.lays(own)))
    return (*trees, *((name, "Library") for name in offered_listing().map(lambda listing: tuple(listing.chains)).default_value(())))


def _fields(context: bpy.types.Context, /) -> tuple[tuple[str, str], ...]:
    held = MaterialDesign.active(context).bind(lambda design: design.required).map(lambda tree: tuple(node for node in tree.nodes if isinstance(node, StageNode) and node.is_field))
    return (*((node.name, node.label or label(node.stage)) for node in held.default_value(())), *_offered(surfaces=False))


# --- [STEPS]


def _receiver(call: Call, /) -> Outcome[bpy.types.Object]:
    return option.of_optional(call.context.active_object).to_result_with(lambda: Fault.of(Reason.ABSENT, call.context, member="active object"))


def _grown(call: Call, name: str, /) -> Outcome[DesignTree]:
    """Finds the design of the active material, or gives the active object a new material with an empty one."""

    def started(receiver: bpy.types.Object, /) -> Outcome[DesignTree]:
        with ExitStack() as scope:
            made = DesignTree.new(name, scene_unit(call.context), scope)
            return commit(made.bind(lambda tree: MaterialDesign.place(call.context, receiver, tree).map(lambda _: tree)), scope)

    match MaterialDesign.active(call.context).map(lambda design: design.design_tree):
        case Ok(DesignTree() as tree):
            return tree.editable
        case _:
            return _receiver(call).bind(started)


@Operator.of(StageChoice, condition=ACTIVE_OBJECT & Offered(), invoke=Popup.dialog(), icon="ADD")
def add_design_stage(call: Call[StageChoice]) -> Outcome[OperatorResult]:
    """Adds a stage to the active material's design, or starts a new material from it."""
    form = call.properties
    name, _, base = form.stage.partition(".")

    def added(tree: DesignTree, /) -> None:
        after = tree.nodes.get(form.after)
        tree.add(name, base, after=after if isinstance(after, StageNode | GroupNode) else None)

    stage = offered_listing().bind(lambda listing: named(listing.stages, name, "listing"))
    return stage.bind(lambda _: _grown(call, label(name))).map(added).map(lambda _: Finished())


@Operator.of(DesignChoice, condition=ACTIVE_OBJECT & Offered(), invoke=Popup.dialog(), icon="NODETREE")
def lay_material_design(call: Call[DesignChoice]) -> Outcome[OperatorResult]:
    """Lays another design as one step of the active material's design, with its named fields open to change here."""
    form = call.properties
    held = next((tree for tree in bpy.data.node_groups if isinstance(tree, DesignTree) and tree.name == form.design), None)

    def opened(library: MaterialLibrary, /) -> Outcome[DesignTree]:
        def placed(chain: object, /) -> Outcome[DesignTree]:
            stages = chain if isinstance(chain, list) else stated(chain, "stages")
            with ExitStack() as scope:
                tree = DesignTree.new(form.design, scene_unit(call.context), scope)
                design = Design.read(library, {"formed": stages, "fields": stated(chain, "fields") or {}})
                return commit(design.bind(lambda read: tree.bind(lambda made: made.place(read).map(lambda _: made))), scope)

        return named(library.listing.chains, form.design, "library").bind(placed)

    def laid(shared: DesignTree, /) -> Outcome[None]:
        def follow(tree: DesignTree, /) -> Outcome[None]:
            after = tree.nodes.get(form.after)
            if shared.lays(tree):
                return Error(Fault.of(Reason.INVALID, tree, f"{shared.name} lays it already"))
            tree.lay(shared, after=after if isinstance(after, StageNode | GroupNode) else None)
            return Ok(None)

        return _grown(call, shared.name).bind(follow)

    found = Ok(held) if held is not None else LIBRARY[call.addon].library().bind(opened)
    return found.bind(laid).map(lambda _: Finished())


@Operator.of(condition=ACTIVE_OBJECT & Offered(), icon="DUPLICATE")
def vary_material_design(call: Call) -> Outcome[OperatorResult]:
    """Gives the active object a material of its own over the design it wears, to change on this object alone while the rest follows the design."""
    return _receiver(call).bind(lambda receiver: MaterialDesign.active(call.context).bind(lambda design: design.vary(call.context, receiver))).map(lambda _: Finished())


@Operator.of(StageMove, icon="X")
def remove_design_stage(call: Call[StageMove]) -> Outcome[OperatorResult]:
    """Removes a step, what stood before it feeding what came after."""
    return _staged(call.context, call.properties.node).map(lambda found: found[0].remove(found[1])).map(lambda _: Finished())


@Operator.of(StageMove, icon="SORTSIZE")
def move_design_stage(call: Call[StageMove]) -> Outcome[OperatorResult]:
    """Moves a step one place in its run, keeping its values and the controls that follow fields."""
    return _staged(call.context, call.properties.node).map(lambda found: found[0].move(found[1], call.properties.direction)).map(lambda _: Finished())


@Operator.of(StageMove, icon="MOD_DISPLACE")
def measure_design_relief(call: Call[StageMove]) -> Outcome[OperatorResult]:
    """Measures the relief just after this step, and forms the remaining steps above it."""
    return _staged(call.context, call.properties.node).map(lambda found: found[0].measure_after(found[1])).map(lambda _: Finished())


# --- [FIELDS]


@Operator.of(FieldChoice, invoke=Popup.dialog(), icon="DRIVER")
def follow_design_field(call: Call[FieldChoice]) -> Outcome[OperatorResult]:
    """Lets a control follow a field of the design, or a new one added beside it."""
    form = call.properties

    def field(tree: DesignTree, /) -> Outcome[StageNode]:
        held, (name, _, base) = tree.nodes.get(form.field), form.field.partition(".")
        known = offered_listing().bind(lambda listing: named(listing.stages, name, tree))
        return Ok(held) if isinstance(held, StageNode) else known.map(lambda _: tree.add(name, base))

    def followed(tree: DesignTree, node: StageNode | GroupNode, /) -> Outcome[None]:
        return field(tree).bind(lambda source: tree.follow(node, form.control, source))

    return _staged(call.context, form.node).bind(lambda found: followed(*found)).map(lambda _: Finished())


@Operator.of(FieldChoice, icon="UNLINKED")
def release_design_control(call: Call[FieldChoice]) -> Outcome[OperatorResult]:
    """Returns a control to its own value and takes its socket off the node."""
    form = call.properties
    return _staged(call.context, form.node).bind(lambda found: found[0].release(found[1], form.control)).map(lambda _: Finished())


@Operator.of(FieldChoice, icon="NODE_SEL")
def show_design_control(call: Call[FieldChoice]) -> Outcome[OperatorResult]:
    """Gives a control a socket on its node, to drag a link from a field onto."""
    form = call.properties

    def shown(node: StageNode | GroupNode, /) -> Outcome[object]:
        held = node.control(form.control) if isinstance(node, StageNode) else NOTHING
        return held.to_result_with(lambda: Fault.of(Reason.ABSENT, node, member=form.control))

    return _staged(call.context, form.node).bind(lambda found: shown(found[1])).map(lambda _: Finished())


@Operator.of(FieldChoice, condition=ACTIVE_OBJECT & Offered(), icon="BRUSH_DATA")
def paint_design_picture(call: Call[FieldChoice]) -> Outcome[OperatorResult]:
    """Starts painting the picture a field reads: its image where it has one, else an attribute of the mesh, made and named after the field where none is chosen."""
    form, tools = call.properties, call.context.tool_settings

    def painted(tree: DesignTree, node: StageNode | GroupNode, receiver: bpy.types.Object, /) -> Outcome[str]:
        slot = next((held for held in node.pictures if held.name == form.control), None) if isinstance(node, StageNode) else None
        match slot, receiver.data:
            case None, _:
                return Error(Fault.of(Reason.ABSENT, node, member=form.control))
            case _, bpy.types.Mesh() as mesh if not slot.image or slot.attribute:
                name = slot.attribute or tree.names[node]
                held = mesh.color_attributes.get(name) or mesh.color_attributes.new(name, "FLOAT_COLOR", "POINT")
                mesh.color_attributes.active_color, slot.attribute = held, held.name
                return Ok("VERTEX_PAINT")
            case _, bpy.types.Mesh() if tools is not None:
                tools.image_paint.mode, tools.image_paint.canvas = "IMAGE", slot.image
                return Ok("TEXTURE_PAINT")
            case _:
                return Error(Fault.of(Reason.ABSENT, receiver, member="mesh to paint on"))

    started = _staged(call.context, form.node).bind(lambda found: _receiver(call).bind(lambda receiver: painted(*found, receiver)))
    return started.bind(lambda mode: call_operator(bpy.ops.object.mode_set, {"mode": mode})).map(lambda _: Finished())


# --- [EDITOR]


@Operator.of(condition=InDesignEditor(), options=frozenset())
def enter_design_group(call: Call) -> Outcome[OperatorResult]:
    """Shows the nodes of the active shared design, or goes back to the design that lays it."""
    space = call.context.space_data
    if isinstance(space, bpy.types.SpaceNodeEditor) and space.edit_tree is not None:
        match space.edit_tree.nodes.active:
            case GroupNode(node_tree=DesignTree() as tree) as node:
                space.path.append(tree, node=node)
            case _:
                space.path.pop()
    return Ok(Finished())


# --- [LOOKUP]


def _staged(context: bpy.types.Context, name: str, /) -> Outcome[tuple[DesignTree, StageNode | GroupNode]]:
    def found(tree: DesignTree, /) -> Outcome[tuple[DesignTree, StageNode | GroupNode]]:
        node = tree.nodes.get(name)
        return Ok((tree, node)) if isinstance(node, StageNode | GroupNode) else Error(Fault.of(Reason.ABSENT, tree, member=name))

    return MaterialDesign.active(context).bind(lambda design: design.required).bind(lambda tree: tree.editable).bind(found)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
