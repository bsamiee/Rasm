"""Commands that add, join, order and connect the stages and fields of a design from any editor."""

from collections.abc import Iterable
from functools import partial
from typing import Annotated

import bpy
from expression import Error, Ok, option

from rasm.addons.addon import Addon
from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.settings.forms import PropertyCallbacks
from rasm.datablocks.rna.conditions import ACTIVE_OBJECT
from rasm.datablocks.rna.values import length_scale
from rasm.materials.designs.baking import active_design, designed_material, MaterialDesign
from rasm.materials.designs.nodes import ControlSocket, OutputNode, StageNode
from rasm.materials.designs.trees import DesignTree, new_design_tree
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.names import label
from rasm.textures.materials.listing import Listing, packaged_listing, Role

# --- [TYPES] ----------------------------------------------------------------------------


class StageChoice(bpy.types.PropertyGroup):
    """Stage to add, with the preset it starts from, and the one it follows."""

    stage: Annotated[str, bpy.props.StringProperty(name="Stage", options={"SKIP_SAVE"}, search=lambda _owner, _context, _text: _offered(surfaces=True))]
    after: Annotated[str, bpy.props.StringProperty(name="After", options={"HIDDEN", "SKIP_SAVE"})]


class StageMove(bpy.types.PropertyGroup):
    """Stage of the active design, and how far it moves in its run."""

    node: Annotated[str, bpy.props.StringProperty(name="Stage", options={"HIDDEN"})]
    direction: Annotated[int, bpy.props.IntProperty(name="Direction", min=-1, max=1, options={"HIDDEN"})]


class FieldChoice(bpy.types.PropertyGroup):
    """Field one control follows, a node of the design or a new one."""

    node: Annotated[str, bpy.props.StringProperty(name="Stage", options={"HIDDEN"})]
    control: Annotated[str, bpy.props.StringProperty(name="Control", options={"HIDDEN"})]
    field: Annotated[str, bpy.props.StringProperty(name="Field", description="Field already in the design, or a kind to add", options={"SKIP_SAVE"})]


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

    return packaged_listing().map(rows).default_value(())


def _fields(addon: Addon, _form: FieldChoice, context: bpy.types.Context, _text: str, /) -> Iterable[tuple[str, str]]:
    held = active_design(addon, context).bind(lambda found: found[1].required).map(lambda tree: tuple(node for node in tree.nodes if isinstance(node, StageNode) and node.is_field))
    return (*((node.name, node.label or label(node.stage)) for node in held.default_value(())), *_offered(surfaces=False))


# --- [COMMANDS]


@Operator.of(StageChoice, condition=ACTIVE_OBJECT, invoke=Popup.dialog(), icon="ADD")
def add_design_stage(call: Call[StageChoice]) -> Outcome[OperatorResult]:
    """Adds a stage to the active material's design, or starts a new material from it."""
    form = call.properties
    name, _, base = form.stage.partition(".")
    stage = packaged_listing().bind(lambda listing: option.of_optional(listing.stages.get(name)).to_result_with(lambda: Fault.of(Reason.ABSENT, "listing", member=form.stage or "chosen stage")))

    def started(receiver: bpy.types.Object, /) -> Outcome[bpy.types.Material]:
        unit = length_scale(call.context.scene.unit_settings) if call.context.scene is not None else 1.0
        made = new_design_tree(call.addon.manifest.id, label(name), unit)
        return made.bind(lambda tree: designed_material(call.addon, receiver, tree).map(lambda material: (tree.add(name, base), material)[1]))

    def added(tree: DesignTree, /) -> Outcome[None]:
        after = tree.nodes.get(form.after)
        tree.add(name, base, after=after if isinstance(after, StageNode) else None)
        return Ok(None)

    def joined(_: object, /) -> Outcome[None]:
        match active_design(call.addon, call.context), call.context.active_object:
            case Ok((_, MaterialDesign(design_tree=DesignTree() as tree))), _:
                return added(tree)
            case _, bpy.types.Object() as receiver:
                return started(receiver).map(lambda _: None)
            case _:
                return Error(Fault.of(Reason.ABSENT, call.context, member="active object"))

    return stage.bind(joined).map(lambda _: Finished())


@Operator.of(StageMove, icon="X")
def remove_design_stage(call: Call[StageMove]) -> Outcome[OperatorResult]:
    """Removes a stage, what stood before it feeding what came after."""
    return _staged(call.addon, call.context, call.properties.node).map(lambda found: found[0].remove(found[1])).map(lambda _: Finished())


@Operator.of(StageMove, icon="SORTSIZE")
def move_design_stage(call: Call[StageMove]) -> Outcome[OperatorResult]:
    """Moves a stage one place in its run, keeping its values and the controls that follow fields."""
    return _staged(call.addon, call.context, call.properties.node).map(lambda found: found[0].move(found[1], call.properties.direction)).map(lambda _: Finished())


@Operator.of(StageMove, icon="MOD_DISPLACE")
def measure_design_relief(call: Call[StageMove]) -> Outcome[OperatorResult]:
    """Measures the relief just after this stage, and forms the remaining stages above it."""

    def measured(tree: DesignTree, node: StageNode, /) -> None:
        output = next(held for held in tree.nodes if isinstance(held, OutputNode))
        tree.links.new(node.outputs["out"], output.inputs["relief"])

    return _staged(call.addon, call.context, call.properties.node).map(lambda found: measured(*found)).map(lambda _: Finished())


@Operator.of(FieldChoice, invoke=Popup.dialog(), callbacks=lambda addon: {"field": PropertyCallbacks[FieldChoice](search=partial(_fields, addon))}, icon="DRIVER")
def follow_design_field(call: Call[FieldChoice]) -> Outcome[OperatorResult]:
    """Lets a control follow a field of the design, or a new one added beside it."""
    form = call.properties

    def followed(tree: DesignTree, node: StageNode, /) -> Outcome[OperatorResult]:
        held, (name, _, base) = tree.nodes.get(form.field), form.field.partition(".")
        known = packaged_listing().map(lambda listing: name in listing.stages).default_value(value=False)
        if not isinstance(held, StageNode) and not known:
            return Error(Fault.of(Reason.ABSENT, tree, member=form.field or "chosen field"))
        field = held if isinstance(held, StageNode) else tree.add(name, base)
        return _socket(node, form.control).map(lambda socket: _linked(tree, field, socket)).map(lambda _: Finished())

    return _staged(call.addon, call.context, form.node).bind(lambda found: followed(*found))


@Operator.of(FieldChoice, icon="UNLINKED")
def release_design_control(call: Call[FieldChoice]) -> Outcome[OperatorResult]:
    """Returns a control to its own value."""

    def released(tree: DesignTree, socket: ControlSocket, /) -> None:
        for link in tuple(held for held in tree.links if held.to_socket == socket):
            tree.links.remove(link)

    form = call.properties
    return _staged(call.addon, call.context, form.node).bind(lambda found: _socket(found[1], form.control).map(partial(released, found[0]))).map(lambda _: Finished())


# --- [LOOKUP]


def _staged(addon: Addon, context: bpy.types.Context, name: str, /) -> Outcome[tuple[DesignTree, StageNode]]:
    def found(tree: DesignTree, /) -> Outcome[tuple[DesignTree, StageNode]]:
        node = tree.nodes.get(name)
        return Ok((tree, node)) if isinstance(node, StageNode) else Error(Fault.of(Reason.ABSENT, tree, member=name))

    return active_design(addon, context).bind(lambda held: held[1].required).bind(found)


def _socket(node: StageNode, identifier: str, /) -> Outcome[ControlSocket]:
    held = (socket for socket in node.inputs if isinstance(socket, ControlSocket) and socket.identifier == identifier)
    return option.of_optional(next(held, None)).to_result_with(lambda: Fault.of(Reason.ABSENT, node, member=identifier))


def _linked(tree: DesignTree, field: StageNode, socket: ControlSocket, /) -> None:
    if not len(socket.knots):
        socket.points = 2
    tree.links.new(field.outputs["out"], socket)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
