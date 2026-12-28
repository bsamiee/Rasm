"""Stages and fields of a material design as Blender nodes, every value and answer held on the node."""

from collections.abc import Callable, Collection, Iterable, Mapping
from contextlib import ExitStack
from functools import partial
from itertools import groupby
from typing import Annotated, ClassVar, override, Self

import bpy
from expression import Ok, Option, option, Some
from expression.collections import seq
import msgspec

from rasm.addons.lifecycle.identity import Identity
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.rna.enums import EnumItem, items_or_none
from rasm.datablocks.rna.structs import PropertyCollection
from rasm.materials.designs.controls import control_value, hold, is_usual, list_size, nested, Outline, outline, path_steps
from rasm.nodes.graphs.content import NodeSettings
from rasm.records.faults import Outcome
from rasm.records.names import label
from rasm.textures.materials.listing import Control, Listing, Role, Stage, Value

# --- [TYPES] ----------------------------------------------------------------------------


class DesignClasses(msgspec.Struct, frozen=True, kw_only=True):
    """Names one extension registers its design trees, nodes and sockets under, and the listing they read."""

    namespace: str
    listing: Callable[[], Outcome[Listing]]
    tree: str
    stage: str
    output: str
    surface: str
    field: str
    control: str

    @classmethod
    def of(cls, identity: Identity, listing: Callable[[], Outcome[Listing]], /) -> Self:
        """Derives every name from the extension that registers them."""
        return cls(
            namespace=identity.manifest.id,
            listing=listing,
            tree=identity.name(bpy.types.NodeTree, "material_design"),
            stage=identity.name(bpy.types.Node, "design_stage"),
            output=identity.name(bpy.types.Node, "design_output"),
            surface=identity.name(bpy.types.NodeSocket, "design_surface"),
            field=identity.name(bpy.types.NodeSocket, "design_field"),
            control=identity.name(bpy.types.NodeSocket, "design_control"),
        )

    def cases(self, enumeration: str, /) -> Mapping[str, int]:
        """Choices the native declarations give an enumeration, by name."""
        return self.listing().map(lambda listing: listing.interface.cases.get(enumeration, {})).default_value({})

    @property
    def most_points(self) -> int | None:
        """Points the native record of an answer has room for, none where the listing lacks it."""

        def room(listing: Listing, /) -> int | None:
            record = listing.interface.records.get("field_response")
            return None if record is None else record.members["knots"].count

        return self.listing().map(room).default_value(None)

    def menu(self, enumeration: str, /) -> tuple[EnumItem, ...]:
        """Menu of an enumeration, each item under its native number."""
        return items_or_none(tuple((name, label(name), "", "NONE", number) for name, number in self.cases(enumeration).items()))


class MeasuredTree(bpy.types.NodeTree):
    """Node tree that states how many meters one of its lengths stands for."""

    unit: Annotated[float, bpy.props.FloatProperty(name="Meters per Unit", default=1.0, min=1e-9, options={"HIDDEN"})]


# --- [GROUPS]


class ControlValues(bpy.types.PropertyGroup):
    """Values of a node's controls by their paths."""


class RecordEntry(bpy.types.PropertyGroup):
    """Name, preset and source of a record inside a stage, listed under its path."""

    title: Annotated[str, bpy.props.StringProperty(name="Name")]
    base: Annotated[
        str,
        bpy.props.StringProperty(
            name="Preset",
            search=lambda entry, _context, _text: _presets(stage_of(entry).map(lambda node: node.preset_sources(entry.name)).default_value({})),
            update=lambda entry, _context: _refreshed(entry),
        ),
    ]
    source: Annotated[str, bpy.props.StringProperty(name="Source")]


class ListSize(bpy.types.PropertyGroup):
    """Entries a list of a stage holds, listed under its path."""

    size: Annotated[int, bpy.props.IntProperty(name="Entries", min=0, soft_max=16, update=lambda held, _context: _refreshed(held))]


class PictureSlot(bpy.types.PropertyGroup):
    """Picture of a stage: a Blender image, or an attribute painted on the mesh."""

    image: Annotated[bpy.types.Image | None, bpy.props.PointerProperty(name="Image", type=bpy.types.Image)]
    attribute: Annotated[str, bpy.props.StringProperty(name="Attribute", description="Attribute of the baked mesh, read in place of the image")]

    @property
    def held(self) -> bpy.types.Image | str | None:
        """Image or attribute name the slot reads."""
        return self.attribute or self.image


class Knot(bpy.types.PropertyGroup):
    """Point of an answer, `at` in the unit of the field and `value` in the unit of the control."""


# --- [SOCKETS]


class FlowSocket(bpy.types.NodeSocket):
    """Surface or field passed from one node to the next."""

    @override
    def draw(self, _context: bpy.types.Context, layout: bpy.types.UILayout, _node: bpy.types.Node, text: str) -> None:
        layout.label(text=text)


class ControlSocket(bpy.types.NodeSocket):
    """Control of a stage, with its own answer to the field it follows."""

    bl_label = "Control"
    classes: ClassVar[DesignClasses]
    knots: Annotated[PropertyCollection[Knot], bpy.props.CollectionProperty(type=Knot, name="Points")]
    points: Annotated[
        int,
        bpy.props.IntProperty(name="Points", description="Points of the answer. None passes the field through, one is a constant", min=0, soft_max=8, update=lambda socket, _context: socket.resize()),
    ]
    blend: Annotated[str, bpy.props.EnumProperty(name="Blend", description="Way between two points", items=lambda socket, _context: socket.classes.menu("field_blend"))]
    lane: Annotated[str, bpy.props.EnumProperty(name="Channel", description="Channel of the field", items=lambda socket, _context: socket.classes.menu("field_lane"))]
    reach: Annotated[str, bpy.props.EnumProperty(name="Read", description="Where the field is read", items=lambda socket, _context: socket.classes.menu("field_reach"))]
    split: Annotated[bool, bpy.props.BoolProperty(name="Separate Channels", description="Let each channel follow a field of its own", update=lambda socket, _context: _refreshed(socket))]

    @property
    def address(self) -> Option[tuple["StageNode", Control, int | None]]:
        """Node, control and channel the socket stands for, none for a guide."""

        def found(node: "StageNode", /) -> tuple["StageNode", Control, int | None] | None:
            path, _, lane = self.identifier.removesuffix("]").rpartition("[")
            held = node.outline.map(lambda listed: listed.controls).default_value({})
            if self.identifier in held:
                return node, held[self.identifier], None
            return (node, msgspec.structs.replace(held[path], lanes=1, color=False), int(lane)) if path in held else None

        return stage_of(self).bind(lambda node: option.of_optional(found(node)))

    # --- [ANSWER]

    @property
    def answer(self) -> Mapping[str, object]:
        """Answer to the field in the form a design states it, the field itself left out."""
        cases = self.classes.cases

        def lane(name: str, /) -> object:
            number = cases("field_lane")[name]
            return number if number < 4 else name

        points = [[knot["at"], self._stated(knot)] for knot in self.knots]
        named = {"blend": self.blend, "reach": self.reach}
        return {
            **({"knots": points} if points else {}),
            **{key: name for key, name in named.items() if name in cases(f"field_{key}")},
            **({"lane": lane(self.lane)} if self.lane in cases("field_lane") else {}),
        }

    def respond(self, answer: Mapping[str, object], /) -> None:
        """Holds the answer a design states for the control."""
        stated = msgspec.convert(answer.get("knots", ()), tuple[tuple[float, Value], ...])
        self.knots.clear()
        for at, value in stated:
            self._point(at, value)
        self.points = len(stated)
        for key in ("blend", "lane", "reach"):
            names = tuple(self.classes.cases(f"field_{key}"))
            match answer.get(key):
                case int() as number:
                    setattr(self, key, names[number])
                case str() as name:
                    setattr(self, key, name)
                case _:
                    self.property_unset(key)

    def resize(self) -> None:
        """Adds points past the last one across the usual range of the control, or drops the last ones."""

        def usual(control: Control, index: int, share: float, /) -> Value:
            if control.cases:
                return control.cases[min(index, len(control.cases) - 1)].name
            least, most = control.usual_least or 0.0, 1.0 if control.usual_most is None else control.usual_most
            level = least + (most - least) * share
            return (level,) * control.lanes if control.lanes > 1 else level

        limit = self.classes.most_points
        if limit is not None and self.points > limit:
            self.points = limit
            return
        for index in range(len(self.knots), self.points):
            share = index / max(1, self.points - 1)
            self._point(share, self.address.map(lambda found, index=index, share=share: usual(found[1], index, share)).default_value(share))
        for index in reversed(range(self.points, len(self.knots))):
            self.knots.remove(index)

    def _point(self, at: float, value: Value, /) -> None:
        knot = self.knots.add()
        knot["at"] = float(at)
        match self.address:
            case Some((node, control, _)):
                hold(knot, "value", control, value, value, node.unit)
            case _:
                knot["value"] = value

    def _stated(self, knot: Knot, /) -> Value:
        return self.address.map(lambda found: control_value(found[1], knot["value"], found[0].unit)).default_with(lambda: float(knot["value"]))

    # --- [INTERFACE]

    @override
    def draw(self, _context: bpy.types.Context, layout: bpy.types.UILayout, node: bpy.types.Node, text: str) -> None:
        column = layout.column(align=True)
        if self.is_linked:
            row = column.row(align=True)
            row.prop(self, "show_expanded", text="", icon="DOWNARROW_HLT" if self.show_expanded else "RIGHTARROW", emboss=False)
            row.label(text=text, translate=False)
            if self.show_expanded:
                draw_answer(column, self)
        elif isinstance(node, StageNode):
            draw_value(column, node, self.identifier, text)


# --- [NODES]


class StageNode(bpy.types.Node):
    """One stage or field of a material design, with the controls its listing gives it."""

    bl_label = "Material Stage"
    bl_width_default = 240.0
    classes: ClassVar[DesignClasses]
    stage: Annotated[
        str,
        bpy.props.StringProperty(
            name="Stage",
            search=lambda node, _context, _text: node.classes.listing().map(lambda listing: tuple((name, label(stage.role)) for name, stage in listing.stages.items())).default_value(()),
            update=lambda node, _context: node.restart(),
        ),
    ]
    base: Annotated[str, bpy.props.StringProperty(name="Preset", search=lambda node, _context, _text: _presets(node.preset_sources("")), update=lambda node, _context: node.refresh())]
    source: Annotated[str, bpy.props.StringProperty(name="Source", description="Where the values come from")]
    values: Annotated[ControlValues, bpy.props.PointerProperty(type=ControlValues)]
    entries: Annotated[PropertyCollection[RecordEntry], bpy.props.CollectionProperty(type=RecordEntry)]
    sizes: Annotated[PropertyCollection[ListSize], bpy.props.CollectionProperty(type=ListSize)]
    pictures: Annotated[PropertyCollection[PictureSlot], bpy.props.CollectionProperty(type=PictureSlot)]

    @override
    @classmethod
    def poll(cls, node_tree: bpy.types.NodeTree | None) -> bool:
        return node_tree is not None and node_tree.bl_idname == cls.classes.tree

    # --- [LISTING]

    @property
    def listed(self) -> Option[Stage]:
        """The stage as its listing states it, none for one the listing lacks."""
        return self.classes.listing().to_option().bind(lambda listing: option.of_optional(listing.stages.get(self.stage)))

    @property
    def is_field(self) -> bool:
        """Whether controls follow this node, where a stage forms the surface."""
        return self.listed.map(lambda stage: stage.role is Role.FIELD).default_value(value=False)

    @property
    def outline(self) -> Option[Outline]:
        """Controls, records and slots at the present list sizes."""
        sizes = tuple((held.name, held.size) for held in self.sizes)
        return self.listed.bind(lambda stage: self.classes.listing().to_option().map(lambda listing: outline(stage, listing, sizes)))

    @property
    def unit(self) -> float:
        """Meters one length of the node stands for."""
        tree = self.id_data
        return tree.unit if isinstance(tree, MeasuredTree) else 1.0

    def preset_sources(self, path: str, /) -> Mapping[str, str]:
        """Presets of the stage or of a record inside it, with where each comes from."""
        return self.outline.bind(lambda held: option.of_optional(held.parts.get(path))).map(lambda part: {name: preset.source for name, preset in part.bases.items()}).default_value({})

    # --- [CONTENT]

    def restart(self) -> None:
        """Starts a newly chosen stage from its first preset, with the lists that preset holds."""
        for stage in self.listed.to_list():
            seq.iter(lambda rows: rows.clear())((self.entries, self.sizes, self.pictures))
            self.values.id_properties_clear()
            self.base = next(iter(stage.bases), "")
            self.resize(stage.bases[self.base].values if self.base else {})

    def resize(self, paths: Collection[str], /) -> None:
        """Gives every list the entries that paths below it name, lists inside an entry after the one around them."""
        present = {held.name: held.size for held in self.sizes}
        sizes = {path: list_size(paths, path) for held in self.outline.to_list() for path in held.lists}
        changed = {path: size for path, size in sizes.items() if present.get(path, 0) != size}
        for path, size in changed.items():
            _named_row(self.sizes, path).size = size
        if changed:
            self.resize(paths)

    def refresh(self) -> None:
        """Brings values, records, slots and sockets to what the stage holds, keeping each value and link that still has a place."""
        for held in self.outline.to_list():
            kept = {path: control_value(control, self.values[path], self.unit) for path, control in held.controls.items() if not is_usual(self.values, path)}
            present = self.values.keys()
            seq.iter(self.values.pop)(tuple(path for path in present if path not in held.controls))
            _matched(self.entries, tuple(path for path in held.parts if path))
            _matched(self.sizes, held.lists)
            _matched(self.pictures, held.pictures)
            usual = held.usual({"": self.base, **{entry.name: entry.base for entry in self.entries if entry.base}})
            for path, control in held.controls.items():
                hold(self.values, path, control, kept.get(path, usual[path]), usual[path], self.unit)
            self._arrange_sockets(held)

    def _arrange_sockets(self, held: Outline, /) -> None:
        kind, name = (self.classes.field, "Field") if self.is_field else (self.classes.surface, "Surface")
        taken = self.listed.map(lambda stage: stage.surfaces).default_value(0)
        split = frozenset(socket.identifier for socket in self.inputs if isinstance(socket, ControlSocket) and socket.split)
        controls = (
            (identifier, (self.classes.control, title))
            for path in (*held.guides, *(path for path, control in held.controls.items() if control.varies))
            for text in (label(path),)
            for identifier, title in ((path, text), *((f"{path}[{lane}]", f"{text} {lane + 1}") for lane in range(held.controls[path].lanes if path in split else 0)))
        )
        _matched_sockets(self.outputs, {"out": (kind, name)})
        _matched_sockets(self.inputs, {**dict(tuple(zip(("on", "with"), ((kind, name), (kind, "With")), strict=True))[:taken]), **dict(controls)})
        for socket in self.inputs:
            if isinstance(socket, ControlSocket) and socket.identifier in held.controls:
                socket.enabled = socket.identifier not in split

    # --- [INTERFACE]

    @override
    def insert_link(self, link: bpy.types.NodeLink) -> None:
        match link.to_socket:
            case ControlSocket(knots=knots) as socket if link.to_node == self and not len(knots):
                socket.points = 2
            case _:
                pass

    @override
    def draw_label(self) -> str:
        return label(self.stage) or self.bl_label

    @override
    def draw_buttons(self, context: bpy.types.Context, layout: bpy.types.UILayout) -> None:
        layout.prop(self, "base", text="")
        seq.iter(lambda slot: draw_picture(layout, context, slot))(self.pictures)

    @override
    def draw_buttons_ext(self, context: bpy.types.Context, layout: bpy.types.UILayout) -> None:
        draw_stage(layout, context, self)


class OutputNode(bpy.types.Node):
    """Surface a design ends in, and the one its relief is measured on."""

    bl_label = "Material Design Output"
    classes: ClassVar[DesignClasses]

    @override
    @classmethod
    def poll(cls, node_tree: bpy.types.NodeTree | None) -> bool:
        return node_tree is not None and node_tree.bl_idname == cls.classes.tree

    @override
    def init(self, _context: bpy.types.Context) -> None:
        _matched_sockets(self.inputs, {"surface": (self.classes.surface, "Surface"), "relief": (self.classes.surface, "Measured Relief")})


class StageSettings(NodeSettings, frozen=True, kw_only=True):
    """What a stage node holds beside its links, in the units of the listing."""

    stage: str
    base: str = ""
    source: str = ""
    values: Mapping[str, Value] = {}
    entries: Mapping[str, Mapping[str, str]] = {}
    pictures: Mapping[str, bpy.types.Image | str] = {}
    answers: Mapping[str, Mapping[str, object]] = {}

    @classmethod
    def of(cls, node: StageNode, /) -> Self:
        """Reads a live node."""
        controls = node.outline.map(lambda held: held.controls).default_value({})
        stated = ((entry.name, {key: text for key, text in (("name", entry.title), ("base", entry.base), ("source", entry.source)) if text}) for entry in node.entries)
        return cls(
            stage=node.stage,
            base=node.base,
            source=node.source,
            values={path: control_value(control, node.values[path], node.unit) for path, control in controls.items() if path in node.values},
            entries={path: entry for path, entry in stated if entry},
            pictures={slot.name: held for slot in node.pictures if (held := slot.held) is not None},
            answers={socket.identifier: socket.answer for socket in node.inputs if isinstance(socket, ControlSocket) and socket.is_linked},
        )

    def document(self, following: Mapping[str, str], pictures: Mapping[str, object], /) -> Mapping[str, object]:
        """States the stage as a design does, controls in `following` by the field each one follows."""

        def followed(path: str, value: Value | None, /) -> object:
            stated = {} if value is None else {"value": value}
            return {"field": following[path], **self.answers[path], **stated} if path in following else value

        def control(path: str, value: Value, /) -> object:
            lanes = [followed(f"{path}[{lane}]", part) for lane, part in enumerate(value)] if isinstance(value, tuple) else value
            return followed(path, value) if path in following else lanes

        records = ((*path_steps(path), key) for path, entry in self.entries.items() for key in entry)
        texts = (text for entry in self.entries.values() for text in entry.values())
        rows = (
            *zip(records, texts, strict=True),
            *((path_steps(path), picture) for path, picture in pictures.items()),
            *((path_steps(path), followed(path, None)) for path in following if path not in self.values and path.rpartition("[")[0] not in self.values),
            *((path_steps(path), control(path, value)) for path, value in self.values.items()),
        )
        head = {"stage": self.stage, **({"base": self.base} if self.base else {}), **({"source": self.source} if self.source else {})}
        return {**head, **msgspec.convert(nested(rows), dict[str, object])}

    @override
    def holds(self, live: bpy.types.Node, _namespace: str, /) -> Outcome[bool]:
        return Ok(isinstance(live, StageNode) and StageSettings.of(live) == self)

    @override
    def apply(self, live: bpy.types.Node, _namespace: str, _scope: Option[ExitStack], rollback: ExitStack, /) -> Outcome[None]:
        if isinstance(live, StageNode) and live.stage:
            rollback.callback(StageSettings.of(live).write, live)
        return bpy_call(live, self.write, live)

    def write(self, node: bpy.types.Node, /) -> None:
        """Gives a node these settings, its sockets and links kept where the stage stays the same."""
        if not isinstance(node, StageNode):
            raise TypeError(node)
        if node.stage != self.stage:
            node.stage = self.stage
        node.base, node.source = self.base, self.source
        node.resize(self.values)
        for entry in node.entries:
            stated = self.entries.get(entry.name, {})
            entry.title, entry.base, entry.source = (stated.get(key, "") for key in ("name", "base", "source"))
        node.refresh()
        for held in node.outline.to_list():
            usual = held.usual({"": self.base, **{path: entry["base"] for path, entry in self.entries.items() if "base" in entry}})
            for path, control in held.controls.items():
                hold(node.values, path, control, self.values.get(path, usual[path]), usual[path], node.unit)
        for slot in node.pictures:
            picture = self.pictures.get(slot.name)
            slot.image, slot.attribute = (None, picture) if isinstance(picture, str) else (picture, "")
        lanes = frozenset(path.rpartition("[")[0] for path in self.answers)
        whole = tuple(socket for socket in node.inputs if isinstance(socket, ControlSocket) and socket.identifier in node.values)
        for socket in whole:
            if socket.split != (socket.identifier in lanes):
                socket.split = socket.identifier in lanes
        for socket in node.inputs:
            if isinstance(socket, ControlSocket) and socket.identifier in self.answers:
                socket.respond(self.answers[socket.identifier])


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [ROWS]


def stage_of(part: bpy.types.PropertyGroup | bpy.types.NodeSocket, /) -> Option[StageNode]:
    """Finds the stage node a socket or a property group belongs to."""
    owners = (part.node,) if isinstance(part, bpy.types.NodeSocket) else reversed(part.rna_ancestors())
    return option.of_optional(next((owner for owner in owners if isinstance(owner, StageNode)), None))


def _refreshed(part: bpy.types.PropertyGroup | bpy.types.NodeSocket, /) -> None:
    seq.iter(StageNode.refresh)(stage_of(part).to_list())


def _presets(sources: Mapping[str, str], /) -> tuple[tuple[str, str], ...]:
    return tuple(sources.items())


def _named_row[G: bpy.types.PropertyGroup](rows: PropertyCollection[G], name: str, /) -> G:
    held = next((row for row in rows if row.name == name), None)
    if held is None:
        held = rows.add()
        held.name = name
    return held


def _matched[G: bpy.types.PropertyGroup](rows: PropertyCollection[G], names: Iterable[str], /) -> None:
    """Keeps one row for each name and drops the rest."""
    wanted = dict.fromkeys(names)
    seq.iter(rows.remove)(tuple(index for index, row in reversed(tuple(enumerate(rows))) if row.name not in wanted))
    seq.iter(lambda name: _named_row(rows, name))(wanted)


def _matched_sockets(sockets: bpy.types.NodeInputs | bpy.types.NodeOutputs, wanted: Mapping[str, tuple[str, str]], /) -> None:
    """Brings sockets to the wanted classes and names in order, keeping those already there with their links."""
    seq.iter(sockets.remove)(tuple(socket for socket in sockets if socket.identifier not in wanted or socket.bl_idname != wanted[socket.identifier][0]))
    for index, (identifier, (kind, name)) in enumerate(wanted.items()):
        position = next((at for at, socket in enumerate(sockets) if socket.identifier == identifier), None)
        if position is None:
            made = sockets.new(kind, name, identifier=identifier)
            made.hide, made.hide_value = isinstance(made, ControlSocket), True
            position = len(sockets) - 1
        if position != index:
            sockets.move(position, index)


# --- [DRAWING]


def draw_value(layout: bpy.types.UILayout, node: StageNode, identifier: str, text: str, /) -> None:
    """Draws a control, or one channel of it, as the property that holds it."""
    path, _, lane = identifier.removesuffix("]").rpartition("[")
    whole = identifier in node.values
    if whole or path in node.values:
        layout.prop(node.values, f'["{bpy.utils.escape_identifier(identifier if whole else path)}"]', index=-1 if whole else int(lane), text=text, translate=False)
    else:
        layout.label(text=text, translate=False)


def draw_answer(layout: bpy.types.UILayout, socket: ControlSocket, /) -> None:
    """Draws how a control answers its field: channel, place and blend, then each point in the units of both."""
    choices = tuple(name for name in ("lane", "reach", "blend") if socket.classes.cases(f"field_{name}"))
    seq.iter(lambda name: layout.prop(socket, name))(choices)
    layout.prop(socket, "points")
    for knot in socket.knots:
        row = layout.row(align=True)
        row.prop(knot, '["at"]', text="")
        row.prop(knot, '["value"]', text="")


def draw_picture(layout: bpy.types.UILayout, context: bpy.types.Context, slot: PictureSlot, /) -> None:
    """Draws the image of a slot beside the attribute that can stand in its place."""
    layout.template_ID(slot, "image", new="image.new", open="image.open")
    match context.active_object:
        case bpy.types.Object(data=bpy.types.Mesh() as mesh):
            layout.prop_search(slot, "attribute", mesh, "attributes", text="")
        case _:
            layout.prop(slot, "attribute", text="")


def draw_stage(layout: bpy.types.UILayout, context: bpy.types.Context, node: StageNode, beside: Callable[[bpy.types.UILayout, ControlSocket], None] = lambda _layout, _socket: None, /) -> None:
    """Draws every control of a stage under the record it belongs to, `beside` adding buttons to the row of each."""
    layout.use_property_split = True
    layout.prop(node, "base")
    layout.prop(node, "source")
    seq.iter(lambda slot: draw_picture(layout, context, slot))(node.pictures)
    sockets = {socket.identifier: socket for socket in node.inputs if isinstance(socket, ControlSocket)}
    entries = {entry.name: entry for entry in node.entries}

    def control(within: bpy.types.UILayout, identifier: str, title: str, /) -> None:
        row, socket = within.row(align=True), sockets.get(identifier)
        if socket is None or not (socket.is_linked or socket.split):
            draw_value(row, node, identifier, title)
        else:
            row.label(text=title, translate=False)
        if socket is not None:
            seq.iter(lambda found: row.prop(socket, "split", text="", icon="MOD_EXPLODE") if found[1].lanes > 1 else None)(socket.address.to_list())
            beside(row, socket)
            row.prop(socket, "hide", text="", icon="HIDE_ON" if socket.hide else "HIDE_OFF", emboss=False)
            if socket.is_linked:
                draw_answer(within.column(align=True), socket)
            if socket.split:
                seq.iter(lambda lane: control(within, f"{identifier}[{lane}]", f"{title} {lane + 1}"))(range(len(node.values[identifier])))

    def record(within: bpy.types.UILayout, place: str, rows: tuple[tuple[tuple[str | int, ...], str], ...], /) -> None:
        for size in node.sizes:
            around, _, name = size.name.rpartition(".")
            if around == place:
                within.prop(size, "size", text=label(name), translate=False)
        for step, group in groupby(rows, key=lambda row: row[0][0]):
            held = tuple((steps[1:], path) for steps, path in group)
            path = f"{place}[{step}]" if isinstance(step, int) else f"{place}.{step}" if place else step
            title = str(step + 1) if isinstance(step, int) else label(step)
            match held:
                case (((), identifier),):
                    control(within, identifier, title)
                case _:
                    header, body = within.panel(f"{node.name}.{path}", default_closed=True)
                    entry = entries.get(path)
                    header.label(text=title if entry is None or not entry.title else entry.title, translate=False)
                    if body is not None:
                        if entry is not None:
                            seq.iter(partial(body.prop, entry))(("title", "base"))
                        record(body, path, held)

    paths = node.outline.map(lambda held: (*held.guides, *held.controls)).default_value(())
    record(layout, "", tuple((path_steps(path), path) for path in paths))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ControlSocket", "OutputNode", "StageNode"]
