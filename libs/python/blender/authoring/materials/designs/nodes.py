"""Stages, fields and shared designs as Blender nodes, every value and answer held on the node."""

from collections import Counter
from collections.abc import Callable, Collection, Generator, Iterable, Iterator, Mapping
from contextlib import contextmanager, ExitStack
from contextvars import ContextVar
from functools import lru_cache, partial
from itertools import pairwise
import math
import re
import secrets
from types import MappingProxyType
from typing import Annotated, ClassVar, Final, override

import bpy
from expression import Error, identity, Ok
from expression.collections import seq
import msgspec
import numpy

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.rna.structs import PropertyArray, PropertyCollection
from rasm.datablocks.rna.values import length_scale
from rasm.materials.designs.controls import control_value, hold, is_usual, plain, plain_value
from rasm.materials.designs.drafts import DRAFT, Draft, DraftSlot, draw_draft, is_drawing
from rasm.materials.designs.sources import DRAWN, Drawn, DrawnObject, MarkedEdges, WAYPOINT
from rasm.materials.designs.wiring import CONSTANT, distinct_names, followers, name_key, Text
from rasm.nodes.settings.contents import NodeSettings
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.iterables import grouped, reachable
from rasm.records.names import label
from rasm.records.transactions import unwrap
from rasm.textures.materials.designs import Entry, Step
from rasm.textures.materials.listing import Control, ControlValue, Listing, nested_record, packaged_listing, Part, path_steps, Role, SlotKind, Stage, stated

# --- [VALUES] ---------------------------------------------------------------------------

TREE: Final = "MaterialDesignTree"

GAP: Final = 80.0

_WRITING: Final = ContextVar("writing", default=False)
_UNLISTED: Final = Stage(name="", size=0, controls=(), surfaces=0, role=Role.FIELD, width=0.0, _records=dict[str, Part]().__getitem__)
"""What a node holds of a stage its listing lacks, whose values stay on it untouched."""

# --- [TYPES] ----------------------------------------------------------------------------

type Pointer = bpy.types.Image | str | Drawn
"""What a slot shows: an image, an attribute of the mesh by its name, or strokes."""


class Listed:
    """What a class reads from the listing of the extension that registered it."""

    listing: ClassVar[Callable[[], Outcome[Listing]]] = staticmethod(packaged_listing)


class MaterialDesignSource(bpy.types.PropertyGroup):
    """Shared design, image or drawn curve that a tree reads. Blender relates the two only where the pointer has a callback."""

    item: Annotated[bpy.types.ID | None, bpy.props.PointerProperty(type=bpy.types.ID, update=lambda _row, _context: None)]


class StagedTree(Listed, bpy.types.NodeTree):
    """Node tree of stages, fields and shared designs."""

    reads: Annotated[PropertyCollection[MaterialDesignSource], bpy.props.CollectionProperty(type=MaterialDesignSource, options={"HIDDEN"})]

    @property
    def is_linked(self) -> bool:
        """Whether another file holds the design, one overridden here included, so that a change of it would be lost."""
        return self.library is not None or self.override_library is not None

    @property
    def names(self) -> Mapping["StageNode | GroupNode", str]:
        """Name of every step and field in a design: its label, else what it is, told apart by a number."""
        nodes = (node for node in self.nodes if isinstance(node, StageNode | GroupNode))
        return distinct_names(((node, node.label or (name_key(node.stage) if isinstance(node, StageNode) else node.draw_label())) for node in nodes), most=63)

    @property
    def laid(self) -> tuple["StagedTree", ...]:
        """Designs its nodes lay, those the shown surface does not use included."""
        return tuple(node.node_tree for node in self.nodes if isinstance(node, GroupNode) and isinstance(node.node_tree, StagedTree))

    def lays(self, tree: bpy.types.NodeTree, /) -> bool:
        """Whether a design is this one or stands anywhere inside it, so that neither can lay the other the other way round."""
        return tree in reachable((self,), lambda held: held.laid)

    def settle(self) -> bool:
        """Holds every length in the units of the scene, gives each named field the number of its input, and tells Blender what the design reads.

        Blender follows what registered properties of a tree point to and not what those of its nodes do, so that
        stands on the tree too. An edit of a shared design or a painted image then counts as one of everything that shows it.

        Returns:
            Whether anything of this design changed.
        """
        if self.is_linked:
            return False
        unit, taken, changed = length_scale(bpy.context.scene), {0}, False
        stages = tuple(node for node in self.nodes if isinstance(node, StageNode))
        for node in stages:
            number = 0 if not node.label or node.role is not Role.FIELD else secrets.randbits(31) if node.number in taken else node.number
            taken.add(number)
            if node.number != number:
                node.number, changed = number, True
            if node.listed is not None and not math.isclose(node.unit, unit, rel_tol=1e-6):
                node.write(node.step, node.pointers)
                changed = True
        pointers = (pointer for node in stages for pointer in node.pointers.values())
        reads = tuple(dict.fromkeys((*self.laid, *(pointer.item if isinstance(pointer, DrawnObject) else pointer for pointer in pointers if not isinstance(pointer, str | MarkedEdges)))))
        if tuple(row.item for row in self.reads) != reads:
            self.reads.clear()
            for block in reads:
                self.reads.add().item = block
            changed = True
        return changed


# --- [GROUPS]


class MaterialDesignValues(bpy.types.PropertyGroup):
    """Values of controls, each a property under the path of the control."""


class MaterialDesignPoint(bpy.types.PropertyGroup):
    """Point of an answer, `at` in the unit of the field and `value` in the unit of the control."""


class Answering(Listed):
    """Points and choices that turn what a field gives into what a control takes."""

    name: str
    knots: Annotated[PropertyCollection[MaterialDesignPoint], bpy.props.CollectionProperty(type=MaterialDesignPoint, name="Points")]
    points: Annotated[
        int,
        bpy.props.IntProperty(
            name="Points",
            description="Points of the answer. None passes the field through, one is a constant",
            min=0,
            soft_max=8,
            get=lambda held: len(held.knots),
            set=lambda held, count: held.resize(count),
        ),
    ]
    held: Annotated[MaterialDesignValues, bpy.props.PointerProperty(type=MaterialDesignValues)]

    @property
    def measured(self) -> tuple[Control, float] | None:
        """Control the answer goes to with the meters of one length, one lane alone where the path names a lane, none where the listing gives it no unit."""
        node, path = _stage_of(self), self.identifier if isinstance(self, bpy.types.NodeSocket) else self.name
        if node is None:
            return None
        controls = node.outline.controls
        whole = controls.get(path.rpartition("[")[0])
        control = controls.get(path, None if whole is None else msgspec.structs.replace(whole, lanes=1, kind="number"))
        return None if control is None else (control, node.unit)

    @property
    def choices(self) -> Mapping[str, Control]:
        """Choices an answer holds beside its points."""
        return self.listing().map(lambda listing: listing.answers).default_value({})

    @property
    def curve(self) -> list[tuple[float, object]]:
        """Points in the order of the field, in the unit of the listing."""
        measured = self.measured if len(self.knots) else None
        held = ((knot["at"], plain_value(knot["value"]) if measured is None else control_value(knot, "value", *measured)) for knot in self.knots)
        return sorted(held, key=lambda point: point[0])

    @property
    def answer(self) -> dict[str, object]:
        """The answer in the form a design states it."""
        choices, points = self.choices, self.curve
        chosen = {name: control_value(self.held, name, choices[name], 1.0) if name in choices else plain_value(self.held[name]) for name in sorted(self.held.keys())}
        return {**({"knots": points} if points else {}), **chosen}

    def respond(self, answer: Mapping[str, object], /) -> None:
        """Holds an answer a design states, with what this listing does not know kept as it is."""
        self.knots.clear()
        for at, value in msgspec.convert(answer.get("knots", ()), tuple[tuple[float, ControlValue], ...]):
            self._add(at, value)
        self.held.id_properties_ensure().clear()
        choices = self.choices
        for name, chosen in answer.items():
            if name in choices:
                hold(self.held, name, choices[name], msgspec.convert(chosen, ControlValue), choices[name].cases[0].name, 1.0)
            elif name not in {"field", "value", "knots", "follows"}:
                self.held[name] = chosen

    def begin(self) -> None:
        """Starts an empty answer with two points across the usual range, each lane of a wide control reading the same lane of the field."""
        if not len(self.knots):
            wide = self.measured is not None and self.measured[0].lanes > 1
            self.respond({name: next((case.name for case in control.cases if wide and case.name == "each"), control.cases[0].name) for name, control in self.choices.items()})
            self.resize(2)

    def resize(self, count: int, /) -> None:
        """Drops the last points or adds some: the first two at the ends of the usual range, each further one in the widest gap on the line that runs there, so nothing moves until somebody drags it."""
        for index in reversed(range(count, len(self.knots))):
            self.knots.remove(index)
        control = None if self.measured is None else self.measured[0]
        least, most = (0.0, 1.0) if control is None else (control.usual_least or 0.0, 1.0 if control.usual_most is None else control.usual_most)
        for placed in range(len(self.knots), count):
            if placed < 2:
                self._add(float(placed), (least, most)[placed])
            else:
                before, after = max(pairwise(self.curve), key=lambda gap: gap[1][0] - gap[0][0])
                self._add((before[0] + after[0]) / 2.0, msgspec.convert(numpy.mean(numpy.asarray((before[1], after[1]), numpy.float64), axis=0).tolist(), ControlValue))

    def _add(self, at: float, value: ControlValue, /) -> None:
        knot, measured = self.knots.add(), self.measured
        knot["at"] = at
        if measured is None:
            knot["value"] = value
        else:
            control, unit = measured
            whole = (value,) * control.lanes if control.lanes > 1 and isinstance(value, int | float) else value
            hold(knot, "value", control, whole, whole, unit)

    def draw_answer(self, layout: bpy.types.UILayout, /) -> None:
        """Draws how a control answers its field: how it reads and blends, then each point in the units of both."""
        seq.iter(lambda name: layout.prop(self.held, f'["{name}"]', text=label(name), translate=False))(self.held.keys())
        layout.prop(self, "points")
        for knot in sorted(self.knots, key=lambda held: held["at"]):
            row = layout.row(align=True)
            row.prop(knot, '["at"]', text="")
            row.prop(knot, '["value"]', text="")


class MaterialDesignSlot(Answering, DraftSlot, bpy.types.PropertyGroup):
    """What a stage holds at a path beside its controls: a record inside it, a list, a picture, the lines of a draft, or its answer to a quantity it works out itself."""

    title: Annotated[str, bpy.props.StringProperty(name="Name", update=lambda slot, _context: _refreshed(slot))]
    base: Annotated[str, bpy.props.StringProperty(name="Preset", search=lambda slot, _context, _text: _presets(_stage_of(slot), slot.name), update=lambda slot, _context: _refreshed(slot))]
    source: Annotated[str, bpy.props.StringProperty(name="Source")]
    size: Annotated[int, bpy.props.IntProperty(name="Entries", min=0, soft_max=16, update=lambda slot, _context: _refreshed(slot))]
    drawn: Annotated[
        bpy.types.Object | None,
        bpy.props.PointerProperty(
            name="Strokes",
            description="Curve or Grease Pencil object drawn over the surface",
            type=bpy.types.Object,
            poll=lambda _slot, item: isinstance(item.data, DRAWN),
            update=lambda slot, _context: _refreshed(slot),
        ),
    ]
    relative: Annotated[
        bool, bpy.props.BoolProperty(name="Move with the Material", description="Take the coordinates of the strokes from the object that wears the material, wherever the strokes themselves stand")
    ]
    edges: Annotated[
        str,
        bpy.props.StringProperty(
            name="Marked Edges",
            description="Attribute that marks edges of the mesh for the strokes to run along, in place of a drawn curve. An object without it keeps the controls that follow the strokes at their own values",
            search=lambda _slot, context, _text: _marks(context),
            update=lambda slot, _context: _refreshed(slot),
        ),
    ]
    width: Annotated[float, bpy.props.FloatProperty(name="Width", description="Width of the stroke along marked edges, a bare line at 0", min=0.0, soft_max=0.5, subtype="DISTANCE")]
    ends: Annotated[
        tuple[float, float],
        bpy.props.FloatVectorProperty(
            name="Free Ends", description="Length left free at both ends of a run of edges, first at the one toward the lower X, Y or Z", size=2, min=0.0, soft_max=1.0, unit="LENGTH"
        ),
    ]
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
    def shown(self) -> Pointer | None:
        """What the slot points to, a drawn curve in place of marked edges and an attribute in place of its image."""
        if self.drawn is not None:
            return DrawnObject(self.drawn, relative=self.relative)
        first, last = (length * self.unit for length in self.ends)
        return MarkedEdges(self.edges, self.width * self.unit, (first, last)) if self.edges else self.attribute or self.image

    @property
    @override
    def drafting(self) -> "StageNode | None":
        return _stage_of(self)

    @property
    def unit(self) -> float:
        """Meters of one length of the node it stands on."""
        node = _stage_of(self)
        return 1.0 if node is None else node.unit

    def show(self, pointer: Pointer | None, /) -> None:
        """Points the slot to something else, or to nothing."""
        self.drawn, self.relative = (pointer.item, pointer.relative) if isinstance(pointer, DrawnObject) else (None, False)
        marked, unit = pointer if isinstance(pointer, MarkedEdges) else MarkedEdges(""), self.unit
        self.edges, self.width, self.ends = marked.name, marked.width / unit, (marked.ends[0] / unit, marked.ends[1] / unit)
        self.attribute, self.image = pointer if isinstance(pointer, str) else "", pointer if isinstance(pointer, bpy.types.Image) else None

    def draw_picture(self, layout: bpy.types.UILayout, context: bpy.types.Context, /) -> None:
        """Draws the image beside the attribute that can stand in its place."""
        layout.template_ID(self, "image", new="image.new", open="image.open")
        match context.active_object:
            case bpy.types.Object(data=bpy.types.Mesh() as mesh):
                layout.prop_search(self, "attribute", mesh, "attributes", text="")
            case _:
                layout.prop(self, "attribute", text="")

    def draw_strokes(self, layout: bpy.types.UILayout, /) -> None:
        """Draws the object whose curves fill a list of places, or the edges that do."""
        layout.prop(self, "drawn", text="")
        if self.drawn is not None:
            layout.prop(self, "relative")
            return
        layout.prop(self, "edges", text="", icon="EDGESEL")
        if self.edges:
            seq.iter(partial(layout.prop, self))(("width", "ends"))


# --- [SOCKETS]


class SurfaceSocket(bpy.types.NodeSocket):
    """Surface one stage passes to the next."""

    bl_idname = "MaterialDesignSurface"
    bl_label = "Surface"
    color: ClassVar[tuple[float, ...]] = (0.39, 0.78, 0.39, 1.0)

    @override
    def draw(self, context: bpy.types.Context, layout: bpy.types.UILayout, node: bpy.types.Node, text: str) -> None:
        layout.label(text=text, translate=False)

    @override
    @classmethod
    def draw_color_simple(cls) -> PropertyArray[float]:
        return cls.color  # ty: ignore[invalid-explicit-return]


class FieldSocket(SurfaceSocket):
    """Value that varies over the surface, for controls to follow."""

    bl_idname = "MaterialDesignField"
    bl_label = "Field"
    color: ClassVar[tuple[float, ...]] = (0.63, 0.63, 0.63, 1.0)


class ControlSocket(Answering, FieldSocket):
    """Control of a stage, with its own answer to the field it follows. Its identifier is the path of the control."""

    bl_idname = "MaterialDesignControl"
    bl_label = "Control"
    split: Annotated[
        bool,
        bpy.props.BoolProperty(
            name="Separate Channels",
            description="Let each channel follow a field of its own",
            get=lambda socket: any(held.identifier == f"{socket.identifier}[0]" for held in socket.node.inputs),
            set=lambda socket, apart: socket.node.divide(socket.identifier, apart=apart),
        ),
    ]

    @override
    def draw(self, context: bpy.types.Context, layout: bpy.types.UILayout, node: bpy.types.Node, text: str) -> None:
        column = layout.column(align=True)
        if self.is_linked:
            row = column.row(align=True)
            row.prop(self, "show_expanded", text="", icon="DOWNARROW_HLT" if self.show_expanded else "RIGHTARROW", emboss=False)
            row.label(text=text, translate=False)
            if self.show_expanded:
                self.draw_answer(column)
        elif isinstance(node, StageNode):
            node.draw_value(column, self.identifier, text)


class InputSocket(FieldSocket):
    """Named field of a shared design, which the node that lays it can hold at a value of its own or hand another field."""

    bl_idname = "MaterialDesignInput"
    bl_label = "Design Input"
    held: Annotated[MaterialDesignValues, bpy.props.PointerProperty(type=MaterialDesignValues)]
    varied: Annotated[
        bool,
        bpy.props.BoolProperty(
            name="Vary",
            description="Hold a value here, in place of the one every other use of the design has",
            get=lambda socket: "value" in socket.held,
            set=lambda socket, on: socket.vary(socket.constant.value if on and socket.constant is not None else None),
        ),
    ]

    @property
    def constant(self) -> "StageNode | None":
        """The field of the shared design that gives one value everywhere, which can stand here in its place, none for any other field."""
        node = self.node
        field = node.fields.get(self.identifier) if isinstance(node, GroupNode) else None
        return field if field is not None and field.stage == CONSTANT and field.value is not None else None

    @property
    def value(self) -> ControlValue | None:
        """The value held here, none while the design decides."""
        field = self.constant
        return None if field is None or not self.varied else plain(control_value(self.held, "value", field.outline.controls["value"], field.unit))

    def vary(self, value: ControlValue | None, /) -> None:
        """Holds a value here, or gives the input back to the shared design."""
        field = self.constant
        self.held.id_properties_ensure().clear()
        if value is not None and field is not None and field.value is not None:
            hold(self.held, "value", field.outline.controls["value"], value, field.value, field.unit)

    @override
    def draw(self, context: bpy.types.Context, layout: bpy.types.UILayout, node: bpy.types.Node, text: str) -> None:
        field, row = self.constant, layout.row(align=True)
        if self.is_linked or field is None:
            row.label(text=text, translate=False)
            return
        row.prop(self, "varied", text="", icon="DECORATE_OVERRIDE" if self.varied else "DECORATE_LINKED", emboss=False)
        value = row.row(align=True)
        value.enabled = self.varied
        value.prop(self.held if self.varied else field.controls, '["value"]', text=text, translate=False)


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
    stage: Annotated[str, bpy.props.StringProperty(name="Stage", update=lambda node, _context: node.refresh())]
    base: Annotated[str, bpy.props.StringProperty(name="Preset", search=lambda node, _context, _text: _presets(node, ""), update=lambda node, _context: node.refresh())]
    source: Annotated[str, bpy.props.StringProperty(name="Source", description="Where the values come from")]
    controls: Annotated[MaterialDesignValues, bpy.props.PointerProperty(type=MaterialDesignValues)]
    slots: Annotated[PropertyCollection[MaterialDesignSlot], bpy.props.CollectionProperty(type=MaterialDesignSlot)]
    settled: Annotated[str, bpy.props.StringProperty(options={"HIDDEN"}, default='["", {}]')]
    unit: Annotated[float, bpy.props.FloatProperty(description="Meters one length of the node stands for, which it takes along to another file", default=1.0, min=1e-9, options={"HIDDEN"})]
    number: Annotated[int, bpy.props.IntProperty(description="Input of every node that lays this design, none at zero", min=0, options={"HIDDEN"})]

    # --- [LISTING]

    @property
    def listed(self) -> Stage | None:
        """The stage as its listing states it, none for one the listing lacks."""
        return self.listing().map(lambda listing: listing.stages.get(self.stage)).default_value(None)

    @property
    def role(self) -> Role | None:
        """What the node does to a surface, or that controls follow it."""
        return None if self.listed is None else self.listed.role

    @property
    def outline(self) -> Step:
        """Controls, records and slots at the present list lengths, the entries of lists under their names."""
        return self._sized(self.listed or _UNLISTED)

    def _sized(self, stage: Stage, /) -> Step:
        """Lays a stage out at the list lengths the node has."""
        sizes, titles = {slot.name: 0 if slot.drawn is not None or slot.edges else slot.size for slot in self.slots}, {slot.name: slot.title for slot in self.slots}
        entries = dict.fromkeys((*(f"{path}[{index}]" for path, size in sizes.items() for index in range(size)), *(path for path in sizes if path.endswith("]"))))
        standing = (path for path in entries if all(int(step[1]) < sizes.get(path[: step.start()], math.inf) for step in re.finditer(r"\[(\d+)\]", path)))
        return _outlined(stage, tuple((path, titles.get(path, "")) for path in standing))

    @property
    def tree(self) -> StagedTree:
        """The design the node stands in."""
        if not isinstance(self.id_data, StagedTree):
            raise TypeError(self.id_data)
        return self.id_data

    # --- [CONTENT]

    @property
    def value(self) -> ControlValue | None:
        """The value a constant field gives everywhere, none for any other node."""
        control = self.outline.controls.get("value") if self.stage == CONSTANT else None
        return None if control is None or "value" not in self.controls else control_value(self.controls, "value", control, self.unit)

    @property
    def pictures(self) -> tuple[MaterialDesignSlot, ...]:
        """Slots that show an image or a painted attribute."""
        held = self.outline.slots
        return tuple(slot for slot in self.slots if slot.name in held and held[slot.name].kind is SlotKind.PICTURE)

    @property
    def strokes(self) -> tuple[MaterialDesignSlot, ...]:
        """Lists of places along strokes, which drawn curves or marked edges fill."""
        held = self.outline.slots
        return tuple(slot for slot in self.slots if slot.name in held and held[slot.name].part == WAYPOINT)

    @property
    def pointers(self) -> dict[str, Pointer]:
        """What every slot points to, by its path."""
        return {slot.name: pointer for slot in self.slots if (pointer := slot.shown) is not None}

    @property
    def step(self) -> Step:
        """The node as a step on its own, with the answer of every control that has a socket and no field behind it."""
        stage = self.listed
        if stage is None:
            raise LookupError(self.stage)
        return Step(place=self.name, stage=stage, document=self.document({socket.identifier: "" for socket in self.inputs if isinstance(socket, ControlSocket) and socket.enabled}))

    def document(
        self, following: Mapping[str, object] = MappingProxyType({}), supplied: Mapping[str, object] = MappingProxyType({}), /, *, paused: Collection[str] = (), value: ControlValue | None = None
    ) -> dict[str, object]:
        """States the node as a design does, each control by what it follows and the number it returns to.

        `following` holds the field of each control that has one, `paused` those of them that keep it for later, and `supplied` what fills
        pictures, lists, and the names of fields and surfaces. `value` stands in place of that of a constant field.

        Returns:
            The record, with nested records and lists under their paths.
        """
        held, answers = self.outline, {socket.identifier: socket.answer for socket in self.inputs if isinstance(socket, ControlSocket) and socket.identifier in following}

        def followed(path: str, own: ControlValue | None, /) -> object:
            alone = {} if own is None else {"value": own}
            return {"field": following[path], **answers.get(path, {}), **alone, **({"follows": False} if path in paused else {})} if path in following else own

        def lanes(path: str, own: object, /) -> object:
            number = msgspec.convert(value if value is not None and path == "value" else own, ControlValue)
            return followed(path, number) if path in following or isinstance(number, int | float | str) else [followed(f"{path}[{lane}]", part) for lane, part in enumerate(number)]

        rows = (
            *supplied.items(),
            *((path, followed(path, None)) for path, slot in held.slots.items() if slot.kind is SlotKind.GUIDE and path in following),
            *((path, lanes(path, own) if path in held.controls else own) for path, own in self.stated()),
        )
        authored = sorted({*(path for path in held.controls if not is_usual(self.controls, path)), *following})
        head = {"stage": self.stage, "base": self.base, "source": self.source}
        return {**{name: part for name, part in head.items() if part}, **({"stated": authored} if self.base else {}), **nested_record((path_steps(path), part) for path, part in rows)}

    def stated(self) -> Iterator[tuple[str, object]]:
        """Yields everything the node holds by path: names, presets and sources of records, answers, and the value of every control."""
        held = self.outline
        for slot in (slot for slot in self.slots if slot.name in held.parts or slot.name in held.slots):
            yield from ((f"{slot.name}.{key}", text) for key, text in (("name", slot.title), ("base", slot.base), ("source", slot.source)) if text)
            if answer := slot.answer:
                yield slot.name, answer
        yield from ((path, control_value(self.controls, path, control, self.unit)) for path, control in held.controls.items() if path in self.controls)

    def entries(self, without: str | tuple[str, ...], /) -> Iterator[tuple[str, str]]:
        """Yields a blank name for every entry of a list whose path does not start as given, so that one that states nothing keeps its place."""
        yield from ((f"{path}.name", "") for path in self.outline.parts if path.endswith("]") and not path.startswith(without))

    def write(self, step: Step, pointers: Mapping[str, Pointer] = MappingProxyType({}), /) -> None:
        """Gives the node what a step states, in the units of the scene, its sockets and links kept where the stage stays the same.

        `pointers` holds what each slot points to. A list that strokes fill has no entries of its own.
        """
        entries = (path for path in step.parts if path.endswith("]") and path.rpartition("[")[0] not in pointers)
        held = _outlined(step.stage, tuple((path, step.entries.get(path, Entry()).name or "") for path in entries))
        sizes, authored = Counter(path.rpartition("[")[0] for path in held.parts if path.endswith("]")), step.document.get("stated")

        def own(path: str, usual: ControlValue, /) -> ControlValue:
            varying = step.varying.get(path)
            found = step.values.get(path, None if varying is None else varying.value)
            if found is None and isinstance(usual, tuple):
                return msgspec.convert(tuple(own(f"{path}[{lane}]", part) for lane, part in enumerate(usual)), tuple[float, ...])
            return usual if found is None else found

        with writing():
            if self.stage != step.stage.name:
                self.stage = step.stage.name
                self.slots.clear()
                self.controls.id_properties_ensure().clear()
            whole = step.entries.get("", Entry())
            self.base, self.source, self.unit = whole.base or "", whole.source or "", length_scale(bpy.context.scene)
            _rows(self.slots, (*held.slots, *(path for path in held.parts if path)))
            responses = _responses(step)
            for slot in self.slots:
                entry = step.entries.get(slot.name, Entry())
                slot.title, slot.base, slot.source, slot.size = entry.name or "", entry.base or "", entry.source or "", sizes[slot.name]
                slot.show(pointers.get(slot.name))
                slot.respond(responses.get(slot.name, {}))
            seq.iter(self.controls.pop)(frozenset(self.controls.keys()).difference(held.controls))
            for path, control in held.controls.items():
                shown = plain if self.stage == CONSTANT else identity
                usual = shown(step.standard.get(path, control.unstated))
                value = shown(own(path, usual))
                hold(self.controls, path, control, value, usual if not isinstance(authored, list) or path in authored else value, self.unit)
            self.settled = self._signature
        answers = dict(followers(step.document))
        self.arrange(answers)
        for socket in self.inputs:
            if isinstance(socket, ControlSocket) and socket.identifier in answers:
                socket.respond(answers[socket.identifier])

    # --- [PRESETS]

    def refresh(self) -> None:
        """Brings values, records, slots and sockets to a newly chosen stage, preset, length, name or picture, keeping each value and link that still has a place.

        What nobody changed follows a newly chosen preset, of the stage or of a record inside it, its entries and the fields it brings
        included. One chosen for the stage leaves a record that somebody gave a preset of its own. A drawing on squares counts as one
        value: a preset chosen for it replaces all of it, and one chosen for the stage leaves all of it once somebody drew there. Under
        the same presets everything stays, whatever a newer listing states for them. A preset nobody lists leaves the one before.
        """
        stage = self.listed
        if _WRITING.get() or stage is None:
            return
        prior, bases = self._prior
        if prior is not stage:
            self.name = self.draw_label()
        with writing():
            parts = self.outline.parts
            for holder, path in ((self, ""), *((slot, slot.name) for slot in self.slots if slot.base)):
                offered = parts[path].bases if path in parts else {}
                if offered and holder.base not in offered:
                    holder.base = next((name for name in (bases.get(path, "") if prior is stage else "", *(() if path else offered)) if name in offered), "")
        whole = prior is not stage or bases.get("", "") != self.base
        chosen = {"": self.base} if whole else {slot.name: slot.base for slot in self.slots if slot.base != bases.get(slot.name, "") and slot.base in parts[slot.name].bases}
        renewed = "" if whole else tuple(f"{path}." for path in chosen)
        after = _given(stage, parts, chosen)
        follows, brought = dict(followers(after)), dict[str, Mapping[str, object]]()
        entries = self.entries(renewed)
        if after:
            self.withdraw(chosen if prior is stage else None)
            given = {} if prior is not stage else dict(_stated(Step(place="", stage=stage, document=_given(stage, parts, {path: bases.get(path, "") for path in chosen}))))
            linked, held = frozenset(socket.identifier for socket in self.inputs if socket.is_linked), dict(self.stated()) if prior is stage else {}
            mine = {path for path, own in held.items() if not path.startswith(renewed) or path in linked or (not is_usual(self.controls, path) if path in self.controls else given.get(path) != own)}
            drawings = {f"{path}." for path, part in parts.items() if path and is_drawing(part)}
            drawn = (path for path in drawings.difference(renewed) if any(own in self.controls and own.startswith(path) for own in mine))
            kept, replaced = (*drawn, *(path.removesuffix("base") for path in mine if whole and path.endswith(".base"))), tuple(drawings.intersection(renewed))
            own = {path: value for path, value in held.items() if path.startswith(kept) or (path in mine and not (path in self.controls and path.startswith(replaced)))}
            brought = {path: answer for path, answer in follows.items() if linked.union(own).isdisjoint({path, path.rpartition("[")[0]})}
            fresh = ((path, value) for path, value in _stated(Step(place="", stage=stage, document=after)) if not path.startswith(kept) and (path in brought or path not in follows))
            rows = (*brought.items(), *own.items(), *fresh, *entries)
        else:
            rows = (*((path, held) for path, held in self.stated() if self.settled == self._signature or path not in self.controls or not is_usual(self.controls, path)), *entries)
        authored = [path for path in self.outline.controls if not is_usual(self.controls, path)]
        document = {"stage": stage.name, "base": self.base, "source": self.source, "stated": authored, **nested_record((path_steps(path), held) for path, held in rows)}
        self.write(Step(place="", stage=stage, document=document), self.pointers if prior is stage else {})
        if after:
            self.bring(after, brought)
        self.tree.update()

    def redraft(self, place: str, change: Callable[[Draft], Draft], /) -> None:
        """Changes the draft at a place as one drawing, which then counts as the author's own. One whose letters never lift the warp gets the two it is drawn in."""
        stage, before = self.listed, Draft.read(self.controls, place)
        if stage is None:
            return
        drawn = {f"{place}.{name}": held for name, held in change(before).document(lettered=not before.raised.any()).items()}
        rows = (*((path, held) for path, held in self.stated() if not path.startswith(tuple(drawn))), *drawn.items(), *self.entries(tuple(drawn)))
        document = {"stage": stage.name, "base": self.base, "source": self.source, **nested_record((path_steps(path), held) for path, held in rows)}
        controls = Step(place="", stage=stage, document=document).controls
        authored = [path for path in controls if path.startswith(tuple(drawn)) or not is_usual(self.controls, path)]
        self.write(Step(place="", stage=stage, document={**document, "stated": authored}), self.pointers)
        self.tree.update()

    def bring(self, document: Mapping[str, object], wanted: Collection[str], /) -> None:
        """Makes the fields a preset states in line for the controls wanted, and links each to the control that follows it."""
        nodes, links = self.tree.nodes, self.tree.links
        text, made = Text.of_stage(unwrap(self.listing()), document), dict[str, StageNode]()
        for place, held in text.holds.items():
            field = self if place == text.wiring.surface else nodes.new(StageNode.bl_idname)
            if isinstance(field, StageNode) and isinstance(held, Step):
                made[place] = field
                if field != self:
                    field.write(held)
                    field.location_absolute = (self.location_absolute.x - field.width - GAP, self.location_absolute.y - GAP * len(made))
        for place, sources in text.wiring.sources.items():
            for path, source in sources.items():
                socket = made[place].socket(path) if made[place] != self or path in wanted else None
                link = None if socket is None else links.new(made[source].outputs["out"], socket)
                if link is not None:
                    link.is_muted = (place, path) in text.wiring.paused
        seq.iter(nodes.remove)(tuple(field for field in made.values() if field != self and not field.outputs["out"].is_linked))

    def withdraw(self, places: Iterable[str] | None = None, /) -> None:
        """Removes the fields that the presets it last stood on brought, of the stage at an empty path and of every record inside it, or at some places alone, and that nobody has changed, named or linked elsewhere since."""
        prior, bases = self._prior
        if prior is None:
            return
        parts, listing = self._sized(prior).parts, unwrap(self.listing())
        for document in tuple(_given(prior, parts, {place: bases.get(place, "")}) for place in (bases if places is None else places)):
            self._withdraw(Text.of_stage(listing, document))

    def _withdraw(self, text: Text, /) -> None:
        links = tuple(self.tree.links)
        held: dict[str, StageNode] = dict.fromkeys(text.wiring.steps, self)
        for place, sources in text.wiring.sources.items():
            for path, source in sources.items() if place in held else ():
                link = next((link for link in links if link.to_socket is not None and link.to_node == held[place] and link.to_socket.identifier == path), None)
                given = text.holds[source]
                if link is not None and isinstance(field := link.from_node, StageNode) and isinstance(given, Step) and field.gives(given) and sum(other.from_node == field for other in links) == 1:
                    held[source] = field
        for path in (path for path, source in (row for place in text.wiring.steps for row in text.wiring.sources[place].items()) if source in held):
            self.drop_socket(path)
        seq.iter(self.tree.nodes.remove)(tuple(field for field in held.values() if field != self))

    def gives(self, step: Step, /) -> bool:
        """Whether the node still holds what a step states."""
        return self.stage == step.stage.name and not self.label and step.values.items() <= self.step.values.items()

    @property
    def _prior(self) -> tuple[Stage | None, Mapping[str, str]]:
        """The stage it last settled as, with the preset it stood on and those of the records inside it by path."""
        name, bases = msgspec.json.decode(self.settled, type=tuple[str, dict[str, str]])
        return self.listing().map(lambda listing: listing.stages.get(name)).default_value(None), bases

    @property
    def _signature(self) -> str:
        """The stage with every preset it stands on, as `_prior` reads it back."""
        return msgspec.json.encode((self.stage, {"": self.base, **{slot.name: slot.base for slot in self.slots if slot.base}}), order="deterministic").decode()

    # --- [SOCKETS]

    def arrange(self, shown: Iterable[str] = (), /) -> None:
        """Brings the sockets to what the stage takes and gives. A control has one once it is shown, and one for each channel where one of those is."""
        stage, held = self.listed, self.outline
        if stage is None:
            return
        present = {*shown, *(socket.identifier for socket in self.inputs if isinstance(socket, ControlSocket))}
        apart = frozenset(path.rpartition("[")[0] for path in present if path not in held.controls and path not in held.slots)
        slots = ((path, slot, {SlotKind.FIELD: FieldSocket, SlotKind.SURFACE: SurfaceSocket}.get(slot.kind)) for path, slot in held.slots.items())
        varying = (
            *((path, slot.title, 0) for path, slot in held.slots.items() if slot.kind is SlotKind.GUIDE),
            *((path, control.title, control.lanes) for path, control in held.controls.items() if control.varies),
        )
        joins = (("on", "Surface"), ("with", "With"))[: 0 if stage.role is Role.FIELD else stage.surfaces]
        _sockets(self.outputs, {"out": (FieldSocket, "Field") if stage.role is Role.FIELD else (SurfaceSocket, "Surface")})
        _sockets(
            self.inputs,
            {
                **{identifier: (SurfaceSocket, title) for identifier, title in joins},
                **{path: (kind, slot.title or label(path)) for path, slot, kind in slots if kind is not None},
                **{
                    path if lane is None else f"{path}[{lane}]": (ControlSocket, " ".join((title or label(path), *(() if lane is None else (str(lane + 1),)))))
                    for path, title, lanes in varying
                    if path in present or path in apart
                    for lane in (None, *(range(lanes) if path in apart else ()))
                },
            },
        )
        for socket in self.inputs:
            socket.enabled = socket.identifier not in apart

    def socket(self, path: str, /) -> FieldSocket | None:
        """Finds the socket of a control, of one channel of it, or of a field the stage reads, adding that of a control the stage lets vary. One for all channels takes the place of theirs."""
        held = next((socket for socket in self.inputs if socket.identifier == path), None)
        if held is None:
            self.arrange((path,))
        elif not held.enabled:
            self.divide(path, apart=False)
        return next((socket for socket in self.inputs if isinstance(socket, FieldSocket) and socket.identifier == path), None)

    def divide(self, path: str, /, *, apart: bool) -> None:
        """Gives a control a socket for each of its channels, or one again for all of them. A field that the control followed, or its first such channel, goes on to the new ones with its answer."""
        links, control = self.tree.links, self.outline.controls[path]
        lanes = tuple(f"{path}[{lane}]" for lane in range(control.lanes))
        leaving = {link.to_socket.identifier: link for link in links if link.to_node == self and link.to_socket is not None and link.to_socket.identifier in ((path,) if apart else lanes)}
        prior = next((socket for socket in self.inputs if isinstance(socket, ControlSocket) and socket.identifier in leaving), None)
        source, muted, answer = (None, False, {}) if prior is None else (leaving[prior.identifier].from_socket, leaving[prior.identifier].is_muted, prior.answer)
        seq.iter(links.remove)(tuple(leaving.values()))
        self.drop_socket(path, lanes=True)
        self.arrange(lanes if apart else ())
        ways, knots = self.listing().map(lambda listing: listing.answers["lane"].cases).default_value(()), msgspec.convert(answer.get("knots", ()), tuple[tuple[float, ControlValue], ...])
        for lane, identifier in enumerate(lanes if apart else (path,)):
            socket = self.socket(identifier)
            if source is not None and isinstance(socket, ControlSocket):
                read = {"lane": ways[lane].name} if apart and answer.get("lane") == "each" else {}
                socket.respond({**answer, **read, "knots": [(at, value[lane] if apart and isinstance(value, tuple) else value) for at, value in knots]})
                link = links.new(source, socket)
                if link is not None:
                    link.is_muted = muted

    def drop_socket(self, path: str, /, *, lanes: bool = False) -> None:
        """Removes the socket of a control with those of its channels, so that it holds its own value, or those of the channels alone."""
        held = tuple(socket for socket in self.inputs if isinstance(socket, ControlSocket))
        seq.iter(self.inputs.remove)(tuple(socket for socket in held if socket.identifier.startswith(f"{path}[") or (socket.identifier == path and not lanes)))

    # --- [INTERFACE]

    @override
    def insert_link(self, link: bpy.types.NodeLink) -> None:
        if isinstance(link.to_socket, ControlSocket) and link.to_node == self:
            link.to_socket.begin()

    @override
    def draw_label(self) -> str:
        return (self.listed.title if self.listed is not None else "") or label(self.stage) or self.bl_label

    @override
    def draw_buttons(self, context: bpy.types.Context, layout: bpy.types.UILayout) -> None:
        layout.prop(self, "base", text="")
        seq.iter(lambda slot: slot.draw_picture(layout, context))(self.pictures)
        seq.iter(lambda slot: slot.draw_strokes(layout))(self.strokes)
        if self.role is Role.FIELD:
            layout.prop(self, "label", text="", icon="GROUP", placeholder="Name to share it")
            shown = {socket.identifier for socket in self.inputs}
            seq.iter(lambda row: self.draw_value(layout, row[0], row[1].title or label(row[0])))((path, control) for path, control in self.outline.controls.items() if path not in shown)

    @override
    def draw_buttons_ext(self, context: bpy.types.Context, layout: bpy.types.UILayout) -> None:
        self.draw_controls(context, layout)

    def draw_value(self, layout: bpy.types.UILayout, path: str, text: str, /) -> None:
        """Draws a control, or one channel of it, as the property that holds it."""
        whole, _, lane = path.removesuffix("]").rpartition("[")
        if path in self.controls or whole in self.controls:
            held, index = (path, -1) if path in self.controls else (whole, int(lane))
            layout.prop(self.controls, f'["{bpy.utils.escape_identifier(held)}"]', index=index, text=text, translate=False)
        else:
            layout.label(text=text, translate=False)

    def draw_controls(self, context: bpy.types.Context, layout: bpy.types.UILayout, beside: Callable[[bpy.types.UILayout, str], None] = lambda _layout, _path: None, /) -> None:
        """Draws everything the stage holds, a record in a panel of its own, `beside` adding buttons to each control that can follow a field, each picture and each list of strokes."""
        held, sockets = self.outline, {socket.identifier: socket for socket in self.inputs if isinstance(socket, FieldSocket)}
        slots, strokes = {slot.name: slot for slot in self.slots}, frozenset(slot.name for slot in self.strokes)
        fields = {link.to_socket.identifier: link.from_node for link in self.tree.links if link.to_node == self and link.to_socket is not None}
        named = frozenset(control.entries for control in held.controls.values() if control.entries)
        steps = (tuple(re.finditer(r"[^.\[\]]+|\[\d+\]", path)) for path in (*held.slots, *held.controls))
        inside = grouped(dict.fromkeys((path.string[: before.end()] if before else "", path.string[: path.end()]) for row in steps for before, path in zip((None, *row), row)))

        def control(within: bpy.types.UILayout, path: str, title: str, /) -> None:
            row, socket, listed, field = within.row(align=True), sockets.get(path), held.controls.get(path), fields.get(path)
            apart = isinstance(socket, ControlSocket) and listed is not None and socket.split
            if path in fields or apart:
                row.label(text=f"{title}: {field.label or field.draw_label()}" if isinstance(field, StageNode) else title, translate=False)
            else:
                self.draw_value(row, path, title)
            if listed is None or listed.varies:
                if isinstance(socket, ControlSocket) and listed is not None and listed.lanes > 1:
                    row.prop(socket, "split", text="", icon="MOD_EXPLODE")
                beside(row, path)
            if isinstance(socket, ControlSocket) and path in fields:
                socket.draw_answer(within.column(align=True))
            if apart:
                seq.iter(lambda lane: control(within, f"{path}[{lane}]", f"{title} {lane + 1}"))(range(listed.lanes))

        def entry(within: bpy.types.UILayout, path: str, /) -> None:
            place, slot, children = held.slots.get(path), slots.get(path), inside.get(path, ())
            title = (slot.title if slot is not None else "") or (held.slots[path].title if path in held.slots else held.controls[path].title if path in held.controls else "")
            title = title or (str(int(path.rpartition("[")[2].removesuffix("]")) + 1) if path.endswith("]") else label(path.rpartition(".")[2]))
            if slot is not None and place is not None and place.kind is SlotKind.PICTURE:
                slot.draw_picture(within, context)
                beside(within, path)
            elif slot is not None and path in strokes:
                slot.draw_strokes(within)
                beside(within, path)
            elif path in held.controls or (place is not None and place.kind in {SlotKind.GUIDE, SlotKind.FIELD}):
                control(within, path, title)
            elif slot is not None and path.endswith("]") and len(children) == 1 and children[0] in held.controls:
                row = within.row(align=True)
                if path.rpartition("[")[0].rpartition(".")[2] in named:
                    row.prop(slot, "title", text="", placeholder=title)
                control(row, children[0], title)
            elif path in held.parts or children or (place is not None and place.kind in {SlotKind.ROWS, SlotKind.RESPONSE}):
                header, body = within.panel(f"{self.name}.{path}", default_closed=True)
                header.label(text=title, translate=False)
                if body is not None and slot is not None and place is not None:
                    if place.kind is SlotKind.RESPONSE:
                        slot.draw_answer(body)
                    else:
                        body.prop(slot, "size")
                elif body is not None and slot is not None:
                    seq.iter(lambda name: body.prop(slot, name))(("title", "base"))
                drafted = path in held.parts and held.parts[path].name == DRAFT
                if body is not None and drafted:
                    draw_draft(body, context, slots, Draft.read(self.controls, path), path)
                if body is not None:
                    seq.iter(lambda inner: entry(body, inner))(inner for inner in children if not drafted or inner not in held.controls)

        layout.use_property_split = True
        if self.role is Role.FIELD:
            layout.prop(self, "label", text="Input Name")
        seq.iter(lambda name: layout.prop(self, name))(("base", "source"))
        seq.iter(lambda path: entry(layout, path))(inside.get("", ()))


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
            poll=lambda node, tree: isinstance(tree, StagedTree) and not tree.lays(node.id_data),
            update=lambda node, _context: node.arrange(),
        ),
    ]
    times: Annotated[int, bpy.props.IntProperty(name="Repeat", description="Times the design is laid over itself", min=1, soft_max=24, default=1)]
    counter: Annotated[
        str,
        bpy.props.StringProperty(
            name="Pass Number",
            description="Input that counts the passes from 1",
            search=lambda node, _context, _text: tuple(socket.name for socket in node.inputs if isinstance(socket, InputSocket) and socket.constant is not None),
        ),
    ]

    @property
    def fields(self) -> Mapping[str, StageNode]:
        """Named fields of the shared design, by the input each one stands behind."""
        held = (node for node in self.node_tree.nodes if isinstance(node, StageNode) and node.number) if self.node_tree is not None else ()
        return {f"input_{node.number}": node for node in held}

    # --- [CONTENT]

    @override
    def init(self, context: bpy.types.Context) -> None:
        _sockets(self.inputs, {"on": (SurfaceSocket, "Surface")})
        _sockets(self.outputs, {"out": (SurfaceSocket, "Surface")})

    def arrange(self) -> None:
        """Brings the inputs to the named fields of the shared design, keeping the link and value of each one that is still there.

        Without its design, as where a library is missing, the node stays as it is.
        """
        tree = self.node_tree
        if isinstance(tree, StagedTree) and not tree.is_missing:
            names, counting = tree.names, tuple(socket.identifier for socket in self.inputs if socket.name == self.counter)
            _sockets(self.inputs, {"on": (SurfaceSocket, "Surface"), **{identifier: (InputSocket, names[field]) for identifier, field in self.fields.items()}})
            self.counter = next((socket.name for socket in self.inputs if socket.identifier in counting), self.counter)

    @property
    def varied(self) -> dict[str, ControlValue]:
        """Values held here in place of those of the shared design, by the name of the input."""
        return {socket.name: value for socket in self.inputs if isinstance(socket, InputSocket) and (value := socket.value) is not None}

    def vary(self, values: Mapping[str, ControlValue | None], /) -> Outcome[None]:
        """Holds values here for inputs by their names, in the units of the listing. `None` gives an input back to the shared design.

        Returns:
            Nothing, or a fault naming the inputs the design does not offer, with every value as it was.
        """
        offered = {socket.name: socket for socket in self.inputs if isinstance(socket, InputSocket) and socket.constant is not None}
        if unknown := tuple(name for name in values if name not in offered):
            return Error(Fault.of(Reason.OUTSIDE, self, unknown, member=tuple(offered)))
        for name, value in values.items():
            offered[name].vary(value)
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
        _sockets(self.inputs, {"surface": (SurfaceSocket, "Surface"), "relief": (SurfaceSocket, "Measured Relief")})


class StageSettings(NodeSettings, frozen=True, kw_only=True):
    """What an edit gives a stage node: the step it stands for now, with what its slots point to."""

    step: Step
    pointers: Mapping[str, Pointer]

    @property
    @override
    def digest_form(self) -> object:
        return self.step.document, {path: str(pointer) for path, pointer in self.pointers.items()}

    @override
    def holds(self, live: bpy.types.Node, _namespace: str, /) -> Outcome[bool]:
        return Ok(False)

    @override
    def apply(self, live: bpy.types.Node, _namespace: str, _scope: ExitStack | None, rollback: ExitStack, /) -> Outcome[None]:
        if not isinstance(live, StageNode):
            return Error(Fault.of(Reason.OUTSIDE, live, type(live), member=StageNode))
        if live.listed is not None:
            rollback.callback(live.write, live.step, live.pointers)
        return bpy_call(live, live.write, self.step, self.pointers)


# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def writing() -> Generator[None]:
    """Keeps property callbacks from refreshing a node while several of its properties change together."""
    token = _WRITING.set(True)
    try:
        yield
    finally:
        _WRITING.reset(token)


def _stage_of(part: object, /) -> StageNode | None:
    """Finds the stage node a socket or a property group belongs to."""
    owners = (part.node,) if isinstance(part, bpy.types.NodeSocket) else reversed(part.rna_ancestors()) if isinstance(part, bpy.types.PropertyGroup) else ()
    return next((owner for owner in owners if isinstance(owner, StageNode)), None)


def _refreshed(slot: MaterialDesignSlot, /) -> None:
    node = None if _WRITING.get() else _stage_of(slot)
    if node is not None:
        node.refresh()


def _marks(context: bpy.types.Context, /) -> tuple[str, ...]:
    """Attributes that can mark edges of the active mesh."""
    mesh = None if context.active_object is None else context.active_object.data
    held = mesh.attributes if isinstance(mesh, bpy.types.Mesh) else ()
    return tuple(attribute.name for attribute in held if attribute.domain == "EDGE" and attribute.data_type in {"BOOLEAN", "FLOAT"} and not attribute.name.startswith("."))


def _presets(node: StageNode | None, path: str, /) -> tuple[tuple[str, str], ...]:
    """Presets of a stage or of a record inside it, with where each comes from."""
    part = None if node is None else node.outline.parts.get(path)
    return () if part is None else tuple((name, preset.source) for name, preset in part.bases.items())


@lru_cache(maxsize=512)
def _outlined(stage: Stage, entries: tuple[tuple[str, str], ...], /) -> Step:
    """A stage with the entries of its lists, each by its path and name, and no value, laid out once."""
    return Step(place="", stage=stage, document=nested_record((path_steps(f"{path}.name"), name) for path, name in entries))


def _given(stage: Stage, parts: Mapping[str, Part], bases: Mapping[str, str], /) -> dict[str, object]:
    """States what presets give a stage, one for all of it at an empty path or some for records inside it by theirs, and nothing without any."""
    if "" in bases:
        return stage.document(bases[""])
    inside = [(path_steps(path), parts[path].document(parts[path].bases[base])) for path, base in bases.items() if path in parts and base in parts[path].bases]
    return {"stage": stage.name, **nested_record(inside)} if bases else {}


def _responses(step: Step, /) -> dict[str, Mapping[str, object]]:
    """Answers a stage gives to quantities it works out itself, by path."""
    held = ((path, stated(step.document, path)) for path, slot in step.slots.items() if slot.kind is SlotKind.RESPONSE)
    return {path: {"knots": answer} if isinstance(answer, list) else msgspec.convert(answer, dict[str, object]) for path, answer in held if isinstance(answer, list | Mapping)}


def _stated(step: Step, /) -> Iterator[tuple[str, object]]:
    """Yields what the document of a step states by path: names and presets of records, answers, values, and what each control follows."""
    yield from (
        (f"{path}.{key}", text) for path, entry in step.entries.items() if path for key, text in (("name", entry.name), ("base", entry.base), ("source", entry.source)) if text not in {None, ""}
    )
    yield from _responses(step).items()
    yield from step.values.items()
    yield from followers(step.document)


def _move(rows: PropertyCollection[MaterialDesignSlot] | bpy.types.NodeInputs | bpy.types.NodeOutputs, held: list[str], name: str, index: int, /) -> None:
    """Moves a row or socket to its place among those already in order."""
    if held[index] != name:
        at = held.index(name)
        rows.move(at, index)
        held.insert(index, held.pop(at))


def _rows(rows: PropertyCollection[MaterialDesignSlot], names: Iterable[str], /) -> None:
    """Keeps one row for each name in their order, and drops the rest. A button somebody drags is known by the place of its row, so lists stand before the entries they gain and lose."""
    wanted = dict.fromkeys(names)
    seq.iter(rows.remove)(tuple(index for index in reversed(range(len(rows))) if rows[index].name not in wanted))
    held = [row.name for row in rows]
    kept = frozenset(held)
    for index, name in enumerate(wanted):
        if name not in kept:
            rows.add().name = name
            held.append(name)
        _move(rows, held, name, index)


def _sockets(sockets: bpy.types.NodeInputs | bpy.types.NodeOutputs, wanted: Mapping[str, tuple[type[SurfaceSocket], str]], /) -> None:
    """Brings sockets to the wanted classes and names in order, keeping those already there with their links."""
    seq.iter(sockets.remove)(tuple(socket for socket in sockets if socket.identifier not in wanted or socket.bl_idname != wanted[socket.identifier][0].bl_idname))
    held = [socket.identifier for socket in sockets]
    for index, (identifier, (kind, name)) in enumerate(wanted.items()):
        if identifier not in held:
            sockets.new(kind.bl_idname, name, identifier=identifier).hide_value = True
            held.append(identifier)
        _move(sockets, held, identifier, index)
        if sockets[index].name != name:
            sockets[index].name = name


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["GroupNode", "StageNode"]
