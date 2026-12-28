"""Commands that build a design step by step, join shared ones, connect controls to fields, and open and save design files."""

from collections.abc import Iterator
from contextlib import ExitStack
from functools import partial
from typing import Annotated, Final, override

import bpy
from expression import Error, Ok
from mathutils import Matrix, Vector
import numpy

from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.files import OpenFiles, SaveFile
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.screens.areas import AreaQuery, EditorArea
from rasm.addons.screens.node_editor import NodeEditor
from rasm.addons.screens.quads import PickPoint
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.conditions import ACTIVE_OBJECT, Condition
from rasm.datablocks.rna.descriptors import member_values
from rasm.datablocks.rna.structs import BpyStruct
from rasm.datablocks.rna.values import length_scale
from rasm.materials.baking.positions import slot_materials
from rasm.materials.designs.definitions import LIBRARY, Offered, offered_listing
from rasm.materials.designs.live import worn_designs
from rasm.materials.designs.materials import active_item, MaterialDesign
from rasm.materials.designs.nodes import GroupNode, MaterialDesignSlot, StageNode
from rasm.materials.designs.sources import Receiver
from rasm.materials.designs.trees import design_trees, DesignTree
from rasm.nodes.trees.editing import select_node
from rasm.records.faults import combined, Fault, Outcome, present, Reason
from rasm.records.names import label
from rasm.records.transactions import commit
from rasm.textures.materials.designs import Design
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.listing import Listing, Role, stated
from rasm.textures.materials.programs import Tile

# --- [VALUES] ---------------------------------------------------------------------------

_SUFFIX: Final = ".json"
_BLENDER_MARKS: Final = frozenset(("crease_edge", "bevel_weight_edge", "freestyle_edge", "sharp_edge", "uv_seam"))
"""Marks of edges with a use of their own in Blender, which strokes read and never change."""

# --- [TYPES] ----------------------------------------------------------------------------


class StageChoice(bpy.types.PropertyGroup):
    """What to add as a step: a stage, one of its presets, or a design of this file or the library, and the step it follows."""

    step: Annotated[str, bpy.props.StringProperty(name="Step", options={"SKIP_SAVE"}, search=lambda _owner, context, _text: (*_layable(context), *_offered(surfaces=True)))]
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
        match context.space_data:
            case bpy.types.SpaceNodeEditor(edit_tree=DesignTree() as tree) as space:
                return isinstance(tree.nodes.active, GroupNode) or len(space.path) > 1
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
    own = _tree(context).default_value(None)
    trees = ((tree.name_full, "This File" if tree.library is None else tree.library.name) for tree in design_trees() if own is None or not tree.lays(own))
    return (*trees, *((name, "Library") for name in offered_listing().map(lambda listing: tuple(listing.chains)).default_value(())))


def _fields(context: bpy.types.Context, /) -> tuple[tuple[str, str], ...]:
    held = (node for tree in _tree(context).to_option().to_list() for node in tree.nodes if isinstance(node, StageNode) and node.role is Role.FIELD)
    return (*((node.name, node.label or label(node.stage)) for node in held), *_offered(surfaces=False))


# --- [LOOKUP]


def _tree(context: bpy.types.Context, /) -> Outcome[DesignTree]:
    return MaterialDesign.active(context).bind(lambda design: design.required)


def _staged(call: Call[StepChoice], /) -> Outcome[tuple[DesignTree, StageNode | GroupNode]]:
    """Finds the step a command names in the active material's design."""
    name = call.properties.node

    def found(tree: DesignTree, /) -> Outcome[tuple[DesignTree, StageNode | GroupNode]]:
        node = tree.nodes.get(name)
        return Ok((tree, node)) if isinstance(node, StageNode | GroupNode) else Error(Fault.of(Reason.ABSENT, tree, member=name))

    return _tree(call.context).bind(lambda tree: tree.editable).bind(found)


def _grown(context: bpy.types.Context, name: str, /) -> Outcome[DesignTree]:
    """Finds the design of the active material, or gives the active object a new material with an empty one."""

    def started(receiver: bpy.types.Object, /) -> Outcome[DesignTree]:
        with ExitStack() as scope:
            return commit(DesignTree.new(name, scope).bind(lambda tree: MaterialDesign.place(receiver, tree).map(lambda _: tree)), scope)

    return _tree(context).map(lambda tree: tree.editable).default_with(lambda _: active_item(context).bind(started))


def _known(name: str, /) -> Outcome[str]:
    """Checks that the listing has a stage or field."""
    return offered_listing().bind(lambda listing: Ok(name).filter_with(listing.stages.__contains__, lambda missing: Fault.of(Reason.ABSENT, "listing", member=missing)))


# --- [STEPS]


@Operator.of(StageChoice, condition=ACTIVE_OBJECT & Offered(), invoke=Popup.dialog(), icon="ADD")
def add_design_step(call: Call[StageChoice]) -> Outcome[OperatorResult]:
    """Adds a stage or another design as a step of the active material's design, or starts a new material from it. The named fields of a design stay open to change here."""
    form = call.properties
    name, _, base = form.step.partition(".")
    shared = next((tree for tree in design_trees() if tree.name_full == form.step), None)

    def opened(library: MaterialLibrary, /) -> Outcome[DesignTree]:
        chain = library.listing.chains[form.step]
        held = {"formed": chain} if isinstance(chain, list) else {"formed": stated(chain, "stages"), "fields": stated(chain, "fields") or {}}
        with ExitStack() as scope:
            return commit(Design.read(library, held).bind(lambda read: DesignTree.new(form.step, scope).bind(lambda tree: tree.place(read).map(lambda _: tree))), scope)

    def added(laid: DesignTree | None, tree: DesignTree, /) -> Outcome[OperatorResult]:
        after = tree.nodes.get(form.after)
        behind = after if isinstance(after, StageNode | GroupNode) else None
        if laid is not None and laid.lays(tree):
            return Error(Fault.of(Reason.INVALID, tree, f"{laid.name} lays it already"))
        return Ok(tree.add(name, base, after=behind) if laid is None else tree.lay(laid, after=behind)).map(lambda _: Finished())

    shipped = offered_listing().map(lambda listing: form.step in listing.chains).default_value(value=False)
    step: Outcome[DesignTree | None] = Ok(shared) if shared is not None else LIBRARY[call.addon]().bind(opened) if shipped else _known(name).map(lambda _: None)
    return step.bind(lambda laid: _grown(call.context, label(name) if laid is None else laid.name).bind(partial(added, laid)))


@Operator.of(condition=ACTIVE_OBJECT & Offered(), icon="DUPLICATE")
def vary_material_design(call: Call) -> Outcome[OperatorResult]:
    """Gives the active object a material of its own over the design it wears, to change on this object alone while the rest follows the design."""
    return active_item(call.context).bind(lambda item: MaterialDesign.active(call.context).bind(lambda design: design.vary(item))).map(lambda _: Finished())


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
        return present(node, call.properties.control, held)

    return _staged(call).bind(lambda found: shown(found[1])).map(lambda _: Finished())


@Operator.of(StepChoice, condition=ACTIVE_OBJECT & Offered(), icon="BRUSH_DATA")
def paint_design_picture(call: Call[StepChoice]) -> Outcome[OperatorResult]:
    """Starts painting the picture a field reads: its image where it has one, else the color attribute or vertex group it names, a new attribute with the name of the field where none is chosen."""
    path, tools = call.properties.control, call.context.tool_settings

    def painted(tree: DesignTree, node: StageNode | GroupNode, receiver: bpy.types.Object, /) -> Outcome[str]:
        slot, mesh = next((held for held in node.pictures if held.name == path), None) if isinstance(node, StageNode) else None, receiver.data
        if slot is None or not isinstance(mesh, bpy.types.Mesh) or tools is None:
            return Error(Fault.of(Reason.ABSENT, node, member=path) if slot is None else Fault.of(Reason.ABSENT, receiver, member="mesh to paint on"))
        if slot.image is not None and not slot.attribute:
            tools.image_paint.mode, tools.image_paint.canvas = "IMAGE", slot.image
            return Ok("TEXTURE_PAINT")
        name = slot.attribute or tree.names[node]
        held = mesh.color_attributes.get(name)
        if slot.attribute and held is None:
            other, group = mesh.attributes.get(name), receiver.vertex_groups.get(name)
            if other is not None:
                remedy = f"It holds {other.data_type} by {other.domain}. Convert it under Object Data > Attributes, or clear its name on the field to paint a new one"
                return Error(Fault.of(Reason.UNMET, name, remedy, member="a color by point or face corner, which a brush paints"))
            if group is not None:
                receiver.vertex_groups.active = group
                return Ok("WEIGHT_PAINT")
        held = held or mesh.color_attributes.new(name, "FLOAT_COLOR", "POINT")
        mesh.color_attributes.active_color, slot.attribute = held, held.name
        return Ok("VERTEX_PAINT")

    started = _staged(call).bind(lambda found: active_item(call.context).bind(lambda receiver: painted(*found, receiver)))
    return started.bind(lambda mode: call_operator(bpy.ops.object.mode_set, {"mode": mode})).map(lambda _: Finished())


@Operator.of(StepChoice, condition=ACTIVE_OBJECT & Offered(), icon="EDGESEL")
def mark_design_edges(call: Call[StepChoice]) -> Outcome[OperatorResult]:
    """Marks the edges strokes run along. The first press shows the marked ones in Edit Mode, to select others, and the next takes what is selected and shows the design."""
    path, tools = call.properties.control, call.context.tool_settings

    def taken(slot: MaterialDesignSlot, mesh: bpy.types.Mesh, own: str, /) -> None:
        name = "" if slot.edges in _BLENDER_MARKS else slot.edges
        held = mesh.attributes.get(name)
        marks = held if isinstance(held, bpy.types.BoolAttribute) and held.domain == "EDGE" else mesh.attributes.new(name or own, "BOOLEAN", "EDGE")
        if isinstance(marks, bpy.types.BoolAttribute):
            marks.data.foreach_set("value", member_values(mesh, "edges", "select", numpy.bool))
            slot.edges = marks.name
        mesh.update_tag()

    def picked(slot: MaterialDesignSlot, mesh: bpy.types.Mesh, /) -> None:
        held = mesh.attributes.get(slot.edges)
        if held is not None and held.domain == "EDGE" and isinstance(held, bpy.types.BoolAttribute | bpy.types.FloatAttribute):
            marked = member_values(held, "data") > 0
            touched = numpy.zeros(len(mesh.vertices), numpy.bool)
            touched[member_values(mesh, "edges", "vertices", numpy.int32)[marked]] = True
            for elements, chosen in ((mesh.vertices, touched), (mesh.edges, marked), (mesh.polygons, numpy.zeros(len(mesh.polygons), numpy.bool))):
                elements.foreach_set("select", chosen)

    def marked(tree: DesignTree, node: StageNode | GroupNode, receiver: bpy.types.Object, settings: bpy.types.ToolSettings, /) -> Outcome[object]:
        slot, mesh = next((held for held in node.strokes if held.name == path), None) if isinstance(node, StageNode) else None, receiver.data
        if slot is None or not isinstance(mesh, bpy.types.Mesh):
            return Error(Fault.of(Reason.ABSENT, node, member=path) if slot is None else Fault.of(Reason.ABSENT, receiver, member="mesh whose edges can be marked"))
        if receiver.mode != "EDIT":
            settings.mesh_select_mode = (False, True, False)
            return bpy_call(mesh, picked, slot, mesh).bind(lambda _: call_operator(bpy.ops.object.mode_set, {"mode": "EDIT"}))
        if not mesh.total_edge_sel:
            return Error(Fault.of(Reason.ABSENT, receiver, "Select the edges the strokes are to run along", member="selected edge"))
        return call_operator(bpy.ops.object.mode_set, {"mode": "OBJECT"}).bind(lambda _: bpy_call(mesh, taken, slot, mesh, tree.names[node]))

    ready = combined(_staged(call), active_item(call.context), present(call.context, "scene to select in", tools))
    return ready.bind(lambda found, receiver, settings: marked(*found, receiver, settings)).map(lambda _: Finished())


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
    return _tree(call.context).bind(lambda tree: _opened(call.context, tree)).map(lambda _: Finished())


def _opened(context: bpy.types.Context, tree: DesignTree, node: StageNode | None = None, /) -> Outcome[None]:
    editor = AreaQuery(space=bpy.types.SpaceNodeEditor).largest().or_else_with(lambda _: AreaQuery().largest(where=lambda at: at.area != context.area))
    shown = editor.bind(lambda at: NodeEditor.open(at, tree))
    return shown.bind(lambda space: space.frame() if node is None else select_node(node).bind(lambda _: space.frame(selected=True)))


def _revealed(context: bpy.types.Context, tree: DesignTree, identities: dict[str, int], /) -> Outcome[OperatorResult]:
    """Follows the same order as the design's program, each shared design once per place it is laid."""
    wirings = tree.nested

    def steps(held: DesignTree, /) -> Iterator[tuple[DesignTree, StageNode]]:
        for node in wirings[held].steps:
            if isinstance(node, StageNode):
                yield held, node
            elif isinstance(inner := node.node_tree, DesignTree):
                for _ in range(node.times):
                    yield from steps(inner)

    picked = next((pair for index, pair in enumerate(steps(tree), 1) if index == identities["stage"]), None)
    if picked is None:
        return Error(Fault.of(Reason.ABSENT, tree, member="visible stage at this point"))
    owner, stage = picked
    keys = (f"{label(name)} {value}" for name, value in identities.items() if value and name != "stage")
    report = " · ".join((stage.label or stage.draw_label(), *keys))
    return _opened(context, owner, stage).map(lambda _: Finished(reports=(("INFO", report),)))


@Operator.of(PickPoint, condition=Offered(), icon="EYEDROPPER", cursor_pending="EYEDROPPER", seed=lambda _call, event: {"x": event.mouse_x, "y": event.mouse_y})
def pick_design_stage(call: Call[PickPoint]) -> Outcome[OperatorResult]:
    """Click a surface in a 3D View to open the stage showing there and read its piece, lot and substance."""
    context, x, y = call.context, call.properties.x, call.properties.y
    window, scene = context.window, context.scene
    if window is None or scene is None:
        return Error(Fault.of(Reason.ABSENT, context, member="scene in a window"))
    rays = (
        EditorArea(window=window, area=view.area, region=region).ray((x - region.x, y - region.y))
        for view in AreaQuery(space=bpy.types.SpaceView3D).areas((window,))
        for region in view.area.regions
        if region.type == "WINDOW" and region.x <= x < region.x + region.width and region.y <= y < region.y + region.height
    )
    ray = next((line for found in rays for line in found.to_list()), None)
    if ray is None:
        return Error(Fault.of(Reason.ABSENT, window, member="3D View under the pointer"))
    graph = context.evaluated_depsgraph_get()
    hit, location, _, face, item, matrix = scene.ray_cast(graph, *ray)
    if not hit or item is None:
        return Error(Fault.of(Reason.ABSENT, scene, member="surface under the pointer"))
    evaluated = item.evaluated_get(graph)
    mesh = evaluated.data
    if not isinstance(mesh, bpy.types.Mesh) or not 0 <= face < len(mesh.polygons):
        return Error(Fault.of(Reason.ABSENT, item, member="evaluated mesh face"))
    materials, index = slot_materials(evaluated, mesh), mesh.polygons[face].material_index
    held = MaterialDesign.held(materials[index] if index < len(materials) else None)
    if held is None:
        return Error(Fault.of(Reason.ABSENT, item, member="design on the selected face"))
    unit = length_scale(scene)
    axes = Matrix.LocRotScale(matrix.translation[:], matrix.to_quaternion(), None).inverted() if held.space == "OBJECT" else Matrix.Identity(4)
    receiver = Receiver(item=item, frame=numpy.diag((unit, unit, unit, 1.0)) @ numpy.asarray(axes), unit=unit)
    turn = held.rotation.to_quaternion()
    point = (turn @ (axes @ location) + held.origin) * unit
    bounds = numpy.array([(axes @ matrix @ Vector(corner)).to_tuple() for corner in evaluated.bound_box], numpy.float64)
    origin = (turn @ Vector(bounds.min(axis=0).tolist()) + held.origin) * unit
    settings = held.settings(unit)
    rows, columns = settings.shape
    span = numpy.ptp(bounds, axis=0) * unit
    pitch = settings.pitch if settings.pitch is not None else float(numpy.max(span / (columns, rows, max(columns, rows))))
    domain = Tile(settings.shape, pitch=pitch, across="clamp", down="clamp")

    def read(tree: DesignTree, library: MaterialLibrary, /) -> Outcome[OperatorResult]:
        formed = tree.design(library, receiver).bind(Design.program)
        keys = formed.bind(lambda program: program.identities((point.x, point.y, point.z), domain, origin=(origin.x, origin.y, origin.z), turn=(turn.x, turn.y, turn.z, turn.w)))
        return keys.bind(partial(_revealed, context, tree))

    return combined(held.required, LIBRARY[call.addon]()).bind(read)


# --- [FILES]


@Operator.of(condition=ACTIVE_OBJECT & Offered(), invoke=OpenFiles(extensions=(_SUFFIX,)), icon="FILE_FOLDER")
def open_material_design(call: Call) -> Outcome[OperatorResult]:
    """Opens a design file on the active object as a new material, its stages and fields as nodes and its chains as shared designs."""
    path = call.paths[0]
    opened = LIBRARY[call.addon]().bind(lambda library: Design.read(library, path))
    return opened.bind(lambda design: active_item(call.context).bind(lambda item: MaterialDesign.place(item, design, name=label(path.stem)))).map(lambda _: Finished())


@Operator.of(condition=Offered(), invoke=SaveFile(extensions=(_SUFFIX,)), icon="FILE_TICK")
def save_material_design(call: Call) -> Outcome[OperatorResult]:
    """Writes the design of the active material to a file that states every value, painted images beside it. Strokes, along marked edges too, stand in it as they lie on the object that wears it, the active one first."""
    context, layer = call.context, call.context.view_layer

    def filed(library: MaterialLibrary, held: MaterialDesign, /) -> Outcome[Design]:
        items = (context.active_object, *(() if layer is None else layer.objects))
        worn = next((item for item in items if item is not None and held in worn_designs(item)), None)
        return held.required.bind(lambda tree: tree.design(library, None if worn is None else Receiver.filed(worn)))

    design = combined(LIBRARY[call.addon](), MaterialDesign.active(context)).bind(filed)
    return design.bind(lambda found: found.write(call.paths[0])).map(lambda path: Finished.wrote((path,)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
