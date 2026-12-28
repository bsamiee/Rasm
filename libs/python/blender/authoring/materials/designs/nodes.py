"""Stages, fields and shared designs as Blender nodes, every value and answer held on the node."""

from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import contextmanager, ExitStack
from contextvars import ContextVar
from itertools import groupby
from typing import Annotated, ClassVar, Final, override, Self

import bpy
from expression import Error, Ok, Option, option
from expression.collections import seq
import msgspec

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.rna.structs import PropertyCollection
from rasm.materials.designs.controls import answer_choices, control_value, hold, is_usual, nested, Outline, outline, path_steps, preset_sizes
from rasm.materials.designs.documents import distinct_names, name_key
from rasm.materials.designs.sources import DRAWN, WAYPOINT
from rasm.nodes.settings.contents import NodeSettings
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.iterables import reachable
from rasm.records.names import label
from rasm.textures.materials.listing import Control, Listing, packaged_listing, Role, Stage, Value

# --- [VALUES] ---------------------------------------------------------------------------

TREE: Final = "MaterialDesignTree"
SURFACE: Final = "MaterialDesignSurface"
FIELD: Final = "MaterialDesignField"
INPUT: Final = "MaterialDesignInput"
CONTROL: Final = "MaterialDesignControl"
CONSTANT: Final = "field_value"

_WRITING: Final = ContextVar("writing", default=False)

# --- [TYPES] ----------------------------------------------------------------------------

# --- [LISTING]


class Listed:
    """What a class reads from the listing of the extension that registered it."""

    listing: ClassVar[Callable[[], Outcome[Listing]]] = staticmethod(packaged_listing)

    @property
    def choices(self) -> Mapping[str, Control]:
        """Choices an answer holds beside its points."""
        return self.listing().map(answer_choices).default_value({})


class MeasuredTree(bpy.types.NodeTree):
    """Node tree of stages, fields and shared designs that states how many meters one of its lengths stands for."""

    unit: Annotated[float, bpy.props.FloatProperty(name="Meters per Unit", default=1.0, min=1e-9, options={"HIDDEN"})]

    @property
    def names(self) -> Mapping["StageNode | GroupNode", str]:
        """Name of every step and field in a design: its label, else what it is, told apart by a number."""
        nodes = (node for node in self.nodes if isinstance(node, StageNode | GroupNode))
        return distinct_names((node, node.label or (name_key(node.stage) if isinstance(node, StageNode) else node.draw_label())) for node in nodes)

    @property
    def laid(self) -> tuple["MeasuredTree", ...]:
        """Designs its nodes lay, those the shown surface does not use included."""
        return tuple(node.node_tree for node in self.nodes if isinstance(node, GroupNode) and isinstance(node.node_tree, MeasuredTree))

    def lays(self, tree: bpy.types.NodeTree, /) -> bool:
        """Whether a design is this one or stands anywhere inside it, so that neither can lay the other the other way round."""
        return tree in reachable((self,), lambda held: held.laid)


# --- [GROUPS]


class MaterialDesignValues(bpy.types.PropertyGroup):
    """Values of controls, each a property under the path of the control."""


class MaterialDesignRecord(bpy.types.PropertyGroup):
    """Name, preset and source of a record inside a stage, listed under its path."""

    title: Annotated[str, bpy.props.StringProperty(name="Name")]
    base: Annotated[
        str,
        bpy.props.StringProperty(
            name="Preset", search=lambda entry, _context, _text: _stage_of(entry).map(lambda node: node.presets(entry.name)).default_value(()), update=lambda entry, _context: _refreshed(entry)
        ),
    ]
    source: Annotated[str, bpy.props.StringProperty(name="Source")]


class MaterialDesignList(bpy.types.PropertyGroup):
    """Entries a list of a stage holds, listed under its path, or the drawn curves that fill a list of places."""

    size: Annotated[int, bpy.props.IntProperty(name="Entries", min=0, soft_max=16, update=lambda held, _context: _refreshed(held))]
    drawn: Annotated[
        bpy.types.Object | None,
        bpy.props.PointerProperty(
            name="Strokes",
            description="Curve or Grease Pencil object drawn over the surface",
            type=bpy.types.Object,
            poll=lambda _held, item: isinstance(item.data, DRAWN),
            update=lambda held, _context: _refreshed(held),
        ),
    ]
    relative: Annotated[
        bool, bpy.props.BoolProperty(name="Move with the Material", description="Take the coordinates of the strokes from the object that wears the material, wherever the strokes themselves stand")
    ]


class MaterialDesignSource(bpy.types.PropertyGroup):
    """Shared design, image or drawn curve that a tree reads."""

    item: Annotated[bpy.types.ID | None, bpy.props.PointerProperty(type=bpy.types.ID)]


class MaterialDesignPicture(bpy.types.PropertyGroup):
    """Picture of a stage: a Blender image, or an attribute painted on the mesh."""

    image: Annotated[bpy.types.Image | None, bpy.props.PointerProperty(name="Image", type=bpy.types.Image, update=lambda slot, _context: _refreshed(slot))]
    attribute: Annotated[
        str,
        bpy.props.StringProperty(
            name="Attribute",
            description="Attribute painted on the mesh, read in place of the image. An object without it keeps the controls that follow it at their own values",
            update=lambda slot, _context: _refreshed(slot),
        ),
    ]

    @property
    def held(self) -> bpy.types.Image | str | None:
        """Image or attribute name the slot reads."""
        return self.attribute or self.image


class MaterialDesignPoint(bpy.types.PropertyGroup):
    """Point of an answer, `at` in the unit of the field and `value` in the unit of the control."""


class Answering(Listed):
    """Points and choices that turn what a field gives into what a control takes."""

    knots: Annotated[PropertyCollection[MaterialDesignPoint], bpy.props.CollectionProperty(type=MaterialDesignPoint, name="Points")]
    points: Annotated[
        int, bpy.props.IntProperty(name="Points", description="Points of the answer. None passes the field through, one is a constant", min=0, soft_max=8, update=lambda held, _context: held.resize())
    ]
    held: Annotated[MaterialDesignValues, bpy.props.PointerProperty(type=MaterialDesignValues)]
    rest: Annotated[str, bpy.props.StringProperty(options={"HIDDEN"})]

    @property
    def measured(self) -> tuple[Control, float] | None:
        """Control the answer goes to with the meters of one length, none where the listing gives it no unit."""
        return None

    @property
    def answer(self) -> Mapping[str, object]:
        """The answer in the form a design states it."""
        choices = {name: control_value(control, self.held[name], 1.0) for name, control in self.choices.items() if name in self.held}
        points = [[knot["at"], self._stated(knot)] for knot in self.knots]
        return {**({"knots": points} if points else {}), **choices, **msgspec.json.decode(self.rest or "{}", type=dict[str, object])}

    def respond(self, answer: Mapping[str, object], /) -> None:
        """Holds an answer a design states, with what this listing does not know kept as it is."""
        points = msgspec.convert(answer.get("knots", ()), tuple[tuple[float, Value], ...])
        self.knots.clear()
        seq.iter(lambda point: self._add(*point))(points)
        with writing():
            self.points = len(points)
        self.held.id_properties_clear()
        for name, control in self.choices.items():
            if name in answer:
                chosen = answer[name]
                hold(self.held, name, control, control.cases[chosen].name if isinstance(chosen, int) else str(chosen), control.cases[0].name, 1.0)
        self.rest = msgspec.json.encode({name: value for name, value in answer.items() if name not in {"field", "value", "knots", "follows", *self.choices}}).decode()

    def begin(self) -> None:
        """Starts an empty answer with two points across the usual range, each lane of a wide control reading the same lane of the field."""
        if not len(self.knots):
            wide = self.measured is not None and self.measured[0].lanes > 1
            self.respond({name: next((case.name for case in control.cases if wide and case.name == "each"), control.cases[0].name) for name, control in self.choices.items()})
            self.points = 2

    def resize(self) -> None:
        """Adds points past the last one across the usual range of the control, or drops the last ones."""

        def usual(index: int, share: float, /) -> Value:
            if self.measured is None:
                return share
            control, _ = self.measured
            if control.cases:
                return control.cases[min(index, len(control.cases) - 1)].name
            least, most = control.usual_least or 0.0, 1.0 if control.usual_most is None else control.usual_most
            return least + (most - least) * share

        if not _WRITING.get():
            for index in range(len(self.knots), self.points):
                share = index / max(1, self.points - 1)
                self._add(share, usual(index, share))
            for index in reversed(range(self.points, len(self.knots))):
                self.knots.remove(index)

    def _add(self, at: float, value: Value, /) -> None:
        knot = self.knots.add()
        knot["at"] = float(at)
        if self.measured is None:
            knot["value"] = value
        else:
            control, unit = self.measured
            whole = (value,) * control.lanes if control.lanes > 1 and not isinstance(value, tuple | str) else value
            hold(knot, "value", control, whole, whole, unit)

    def _stated(self, knot: MaterialDesignPoint, /) -> Value:
        return float(knot["value"]) if self.measured is None else control_value(self.measured[0], knot["value"], self.measured[1])


class MaterialDesignResponse(Answering, bpy.types.PropertyGroup):
    """How a stage answers a quantity it works out itself, listed under its path."""


# --- [SOCKETS]


class SurfaceSocket(bpy.types.NodeSocket):
    """Surface one stage passes to the next."""

    bl_idname = SURFACE
    bl_label = "Surface"

    @override
    def draw(self, context: bpy.types.Context, layout: bpy.types.UILayout, node: bpy.types.Node, text: str) -> None:
        layout.label(text=text)

    @classmethod
    def draw_color_simple(cls) -> tuple[float, float, float, float]:
        """Color of the socket."""
        return 0.39, 0.78, 0.39, 1.0


class FieldSocket(bpy.types.NodeSocket):
    """Value that varies over the surface, for controls to follow."""

    bl_idname = FIELD
    bl_label = "Field"

    @override
    def draw(self, context: bpy.types.Context, layout: bpy.types.UILayout, node: bpy.types.Node, text: str) -> None:
        layout.label(text=text, translate=False)

    @classmethod
    def draw_color_simple(cls) -> tuple[float, float, float, float]:
        """Color of the socket."""
        return 0.63, 0.63, 0.63, 1.0


class ControlSocket(Answering, FieldSocket):
    """Control of a stage, with its own answer to the field it follows. Its identifier is the path of the control."""

    bl_idname = CONTROL
    bl_label = "Control"
    split: Annotated[bool, bpy.props.BoolProperty(name="Separate Channels", description="Let each channel follow a field of its own", update=lambda socket, _context: _refreshed(socket))]

    @property
    @override
    def measured(self) -> tuple[Control, float] | None:
        path = self.identifier.rpartition("[")[0]

        def found(node: "StageNode", /) -> tuple[Control, float] | None:
            held = node.outline.map(lambda listed: listed.controls).default_value({})
            whole = held.get(self.identifier)
            return (whole, node.unit) if whole is not None else (msgspec.structs.replace(held[path], lanes=1, kind="number"), node.unit) if path in held else None

        return _stage_of(self).map(found).default_value(None)

    @override
    def draw(self, context: bpy.types.Context, layout: bpy.types.UILayout, node: bpy.types.Node, text: str) -> None:
        column = layout.column(align=True)
        if self.is_linked:
            row = column.row(align=True)
            row.prop(self, "show_expanded", text="", icon="DOWNARROW_HLT" if self.show_expanded else "RIGHTARROW", emboss=False)
            row.label(text=text, translate=False)
            if self.show_expanded:
                draw_answer(column, self)
        elif isinstance(node, StageNode):
            draw_value(column, node, self.identifier, text)


class InputSocket(FieldSocket):
    """Named field of a shared design, which the node that lays it can hold at a value of its own or hand another field."""

    bl_idname = INPUT
    bl_label = "Design Input"
    varied: Annotated[bool, bpy.props.BoolProperty(name="Vary", description="Hold a value here, in place of the one every other use of the design has", update=lambda socket, _context: socket.vary())]
    held: Annotated[MaterialDesignValues, bpy.props.PointerProperty(type=MaterialDesignValues)]

    @property
    def field(self) -> "StageNode | None":
        """The field in the shared design, which holds the value until this one varies."""
        node = self.node
        return node.fields.get(self.identifier) if isinstance(node, GroupNode) else None

    @property
    def value(self) -> Value | None:
        """The value held here, none while the design decides."""
        field, path = self.field, self.offered
        if not self.varied or field is None or path not in self.held:
            return None
        return field.outline.map(lambda held: control_value(held.controls[path], self.held[path], field.unit)).default_value(None)

    @property
    def offered(self) -> str:
        """Path of the value the field offers, blank for one that is no plain value."""
        field = self.field
        return "value" if field is not None and field.stage == CONSTANT and "value" in field.controls else ""

    def vary(self) -> None:
        """Starts from the value of the shared design, or drops the one held here."""
        field, path = self.field, self.offered
        if not self.varied or field is None or not path:
            self.held.id_properties_clear()
        elif path not in self.held:
            field.hold_on(self.held, path)

    @override
    def draw(self, context: bpy.types.Context, layout: bpy.types.UILayout, node: bpy.types.Node, text: str) -> None:
        field, path = self.field, self.offered
        row = layout.row(align=True)
        if self.is_linked or field is None or not path:
            row.label(text=text, translate=False)
            return
        row.prop(self, "varied", text="", icon="DECORATE_OVERRIDE" if self.varied else "DECORATE_LINKED", emboss=False)
        value = row.row(align=True)
        value.enabled = self.varied
        value.prop(self.held if path in self.held else field.controls, f'["{path}"]', text=text, translate=False)


# --- [NODES]


class DesignNode(Listed):
    """Node that stands in a design tree alone."""

    @classmethod
    def poll(cls, node_tree: bpy.types.NodeTree | None) -> bool:
        """Whether a tree is one of designs."""
        return node_tree is not None and node_tree.bl_idname == TREE


class StageNode(DesignNode, bpy.types.Node):
    """One stage or field of a material design, with the controls its listing gives it."""

    bl_idname = "MaterialDesignStage"
    bl_label = "Material Stage"
    bl_width_default = 240.0
    stage: Annotated[
        str,
        bpy.props.StringProperty(
            name="Stage",
            search=lambda node, _context, _text: node.listing().map(lambda listing: tuple((name, label(stage.role)) for name, stage in listing.stages.items())).default_value(()),
            update=lambda node, _context: node.restart(),
        ),
    ]
    base: Annotated[str, bpy.props.StringProperty(name="Preset", search=lambda node, _context, _text: node.presets(""), update=lambda node, _context: node.refresh())]
    source: Annotated[str, bpy.props.StringProperty(name="Source", description="Where the values come from")]
    controls: Annotated[MaterialDesignValues, bpy.props.PointerProperty(type=MaterialDesignValues)]
    entries: Annotated[PropertyCollection[MaterialDesignRecord], bpy.props.CollectionProperty(type=MaterialDesignRecord)]
    lists: Annotated[PropertyCollection[MaterialDesignList], bpy.props.CollectionProperty(type=MaterialDesignList)]
    pictures: Annotated[PropertyCollection[MaterialDesignPicture], bpy.props.CollectionProperty(type=MaterialDesignPicture)]
    responses: Annotated[PropertyCollection[MaterialDesignResponse], bpy.props.CollectionProperty(type=MaterialDesignResponse)]
    settled: Annotated[str, bpy.props.StringProperty(options={"HIDDEN"})]
    title: Annotated[
        str,
        bpy.props.StringProperty(
            name="Input Name",
            description="Name under which every material that uses this design can set this field. Blank keeps the field inside the design",
            get=lambda node: node.label,
            set=lambda node, text: setattr(node, "label", text),
            update=lambda node, _context: node.id_data.update(),
        ),
    ]
    input_number: Annotated[int, bpy.props.IntProperty(description="Input of every node that lays this design, none at zero", min=0, options={"HIDDEN"})]

    # --- [LISTING]

    @property
    def listed(self) -> Option[Stage]:
        """The stage as its listing states it, none for one the listing lacks."""
        return self.listing().to_option().bind(lambda listing: option.of_optional(listing.stages.get(self.stage)))

    @property
    def is_field(self) -> bool:
        """Whether controls follow this node, where a stage forms the surface."""
        return self.listed.map(lambda stage: stage.role is Role.FIELD).default_value(value=False)

    @property
    def outline(self) -> Option[Outline]:
        """Controls, records and slots at the present list sizes."""
        sizes = tuple((held.name, 0 if held.drawn else held.size) for held in self.lists)
        return self.listed.bind(lambda stage: self.listing().to_option().map(lambda listing: outline(stage, listing, sizes)))

    @property
    def unit(self) -> float:
        """Meters one length of the node stands for."""
        tree = self.id_data
        return tree.unit if isinstance(tree, MeasuredTree) else 1.0

    @property
    def reads(self) -> tuple[str, ...]:
        """Paths at which a field takes other fields, apart from what its controls follow."""
        return self.outline.map(lambda held: held.fields).default_value(())

    @property
    def strokes(self) -> tuple[MaterialDesignList, ...]:
        """Lists of places along strokes, which drawn curves fill."""
        return tuple(held for outlined in self.outline.to_list() for held in self.lists if outlined.lists.get(held.name) == WAYPOINT)

    def presets(self, path: str, /) -> tuple[tuple[str, str], ...]:
        """Presets of the stage or of a record inside it, with where each comes from."""
        held = self.outline.bind(lambda listed: option.of_optional(listed.parts.get(path)))
        return held.map(lambda part: tuple((name, preset.source) for name, preset in part.bases.items())).default_value(())

    # --- [CONTENT]

    @property
    def bases(self) -> Mapping[str, str]:
        """Preset of the stage, under a blank path, and of every record inside it."""
        return {"": self.base, **{entry.name: entry.base for entry in self.entries if entry.base}}

    def restart(self) -> None:
        """Starts a newly chosen stage from its first preset, with the lists that preset holds."""
        if not _WRITING.get():
            seq.iter(lambda stage: StageSettings(stage=self.stage, base=next(iter(stage.bases), "")).write(self))(self.listed.to_list())

    def refresh(self) -> None:
        """Brings values, records, slots and sockets to what the stage holds, keeping each value and link that still has a place.

        Values nobody changed follow a newly chosen preset. Under the same presets everything stays,
        whatever a newer listing states for them.
        """
        for held in self.outline.to_list() if not _WRITING.get() else ():
            chosen = self.signature != self.settled
            self.arrange_rows(held)
            usual = held.usual(self.bases)
            for path, control in held.controls.items():
                if chosen or path not in self.controls:
                    standard = self.plain(usual[path])
                    hold(self.controls, path, control, standard if is_usual(self.controls, path) else control_value(control, self.controls[path], self.unit), standard, self.unit)
            self.settled = self.signature
            self.arrange_sockets(held)
            self.id_data.update()

    def hold_on(self, holder: MaterialDesignValues, path: str, /, value: Value | None = None) -> None:
        """Gives another holder one value of this node with its limits and meaning, or a value of its own."""
        for control in self.outline.bind(lambda held: option.of_optional(held.controls.get(path))).to_list():
            own = control_value(control, self.controls[path], self.unit)
            hold(holder, path, control, own if value is None else value, own, self.unit)

    def plain(self, value: Value, /) -> Value:
        """Returns the number a constant field gives in all of its lanes, and any other value as it is."""
        return value[0] if isinstance(value, tuple) and self.stage == CONSTANT and len(set(value)) == 1 else value

    @property
    def signature(self) -> str:
        """The stage with every preset it stands on, as last settled."""
        return msgspec.json.encode((self.stage, self.bases), order="deterministic").decode()

    # --- [ROWS]

    def arrange_rows(self, held: Outline, /) -> None:
        """Keeps one row for each record, list, picture and response the stage holds, and drops values without a control."""
        _rows(self.entries, tuple(path for path in held.parts if path))
        _rows(self.lists, held.lists)
        _rows(self.pictures, held.pictures)
        _rows(self.responses, held.responses)
        seq.iter(self.controls.pop)(tuple(filter(lambda path: path not in held.controls, self.controls.keys())))

    def arrange_sockets(self, held: Outline, /, *, shown: Iterable[str] = ()) -> None:
        """Brings the sockets to what the stage takes and gives. A control has one once it is shown."""
        kind, name = (FIELD, "Field") if self.is_field else (SURFACE, "Surface")
        joined = (("on", (SURFACE, "Surface")), ("with", (SURFACE, "With")))[: 0 if self.is_field else self.listed.map(lambda stage: stage.surfaces).default_value(0)]
        reads = (*((path, (FIELD, label(path))) for path in held.fields), *((path, (SURFACE, label(path))) for path in held.surfaces))
        wanted = {*shown, *(socket.identifier for socket in self.inputs if isinstance(socket, ControlSocket))}
        split = frozenset(socket.identifier for socket in self.inputs if isinstance(socket, ControlSocket) and socket.split)
        controls = (
            (identifier, (CONTROL, title))
            for path in (*held.guides, *(path for path, control in held.controls.items() if control.varies))
            if path in wanted
            for text in (label(path),)
            for identifier, title in ((path, text), *((f"{path}[{lane}]", f"{text} {lane + 1}") for lane in range(held.controls[path].lanes if path in split else 0)))
        )
        _sockets(self.outputs, {"out": (kind, name)})
        _sockets(self.inputs, {**dict(joined), **dict(reads), **dict(controls)})
        for socket in self.inputs:
            if isinstance(socket, ControlSocket) and socket.identifier in held.controls:
                socket.enabled = socket.identifier not in split

    def control(self, path: str, /) -> Option[ControlSocket]:
        """Finds the socket of a control or of one channel of it, adding it where the stage lets the control vary."""

        def present(identifier: str, /) -> ControlSocket | None:
            return next((socket for socket in self.inputs if isinstance(socket, ControlSocket) and socket.identifier == identifier), None)

        if present(path) is None:
            whole = path if path in self.controls or not path.endswith("]") else path.rpartition("[")[0]
            seq.iter(lambda held: self.arrange_sockets(held, shown=(whole,)))(self.outline.to_list())
            if whole != path:
                seq.iter(lambda socket: setattr(socket, "split", True))(option.of_optional(present(whole)).to_list())
        return option.of_optional(present(path))

    def hide_control(self, path: str, /) -> None:
        """Removes the socket of a control and of its channels, so the control holds its own value."""
        gone = tuple(socket for socket in self.inputs if isinstance(socket, ControlSocket) and (socket.identifier == path or socket.identifier.startswith(f"{path}[")))
        seq.iter(self.inputs.remove)(gone)

    # --- [INTERFACE]

    @override
    def insert_link(self, link: bpy.types.NodeLink) -> None:
        match link.to_socket:
            case ControlSocket() as socket if link.to_node == self:
                socket.begin()
            case _:
                pass

    @override
    def draw_label(self) -> str:
        return label(self.stage) or self.bl_label

    @override
    def draw_buttons(self, context: bpy.types.Context, layout: bpy.types.UILayout) -> None:
        layout.prop(self, "base", text="")
        seq.iter(lambda slot: draw_picture(layout, context, slot))(self.pictures)
        seq.iter(lambda held: draw_strokes(layout, held))(self.strokes)
        if self.is_field:
            layout.prop(self, "title", text="", icon="GROUP", placeholder="Name to share it")
            shown = {socket.identifier for socket in self.inputs}
            seq.iter(lambda path: draw_value(layout, self, path, label(path)))(path for held in self.outline.to_list() for path in held.controls if path not in shown)

    @override
    def draw_buttons_ext(self, context: bpy.types.Context, layout: bpy.types.UILayout) -> None:
        draw_stage(layout, context, self)


class GroupNode(DesignNode, bpy.types.Node):
    """A shared design laid as one node. Its named fields are inputs, and everything else follows the design wherever it is used.

    Blender gives a group node sockets in its own kinds of tree alone, so this one arranges them itself.
    """

    bl_idname = "MaterialDesignGroup"
    bl_label = "Material Design Group"
    bl_icon = "NODETREE"
    bl_width_default = 240.0
    node_tree: Annotated[
        bpy.types.NodeTree | None,
        bpy.props.PointerProperty(
            name="Design",
            description="Design laid here, which every node that lays it follows",
            type=bpy.types.NodeTree,
            poll=lambda node, tree: isinstance(tree, MeasuredTree) and not tree.lays(node.id_data),
            update=lambda node, _context: node.arrange(),
        ),
    ]
    times: Annotated[int, bpy.props.IntProperty(name="Repeat", description="Times the design is laid over itself", min=1, soft_max=24, default=1)]
    counter: Annotated[
        str,
        bpy.props.StringProperty(
            name="Pass Number",
            description="Input that counts the passes from 1",
            search=lambda node, _context, _text: tuple(socket.name for socket in node.inputs if isinstance(socket, InputSocket) and socket.offered),
        ),
    ]

    @property
    def fields(self) -> Mapping[str, StageNode]:
        """Named fields of the shared design, by the input each one stands behind."""
        held = (node for node in self.node_tree.nodes if isinstance(node, StageNode) and node.input_number) if self.node_tree is not None else ()
        return {input_identifier(node): node for node in sorted(held, key=lambda node: node.input_number)}

    # --- [CONTENT]

    @override
    def init(self, context: bpy.types.Context) -> None:
        _sockets(self.inputs, {"on": (SURFACE, "Surface")})
        _sockets(self.outputs, {"out": (SURFACE, "Surface")})

    def arrange(self) -> None:
        """Brings the inputs to the named fields of the shared design, keeping the link and value of each one that is still there.

        Without its design, as where a library is missing, the node stays as it is.
        """
        tree = self.node_tree
        if isinstance(tree, MeasuredTree) and not tree.is_missing:
            names = tree.names
            _sockets(self.inputs, {"on": (SURFACE, "Surface"), **{identifier: (INPUT, names[field]) for identifier, field in self.fields.items()}})

    @property
    def varied(self) -> Mapping[str, Value]:
        """Values held here in place of those of the shared design, by the name of the input."""
        return {socket.name: value for socket in self.inputs if isinstance(socket, InputSocket) and (value := socket.value) is not None}

    def vary(self, values: Mapping[str, Value | None], /) -> Outcome[None]:
        """Holds values here for inputs by their names, in the units of the listing. `None` gives an input back to the shared design.

        Returns:
            Nothing, or a fault naming the inputs the design does not offer, with every value as it was.
        """
        offered = {socket.name: (socket, field) for socket in self.inputs if isinstance(socket, InputSocket) and socket.offered and (field := socket.field) is not None}
        unknown = tuple(name for name in values if name not in offered)
        if unknown:
            return Error(Fault.of(Reason.OUTSIDE, self, unknown, member=tuple(offered)))
        for name, value in values.items():
            socket, field = offered[name]
            socket.varied = value is not None
            if value is not None:
                field.hold_on(socket.held, socket.offered, value)
        return Ok(None)

    # --- [INTERFACE]

    @override
    def draw_label(self) -> str:
        return self.node_tree.name if self.node_tree is not None else self.bl_label

    @override
    def draw_buttons(self, context: bpy.types.Context, layout: bpy.types.UILayout) -> None:
        layout.template_ID(self, "node_tree")

    @override
    def draw_buttons_ext(self, context: bpy.types.Context, layout: bpy.types.UILayout) -> None:
        layout.use_property_split = True
        layout.prop(self, "times")
        counted = layout.row()
        counted.active = self.times > 1
        counted.prop(self, "counter")


class OutputNode(DesignNode, bpy.types.Node):
    """Surface a design ends in, and the one its relief is measured on."""

    bl_idname = "MaterialDesignOutput"
    bl_label = "Material Design Output"

    @override
    def init(self, context: bpy.types.Context) -> None:
        _sockets(self.inputs, {"surface": (SURFACE, "Surface"), "relief": (SURFACE, "Measured Relief")})


# --- [SETTINGS]


class StageSettings(NodeSettings, frozen=True, kw_only=True):
    """What a stage node holds beside its links, in the units of the listing.

    `author` names the controls somebody set, while the rest follow a newly chosen preset. Unstated, those are the
    ones that differ from today's presets.
    """

    stage: str
    base: str = ""
    source: str = ""
    values: Mapping[str, Value] = {}
    author: frozenset[str] | None = None
    entries: Mapping[str, Mapping[str, str]] = {}
    sizes: Mapping[str, int] | None = None
    drawn: Mapping[str, tuple[bpy.types.Object, bool]] = {}
    pictures: Mapping[str, bpy.types.Image | str] = {}
    answers: Mapping[str, Mapping[str, object]] = {}

    @classmethod
    def of(cls, node: StageNode, /) -> Self:
        """Reads a live node, with the answers of the controls that follow a field."""
        controls = node.outline.map(lambda held: held.controls).default_value({})
        entries = ((entry.name, {key: text for key, text in (("name", entry.title), ("base", entry.base), ("source", entry.source)) if text}) for entry in node.entries)
        followed = (socket for socket in node.inputs if isinstance(socket, ControlSocket) and socket.is_linked)
        return cls(
            stage=node.stage,
            base=node.base,
            source=node.source,
            values={path: control_value(control, node.controls[path], node.unit) for path, control in controls.items() if path in node.controls},
            author=frozenset(path for path in controls if not is_usual(node.controls, path)),
            entries={path: entry for path, entry in entries if entry},
            sizes={held.name: held.size for held in node.lists if not held.drawn},
            drawn={held.name: (held.drawn, held.relative) for held in node.lists if held.drawn},
            pictures={slot.name: held for slot in node.pictures if (held := slot.held) is not None},
            answers={**{socket.identifier: socket.answer for socket in followed}, **{response.name: response.answer for response in node.responses if response.answer}},
        )

    def document(self, following: Mapping[str, object], supplied: Mapping[str, object], /, *, paused: frozenset[str] = frozenset(), marked: bool = False) -> Mapping[str, object]:
        """States the stage as a design does.

        `following` holds what each control follows, `paused` those of them that keep it for later, and
        `supplied` what fills pictures and lists. `marked` adds which controls somebody set, for a
        library that tells them from the preset.

        Returns:
            The record, with nested records and lists under their paths.
        """

        def followed(path: str, value: Value | None, /) -> object:
            own = {} if value is None else {"value": value}
            return {"field": following[path], **self.answers.get(path, {}), **own, **({"follows": False} if path in paused else {})} if path in following else value

        def control(path: str, value: Value, /) -> object:
            lanes = [followed(f"{path}[{lane}]", part) for lane, part in enumerate(value)] if isinstance(value, tuple) else value
            return followed(path, value) if path in following else lanes

        guides = (path for path in following if path not in self.values and path.rpartition("[")[0] not in self.values)
        responses = ((path, answer) for path, answer in self.answers.items() if path not in following and path not in self.values)
        rows = (
            *(((*path_steps(path), key), text) for path, entry in self.entries.items() for key, text in entry.items()),
            *((path_steps(path), held) for path, held in supplied.items()),
            *((path_steps(path), followed(path, None)) for path in guides),
            *((path_steps(path), answer) for path, answer in responses),
            *((path_steps(path), control(path, value)) for path, value in self.values.items()),
        )
        noted = {"stated": sorted({*(self.author or ()), *following})} if marked and self.base else {}
        head = {"stage": self.stage, **({"base": self.base} if self.base else {}), **({"source": self.source} if self.source else {}), **noted}
        return {**head, **msgspec.convert(nested(rows), dict[str, object])}

    @override
    def holds(self, live: bpy.types.Node, _namespace: str, /) -> Outcome[bool]:
        if not isinstance(live, StageNode):
            return Ok(False)
        held = StageSettings.of(live)
        unstated = {name: None for name in ("author", "sizes") if getattr(self, name) is None}
        return Ok(msgspec.structs.replace(held, **unstated) == self)

    @override
    def apply(self, live: bpy.types.Node, _namespace: str, _scope: ExitStack | None, rollback: ExitStack, /) -> Outcome[None]:
        if isinstance(live, StageNode) and live.stage:
            rollback.callback(StageSettings.of(live).write, live)
        return bpy_call(live, self.write, live)

    def write(self, node: bpy.types.Node, /) -> None:
        """Gives a node these settings in one pass, its sockets and links kept where the stage stays the same."""
        if not isinstance(node, StageNode):
            raise TypeError(node)
        with writing():
            if node.stage != self.stage:
                node.stage = self.stage
                seq.iter(lambda rows: rows.clear())((node.entries, node.lists, node.pictures, node.responses))
                node.controls.id_properties_clear()
            node.base, node.source = self.base, self.source
            seq.iter(lambda held: self._fill(node, *held))((stage, listing) for listing in node.listing().to_option().to_list() for stage in node.listed.to_list())
            node.settled = node.signature
        channels = frozenset(path.rpartition("[")[0] for path in self.answers if path not in node.controls)
        for held in node.outline.to_list():
            node.arrange_sockets(held, shown=(*self.answers, *channels))
        for path in tuple(socket.identifier for socket in node.inputs if isinstance(socket, ControlSocket) and socket.split != (socket.identifier in channels)):
            seq.iter(lambda socket, path=path: setattr(socket, "split", path in channels))(node.control(path).to_list())
        for socket in node.inputs:
            if isinstance(socket, ControlSocket) and socket.identifier in self.answers:
                socket.respond(self.answers[socket.identifier])

    def _fill(self, node: StageNode, stage: Stage, listing: Listing, /) -> None:
        sizes = dict(preset_sizes(stage, listing, self.base)) if self.sizes is None else self.sizes
        held = outline(stage, listing, tuple(sizes.items()))
        node.arrange_rows(held)
        for entry in node.entries:
            texts = self.entries.get(entry.name, {})
            entry.title, entry.base, entry.source = (texts.get(key, "") for key in ("name", "base", "source"))
        for listed in node.lists:
            listed.size = sizes.get(listed.name, 0)
            listed.drawn, listed.relative = self.drawn.get(listed.name, (None, False))
        for slot in node.pictures:
            picture = self.pictures.get(slot.name)
            slot.image, slot.attribute = (None, picture) if isinstance(picture, str) else (picture, "")
        for response in node.responses:
            response.respond(self.answers.get(response.name, {}))
        usual = held.usual(node.bases)
        for path, control in held.controls.items():
            value = node.plain(self.values.get(path, usual[path]))
            hold(node.controls, path, control, value, node.plain(usual[path]) if self.author is None or path in self.author else value, node.unit)


class GroupSettings(NodeSettings, frozen=True, kw_only=True):
    """What a node holds that lays a shared design, `values` by the name of the input each one varies."""

    tree: bpy.types.NodeTree | None
    values: Mapping[str, Value] = {}
    times: int = 1
    counter: str = ""

    @classmethod
    def of(cls, node: GroupNode, /) -> Self:
        """Reads a live node."""
        return cls(tree=node.node_tree, values=node.varied, times=node.times, counter=node.counter)

    @override
    def holds(self, live: bpy.types.Node, _namespace: str, /) -> Outcome[bool]:
        return Ok(isinstance(live, GroupNode) and GroupSettings.of(live) == self)

    @override
    def apply(self, live: bpy.types.Node, _namespace: str, _scope: ExitStack | None, rollback: ExitStack, /) -> Outcome[None]:
        if isinstance(live, GroupNode):
            rollback.callback(GroupSettings.of(live).write, live)
        return bpy_call(live, self.write, live)

    def write(self, node: bpy.types.Node, /) -> None:
        """Lays the design on a node, whose inputs follow the design except for the values stated here."""
        if not isinstance(node, GroupNode):
            raise TypeError(node)
        if node.node_tree != self.tree:
            node.node_tree = self.tree
        node.times, node.counter = self.times, self.counter
        node.arrange()
        node.vary({socket.name: self.values.get(socket.name) for socket in node.inputs if isinstance(socket, InputSocket) and socket.offered})


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [ROWS]


@contextmanager
def writing() -> Generator[None]:
    """Keeps property callbacks from refreshing a node while several of its properties change together."""
    token = _WRITING.set(True)
    try:
        yield
    finally:
        _WRITING.reset(token)


def input_identifier(field: StageNode, /) -> str:
    """Socket a named field stands behind on every node that lays its design."""
    return f"input_{field.input_number}"


def _stage_of(part: bpy.types.PropertyGroup | bpy.types.NodeSocket, /) -> Option[StageNode]:
    """Finds the stage node a socket or a property group belongs to."""
    owners = (part.node,) if isinstance(part, bpy.types.NodeSocket) else reversed(part.rna_ancestors())
    return option.of_optional(next((owner for owner in owners if isinstance(owner, StageNode)), None))


def _refreshed(part: bpy.types.PropertyGroup | bpy.types.NodeSocket, /) -> None:
    if not _WRITING.get():
        seq.iter(StageNode.refresh)(_stage_of(part).to_list())


def _rows[G: bpy.types.PropertyGroup](rows: PropertyCollection[G], names: Iterable[str], /) -> None:
    """Keeps one row for each name in their order, and drops the rest."""
    wanted = tuple(dict.fromkeys(names))
    held = [row.name for row in rows]
    for index in reversed(range(len(held))):
        if held[index] not in wanted:
            rows.remove(index)
            del held[index]
    for index, name in enumerate(wanted):
        if name not in held:
            rows.add().name = name
            held.append(name)
        if held[index] != name:
            at = held.index(name)
            rows.move(at, index)
            held.insert(index, held.pop(at))


def _sockets(sockets: bpy.types.NodeInputs | bpy.types.NodeOutputs, wanted: Mapping[str, tuple[str, str]], /) -> None:
    """Brings sockets to the wanted classes and names in order, keeping those already there with their links."""
    seq.iter(sockets.remove)(tuple(socket for socket in sockets if socket.identifier not in wanted or socket.bl_idname != wanted[socket.identifier][0]))
    for socket in sockets:
        if socket.name != wanted[socket.identifier][1]:
            socket.name = wanted[socket.identifier][1]
    held = [socket.identifier for socket in sockets]
    for index, (identifier, (kind, name)) in enumerate(wanted.items()):
        if identifier not in held:
            sockets.new(kind, name, identifier=identifier).hide_value = True
            held.append(identifier)
        if held[index] != identifier:
            at = held.index(identifier)
            sockets.move(at, index)
            held.insert(index, held.pop(at))


# --- [DRAWING]


def draw_value(layout: bpy.types.UILayout, node: StageNode, identifier: str, text: str, /) -> None:
    """Draws a control, or one channel of it, as the property that holds it."""
    path, _, lane = identifier.removesuffix("]").rpartition("[")
    whole = identifier in node.controls
    if whole or path in node.controls:
        layout.prop(node.controls, f'["{bpy.utils.escape_identifier(identifier if whole else path)}"]', index=-1 if whole else int(lane), text=text, translate=False)
    else:
        layout.label(text=text, translate=False)


def draw_answer(layout: bpy.types.UILayout, answer: Answering, /) -> None:
    """Draws how a control answers its field: how it reads and blends, then each point in the units of both."""
    seq.iter(lambda name: layout.prop(answer.held, f'["{name}"]', text=label(name), translate=False))(name for name in answer.choices if name in answer.held)
    layout.prop(answer, "points")
    for knot in answer.knots:
        row = layout.row(align=True)
        row.prop(knot, '["at"]', text="")
        row.prop(knot, '["value"]', text="")


def draw_picture(layout: bpy.types.UILayout, context: bpy.types.Context, slot: MaterialDesignPicture, /) -> None:
    """Draws the image of a slot beside the attribute that can stand in its place."""
    layout.template_ID(slot, "image", new="image.new", open="image.open")
    match context.active_object:
        case bpy.types.Object(data=bpy.types.Mesh() as mesh):
            layout.prop_search(slot, "attribute", mesh, "attributes", text="")
        case _:
            layout.prop(slot, "attribute", text="")


def draw_strokes(layout: bpy.types.UILayout, held: MaterialDesignList, /) -> None:
    """Draws the object whose curves fill a list of places."""
    layout.prop(held, "drawn", text="")
    if held.drawn:
        layout.prop(held, "relative")


def draw_stage(layout: bpy.types.UILayout, context: bpy.types.Context, node: StageNode, beside: Callable[[bpy.types.UILayout, str], None] = lambda _layout, _path: None, /) -> None:
    """Draws every control of a stage under the record it belongs to, `beside` adding buttons to the row of each control that can follow a field and under each picture."""
    layout.use_property_split = True
    seq.iter(lambda name: layout.prop(node, name))((*(("title",) if node.is_field else ()), "base", "source"))
    for slot in node.pictures:
        draw_picture(layout, context, slot)
        beside(layout, slot.name)
    sockets = {socket.identifier: socket for socket in node.inputs if isinstance(socket, ControlSocket)}
    entries, lists, responses = ({row.name: row for row in rows} for rows in (node.entries, node.lists, node.responses))
    strokes = frozenset(held.name for held in node.strokes)

    def control(within: bpy.types.UILayout, held: Outline, path: str, title: str, /) -> None:
        row, socket, listed = within.row(align=True), sockets.get(path), held.controls.get(path)
        if socket is not None and (socket.is_linked or socket.split):
            row.label(text=title, translate=False)
        else:
            draw_value(row, node, path, title)
        if listed is None or listed.varies:
            if listed is not None and listed.lanes > 1 and socket is not None:
                row.prop(socket, "split", text="", icon="MOD_EXPLODE")
            beside(row, path)
        if socket is not None and socket.is_linked:
            draw_answer(within.column(align=True), socket)
        if socket is not None and socket.split:
            seq.iter(lambda lane: control(within, held, f"{path}[{lane}]", f"{title} {lane + 1}"))(range(len(node.controls[path])))

    def record(within: bpy.types.UILayout, held: Outline, place: str, rows: tuple[tuple[tuple[str | int, ...], str], ...], /) -> None:
        for path, listed in lists.items():
            around, _, name = path.rpartition(".")
            if around == place and path in strokes:
                draw_strokes(within, listed)
            elif around == place:
                within.prop(listed, "size", text=label(name), translate=False)
        for step, group in groupby(rows, key=lambda row: row[0][0]):
            inner = tuple((steps[1:], path) for steps, path in group)
            path = f"{place}[{step}]" if isinstance(step, int) else f"{place}.{step}" if place else step
            title = str(step + 1) if isinstance(step, int) else label(step)
            if inner[0][0] == () and path not in responses:
                control(within, held, path, title)
                continue
            header, body = within.panel(f"{node.name}.{path}", default_closed=True)
            entry = entries.get(path)
            header.label(text=title if entry is None or not entry.title else entry.title, translate=False)
            if body is not None and path in responses:
                draw_answer(body, responses[path])
            elif body is not None:
                seq.iter(lambda name, entry=entry, body=body: body.prop(entry, name))(("title", "base") if entry is not None else ())
                record(body, held, path, inner)

    for held in node.outline.to_list():
        record(layout, held, "", tuple((path_steps(path), path) for path in (*held.guides, *held.responses, *held.controls)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["GroupNode", "StageNode"]
