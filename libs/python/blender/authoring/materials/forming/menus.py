"""Menus and operators that place processes, and edit, vary and update them in the shader editor."""

from collections.abc import Mapping
from typing import Annotated, Final

from bl_ui.space_node import NODE_MT_add, NODE_MT_context_menu
from bl_ui.space_view3d import VIEW3D_MT_object_context_menu
import bpy
from expression import Error, Ok, option
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.menus import Append, ContextMenu, Menu
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.registration.declarations import Declarations, declared_by
from rasm.datablocks.rna.conditions import ACTIVE_OBJECT, Equals
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.values import length_scale
from rasm.materials.forming.chains import insert_node, remove_node, surface_nodes, surface_socket
from rasm.materials.forming.placement import displace, place_processes, rain_on, update_processes, vary_by_object
from rasm.materials.forming.processes import Process, summary
from rasm.materials.forming.recipes import PROCESSES, RECIPES
from rasm.nodes.groups.functions import GroupFunction
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.names import label

# --- [VALUES] ---------------------------------------------------------------------------

_SHADER_EDITOR: Final = Equals(descriptor=Descriptor.of(bpy.types.SpaceNodeEditor, "tree_type", bpy.types.EnumProperty), accepted=(bpy.types.ShaderNodeTree.__name__,))

# --- [TYPES] ----------------------------------------------------------------------------


class ReliefChoice(bpy.types.PropertyGroup):
    """Mesh the relief of a formed material moves."""

    spacing: Annotated[
        float,
        bpy.props.FloatProperty(
            name="Spacing", description="Longest edge of the divided mesh, 0 keeps relief in the shading alone", min=0.0, soft_max=0.02, default=0.002, subtype="DISTANCE", precision=5
        ),
    ]


class StepChoice(bpy.types.PropertyGroup):
    """Way a process moves along its chain."""

    direction: Annotated[
        str,
        bpy.props.EnumProperty(
            name="Direction", items=enum_items((("EARLIER", "Earlier", "Before the process in front of it"), ("LATER", "Later", "After the process behind it"))), options={"SKIP_SAVE"}
        ),
    ]


class NameChoice(bpy.types.PropertyGroup):
    """Property the objects keep their own values under."""

    name: Annotated[str, bpy.props.StringProperty(name="Property", description="Custom property of each object. Controls varied under one name follow one property. Empty names it after the control")]


class ProcessMenu(msgspec.Struct, frozen=True, kw_only=True):
    """Processes and materials an add-on offers, each at the values it starts from, in the menus of objects and the shader editor.

    A studio adds its own to those of this package, `ProcessMenu(processes={**PROCESSES, "studio":
    {"render": (Render(),)}})`, or offers them alone under a key of their own.
    """

    processes: Mapping[Identifier, Mapping[Identifier, tuple[Process | GroupFunction[...], ...]]] = PROCESSES
    recipes: Mapping[Identifier, tuple[Process, ...]] = RECIPES
    key: Identifier = "material_processes"

    def declarations(self, _addon: Addon, /) -> Declarations:
        """Registers the operators, and their menus where materials, nodes and controls are edited."""
        starts = {f"{trade}_{name}": (label(name), start) for trade, group in self.processes.items() for name, start in group.items()}
        rows = ((key, title, summary(type(first) if isinstance(first, Process) else first.body)) for key, (title, (first, *_)) in starts.items())

        class ProcessChoice(bpy.types.PropertyGroup):
            """Process a click places."""

            process: Annotated[str, bpy.props.EnumProperty(name="Process", items=enum_items(rows))]

        class RecipeChoice(bpy.types.PropertyGroup):
            """Material to start from."""

            recipe: Annotated[str, bpy.props.EnumProperty(name="Material", items=enum_items((key, label(key), "") for key in self.recipes))]

        @Operator.of(ProcessChoice, key=f"place_{self.key}", label="Place Process", condition=ACTIVE_OBJECT, icon="ADD")
        def place(call: Call[ProcessChoice]) -> Outcome[OperatorResult]:
            """Places a process after the active node of a material, or after its last process."""
            _, start = starts[call.properties.process]
            match call.context.space_data:
                case bpy.types.SpaceNodeEditor(id=bpy.types.Material() as material, edit_tree=tree) if tree is not None and tree == material.node_tree:
                    active = option.of_optional(tree.nodes.active).filter(lambda node: surface_socket(node, output=True).is_some()).to_optional()
                    return place_processes(material, start, after=active, meters_per_unit=_scaled(call.context)).map(lambda _: Finished())
                case _:
                    return _receiver(call.context).bind(lambda receiver: place_processes(receiver, start, meters_per_unit=_scaled(call.context))).map(lambda _: Finished())

        @Operator.of(RecipeChoice, key=f"start_{self.key}", label="Start Formed Material", condition=ACTIVE_OBJECT, icon="MATERIAL")
        def start(call: Call[RecipeChoice]) -> Outcome[OperatorResult]:
            """Starts a material on the active object from the processes of a known one, every process a node to change."""
            key = call.properties.recipe
            return _receiver(call.context).bind(lambda receiver: place_processes(receiver, self.recipes[key], name=label(key), meters_per_unit=_scaled(call.context))).map(lambda _: Finished())

        @Operator.of(key=f"update_{self.key}", label="Update Processes", condition=_SHADER_EDITOR, icon="FILE_REFRESH")
        def update(call: Call) -> Outcome[OperatorResult]:
            """Moves the processes of the tree on screen to their current release, every value and link kept."""
            return _tree(call.context).bind(lambda tree: update_processes(tree, self.processes)).map(lambda _: Finished())

        materials = (("materials", Button(OperatorCall(start, {"recipe": key}), text=label(key))) for key in self.recipes)
        processes = ((trade, Button(OperatorCall(place, {"process": f"{trade}_{name}"}), text=label(name))) for trade, group in self.processes.items() for name in group)
        mesh = (("mesh", Button(displace_formed_material)), ("mesh", Button(rain_on_object)))
        menu = Menu.grouped((*materials, *processes, *mesh), key=self.key, description="Form a material from the processes it went through", search=True)
        return declared_by((
            Append(target=NODE_MT_add, items=(Button(menu),), condition=_SHADER_EDITOR),
            Append(target=VIEW3D_MT_object_context_menu, items=(Button(menu),), condition=ACTIVE_OBJECT),
            Append(target=NODE_MT_context_menu, items=(Button(update),), condition=_SHADER_EDITOR),
            *_EDITS,
        ))


# --- [COMPOSITION] ----------------------------------------------------------------------


def _scaled(context: bpy.types.Context, /) -> float:
    scene = context.scene
    return 1.0 if scene is None else length_scale(scene.unit_settings)


def _receiver(context: bpy.types.Context, /) -> Outcome[bpy.types.Object]:
    receiver = context.active_object
    return Error(Fault.of(Reason.ABSENT, context, member="active_object")) if receiver is None else Ok(receiver)


def _tree(context: bpy.types.Context, /) -> Outcome[bpy.types.NodeTree]:
    space = context.space_data
    tree = space.edit_tree if isinstance(space, bpy.types.SpaceNodeEditor) else None
    return Error(Fault.of(Reason.ABSENT, context, member="edit_tree")) if tree is None else Ok(tree)


def _active(context: bpy.types.Context, /) -> Outcome[bpy.types.Node]:
    return _tree(context).bind(lambda tree: Error(Fault.of(Reason.ABSENT, tree, member="active node")) if tree.nodes.active is None else Ok(tree.nodes.active))


@Operator.of(StepChoice, condition=_SHADER_EDITOR, icon="SORT_ASC")
def move_material_process(call: Call[StepChoice]) -> Outcome[OperatorResult]:
    """Moves the active node one place along the chain of its material."""

    def moved(node: bpy.types.Node, order: tuple[bpy.types.Node, ...], /) -> Outcome[bpy.types.Node]:
        at = order.index(node) if node in order else -1
        match call.properties.direction:
            case "EARLIER" if at > 0:
                return insert_node(node, before=order[at - 1])
            case "LATER" if 0 <= at < len(order) - 1:
                return insert_node(node, after=order[at + 1])
            case direction:
                return Error(Fault.of(Reason.OUTSIDE, node, direction.lower(), member="a place inside its chain"))

    return _active(call.context).bind(lambda node: _tree(call.context).bind(surface_nodes).bind(lambda order: moved(node, order))).map(lambda _: Finished())


@Operator.of(condition=_SHADER_EDITOR, icon="X")
def remove_material_process(call: Call) -> Outcome[OperatorResult]:
    """Takes the active node out of its material, what followed it then following the one before."""
    return _active(call.context).bind(remove_node).map(lambda _: Finished())


@Operator.of(NameChoice, condition=_SHADER_EDITOR, icon="OBJECT_DATA")
def vary_control_by_object(call: Call[NameChoice]) -> Outcome[OperatorResult]:
    """Gives the selected objects a value of their own for this control, as a custom property that starts at the shared value."""
    control, layer, space = getattr(call.context, "button_pointer", None), call.context.view_layer, call.context.space_data
    material = space.id if isinstance(space, bpy.types.SpaceNodeEditor) else None
    if not isinstance(control, bpy.types.NodeSocket) or layer is None:
        return Error(Fault.of(Reason.ABSENT, call.context, member="control under the pointer"))
    shared = Descriptor.resolve(control, "default_value", bpy.types.Property).map(lambda descriptor: descriptor.read(control))
    wearing = tuple(item for item in layer.objects.selected if any(slot.material is not None and slot.material == material for slot in item.material_slots))
    return shared.bind(lambda value: vary_by_object(control, dict.fromkeys(wearing, value), name=call.properties.name or None)).map(lambda _: Finished())


@Operator.of(ReliefChoice, condition=ACTIVE_OBJECT, icon="MOD_DISPLACE")
def displace_formed_material(call: Call[ReliefChoice]) -> Outcome[OperatorResult]:
    """Moves the mesh of the active object by the relief of its material."""
    match call.context.active_object:
        case bpy.types.Object(active_material=bpy.types.Material() as material) as receiver:
            units = _scaled(call.context)
            return displace(receiver, material, call.properties.spacing * units or None, meters_per_unit=units).map(lambda _: Finished())
        case held:
            return Error(Fault.of(Reason.ABSENT, held or call.context, member="active_material"))


@Operator.of(condition=ACTIVE_OBJECT, icon="MOD_FLUIDSIM")
def rain_on_object(call: Call) -> Outcome[OperatorResult]:
    """Rains on the active object as the animation plays, water and salt running over its mesh."""
    return _receiver(call.context).bind(lambda receiver: rain_on(receiver, meters_per_unit=_scaled(call.context))).map(lambda _: Finished())


_EDITS: Final = (
    Append(
        target=NODE_MT_context_menu,
        items=(*(Button(OperatorCall(move_material_process, {"direction": direction}), text=f"Move {label(direction)}") for direction in ("EARLIER", "LATER")), Button(remove_material_process)),
        condition=_SHADER_EDITOR,
    ),
    Append(target=ContextMenu(bpy.types.NodeSocket), items=(Button(vary_control_by_object),), condition=_SHADER_EDITOR),
)
"""Edits of a chain where its nodes and controls are, the same for every menu of processes."""

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ProcessMenu"]
