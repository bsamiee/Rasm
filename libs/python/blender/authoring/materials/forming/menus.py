"""Menus and operators that place processes, and edit, vary and update them in the shader editor."""

from collections.abc import Mapping
from typing import Annotated, Final

from bl_ui import UI_MT_button_context_menu
from bl_ui.space_node import NODE_MT_add, NODE_MT_context_menu
from bl_ui.space_view3d import VIEW3D_MT_object_context_menu
import bpy
from expression import option
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.menus import Append, Menu
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.registration.declarations import Declarations
from rasm.datablocks.rna.conditions import ACTIVE_OBJECT, Equals
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import struct_at
from rasm.datablocks.rna.values import length_scale
from rasm.materials.forming.placement import crack_along, displace, place_processes, rain_on, SURFACE_CHAIN, update_processes, vary_by_object
from rasm.materials.forming.processes import Process, summary
from rasm.materials.forming.recipes import PROCESSES, RECIPES
from rasm.nodes.groups.definitions import GroupFunction
from rasm.records.faults import combined, Fault, Outcome, present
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
            name="Spacing", description="Longest edge of the divided mesh in millimeters, 0 keeps relief in the shading alone", min=0.0, soft_max=20.0, default=2.0, subtype="DISTANCE_CAMERA"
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

    name: Annotated[
        str,
        bpy.props.StringProperty(
            name="Property", description="Custom property of each object. Controls varied under one name follow one property. Empty names it after the control", options={"SKIP_SAVE"}
        ),
    ]


class AttributeChoice(bpy.types.PropertyGroup):
    """Name on the mesh that a modifier and a material share."""

    name: Annotated[
        str, bpy.props.StringProperty(name="Attribute", description="Name it is kept under on the mesh, for the material to read. Empty takes one nothing on the object uses", options={"SKIP_SAVE"})
    ]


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
                    active = option.of_optional(tree.nodes.active).filter(lambda node: SURFACE_CHAIN.socket(node, output=True) is not None).to_optional()
                    return place_processes(material, start, after=active, meters_per_unit=length_scale(call.context.scene)).map(lambda _: Finished())
                case _:
                    return (
                        _shown(call.context, "active_object", bpy.types.Object)
                        .bind(lambda receiver: place_processes(receiver, start, meters_per_unit=length_scale(call.context.scene)))
                        .map(lambda _: Finished())
                    )

        @Operator.of(RecipeChoice, key=f"start_{self.key}", label="Start Formed Material", condition=ACTIVE_OBJECT, icon="MATERIAL")
        def start(call: Call[RecipeChoice]) -> Outcome[OperatorResult]:
            """Starts a material on the active object from the processes of a known one, every process a node to change."""
            key = call.properties.recipe
            return (
                _shown(call.context, "active_object", bpy.types.Object)
                .bind(lambda receiver: place_processes(receiver, self.recipes[key], name=label(key), meters_per_unit=length_scale(call.context.scene)))
                .map(lambda _: Finished())
            )

        @Operator.of(key=f"update_{self.key}", label="Update Processes", condition=_SHADER_EDITOR, icon="FILE_REFRESH")
        def update(call: Call) -> Outcome[OperatorResult]:
            """Moves the processes of the tree on screen to their current release, every value and link kept."""
            return (
                _shown(call.context, "space_data.edit_tree", bpy.types.NodeTree)
                .bind(lambda tree: update_processes(tree, self.processes, meters_per_unit=length_scale(call.context.scene)))
                .map(lambda _: Finished())
            )

        materials = (("materials", Button(OperatorCall(start, {"recipe": key}), text=label(key))) for key in self.recipes)
        processes = ((trade, Button(OperatorCall(place, {"process": f"{trade}_{name}"}), text=label(name))) for trade, group in self.processes.items() for name in group)
        mesh = (("mesh", Button(item)) for item in (displace_formed_material, rain_on_object, crack_along_curves))
        menu = Menu.grouped((*materials, *processes, *mesh), key=self.key, description="Form a material from the processes it went through", search=True)
        return (
            Append(target=NODE_MT_add, items=(Button(menu),), condition=_SHADER_EDITOR),
            Append(target=VIEW3D_MT_object_context_menu, items=(Button(menu),), condition=ACTIVE_OBJECT),
            Append(target=NODE_MT_context_menu, items=(Button(update),), condition=_SHADER_EDITOR),
            *_EDITS,
        )


# --- [COMPOSITION] ----------------------------------------------------------------------


def _shown[K](context: bpy.types.Context, path: str, kind: type[K], /) -> Outcome[K]:
    """What the editor under a click shows at a path of the context."""
    return present(context, path, struct_at(context, path, kind))


@Operator.of(StepChoice, condition=_SHADER_EDITOR, icon="SORT_ASC")
def move_material_process(call: Call[StepChoice]) -> Outcome[OperatorResult]:
    """Moves the active node one place along the chain of its material."""
    offset = {"EARLIER": -1, "LATER": 1}[call.properties.direction]
    return _shown(call.context, "space_data.edit_tree.nodes.active", bpy.types.Node).bind(lambda node: SURFACE_CHAIN.move(node, offset)).map(lambda _: Finished())


@Operator.of(condition=_SHADER_EDITOR, icon="X")
def remove_material_process(call: Call) -> Outcome[OperatorResult]:
    """Takes the active node out of its material, what followed it then following the one before."""
    return _shown(call.context, "space_data.edit_tree.nodes.active", bpy.types.Node).bind(SURFACE_CHAIN.remove).map(lambda _: Finished())


@Operator.of(NameChoice, condition=_SHADER_EDITOR, icon="OBJECT_DATA")
def vary_control_by_object(call: Call[NameChoice]) -> Outcome[OperatorResult]:
    """Gives the selected objects a value of their own for this control, as a custom property that starts at the shared value."""

    def varied(control: bpy.types.NodeSocket, material: bpy.types.Material, /) -> Outcome[bpy.types.Node]:
        wearing = tuple(item for item in call.context.selected_objects if any(slot.material == material for slot in item.material_slots))
        shared = Descriptor.resolve(control, "default_value", bpy.types.Property).map(lambda descriptor: descriptor.read(control))
        return shared.bind(lambda value: vary_by_object(control, dict.fromkeys(wearing, value), name=call.properties.name or None))

    return combined(_shown(call.context, "button_pointer", bpy.types.NodeSocket), _shown(call.context, "space_data.id", bpy.types.Material)).bind(varied).map(lambda _: Finished())


@Operator.of(ReliefChoice, condition=ACTIVE_OBJECT, icon="MOD_DISPLACE")
def displace_formed_material(call: Call[ReliefChoice]) -> Outcome[OperatorResult]:
    """Moves the mesh of the active object by the relief of its material."""
    units, spacing = length_scale(call.context.scene), call.properties.spacing * 0.001
    worn = combined(_shown(call.context, "active_object", bpy.types.Object), _shown(call.context, "active_object.active_material", bpy.types.Material))
    return worn.bind(lambda receiver, material: displace(receiver, material, spacing or None, meters_per_unit=units)).map(lambda _: Finished())


@Operator.of(AttributeChoice, condition=ACTIVE_OBJECT, icon="MOD_FLUIDSIM")
def rain_on_object(call: Call[AttributeChoice]) -> Outcome[OperatorResult]:
    """Rains on the active object, water and salt running over its mesh, at one moment or as the animation plays."""
    units, name = length_scale(call.context.scene), call.properties.name or None
    rained = _shown(call.context, "active_object", bpy.types.Object).bind(lambda receiver: rain_on(receiver, attribute=name, meters_per_unit=units))
    return rained.map(lambda held: Finished(skipped=held[1]))


@Operator.of(AttributeChoice, condition=ACTIVE_OBJECT, icon="MOD_EDGESPLIT")
def crack_along_curves(call: Call[AttributeChoice]) -> Outcome[OperatorResult]:
    """Opens the other selected curves as cracks in the active object, the first object of curves by name the widest."""
    units, name = length_scale(call.context.scene), call.properties.name or None

    def cracked(receiver: bpy.types.Object, /) -> Outcome[tuple[bpy.types.NodesModifier, tuple[Fault, ...]]]:
        drawn = (item for item in call.context.selected_objects if item != receiver and isinstance(item.data, bpy.types.Curve | bpy.types.Curves))
        return crack_along(receiver, sorted(drawn, key=lambda item: item.name), attribute=name, meters_per_unit=units)

    return _shown(call.context, "active_object", bpy.types.Object).bind(cracked).map(lambda held: Finished(skipped=held[1]))


_EDITS: Final = (
    Append(
        target=NODE_MT_context_menu,
        items=(*(Button(OperatorCall(move_material_process, {"direction": direction}), text=f"Move {label(direction)}") for direction in ("EARLIER", "LATER")), Button(remove_material_process)),
        condition=_SHADER_EDITOR,
    ),
    Append(target=UI_MT_button_context_menu, hovered=bpy.types.NodeSocket, items=(Button(vary_control_by_object),), condition=_SHADER_EDITOR),
)
"""Edits of a chain where its nodes and controls are, the same for every menu of processes."""

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ProcessMenu"]
