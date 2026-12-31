"""Material designs as node trees: read into a design, written back from one, and changed in place."""

from collections.abc import Callable, Iterable, Iterator, Mapping
from contextlib import ExitStack
import ctypes
import dataclasses
from functools import partial
from itertools import starmap
from pathlib import Path
from types import MappingProxyType
from typing import Annotated, Final, override, Self

import bpy
from expression import Error, Ok
from expression.collections import seq
import msgspec

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.blocks import build_id
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.structs import bpy_type
from rasm.datablocks.rna.values import length_scale
from rasm.materials.designs.nodes import (
    ControlSocket,
    FieldSocket,
    GAP,
    GroupNode,
    InputSocket,
    MaterialDesignSlot,
    OutputNode,
    Pointer,
    StagedTree,
    StageNode,
    StageSettings,
    SurfaceSocket,
    TREE,
    writing,
)
from rasm.materials.designs.sources import draw_strokes, Drawn, DrawnObject, MarkedEdges, open_picture, picture_of, read_strokes, Receiver, WAYPOINT
from rasm.materials.designs.wiring import distinct_names, Laying, Text, Wiring
from rasm.nodes.groups.graphs import End, Graph, Link, Node
from rasm.nodes.trees.chains import Chain
from rasm.nodes.trees.keys import KeyedTree
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.records.faults import completed, Fault, keyed, named, Outcome, present, Reason, typed
from rasm.records.iterables import reachable
from rasm.records.transactions import commit, unwrap
from rasm.textures.materials.designs import Design, Step
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.listing import ControlValue, Role, SlotKind, stated

# --- [VALUES] ---------------------------------------------------------------------------

NAMESPACE: Final = "material_design"
_OUTPUT: Final = "output"

_CHAIN: Final = Chain(
    carries=lambda socket: isinstance(socket, SurfaceSocket) and not isinstance(socket, FieldSocket),
    end=lambda tree: max((node.inputs["surface"] for node in tree.nodes if isinstance(node, OutputNode)), key=lambda socket: socket.is_linked, default=None),
    follows=lambda socket: socket.identifier != "relief",
    gap=GAP,
)

# --- [TYPES] ----------------------------------------------------------------------------


class DesignTree(StagedTree):
    """Stages and fields of a material, every relationship between them a link."""

    bl_idname = TREE
    bl_label = "Material Design"
    bl_icon = "MATERIAL"
    bl_use_group_interface = False
    seed: Annotated[
        int,
        bpy.props.IntProperty(
            name="Seed",
            description="Draw of the whole design. Zero keeps the original stage seeds. Negative values hold the upper half of the unsigned range",
            update=lambda tree, _context: tree.update_tag(),
        ),
    ]
    notes: Annotated[str, bpy.props.StringProperty(description="What the design states beside its stages, fields and chains, as its source and its variants", options={"HIDDEN"}, default="{}")]

    @classmethod
    def new(cls, name: str, scope: ExitStack | None = None, /, *, design: Design | None = None) -> Outcome["DesignTree"]:
        """Create a tree, discarding it if initial placement fails or the given scope unwinds."""
        absent = Fault.of(Reason.ABSENT, "Blender", f"No enabled extension offers {cls.bl_label} trees", member=TREE)
        made = bpy_call(name, lambda: bpy.data.node_groups.new(name, TREE))  # ty: ignore[invalid-argument-type]
        tree = made.bind(partial(typed, DesignTree, name)).map_error(lambda _: absent)
        return build_id(tree, lambda held: Ok(held) if design is None else held.place(design).map(lambda _: held), scope)

    @override
    def update(self) -> None:
        """Has a design whose nodes or links changed count as edited."""
        if not self.is_linked:
            self.offer()
            self.update_tag()

    def offer(self) -> None:
        """Settles the design, and offers its named fields under their names on every node that lays it."""
        self.settle()
        seq.iter(GroupNode.arrange)(node for tree in design_trees() if not tree.is_linked for node in tree.nodes if isinstance(node, GroupNode) and node.node_tree == self)

    # --- [READING]

    @property
    def editable(self) -> Outcome[Self]:
        """The tree itself, or a fault naming the library that holds it."""
        origin = self if self.override_library is None else self.override_library.reference
        source = None if origin is None else origin.library
        return Ok(self) if source is None else Error(Fault.of(Reason.UNWRITABLE, self, f"It belongs to {source.filepath}. Vary it on this object, or change it there"))

    @property
    def wiring(self) -> Wiring[StageNode | GroupNode]:
        """What each step and field hands to the next, through reroutes and past muted nodes.

        A link that joins a surface to a control, or a field to a surface, has no meaning and is left out, as is one
        that closes a circle, and a muted link to anything but a control.
        """
        feeding = {link.to_socket: link for link in self.links if link.is_valid}
        nodes = tuple(node for node in self.nodes if isinstance(node, StageNode | GroupNode) and not node.mute)

        def role(node: StageNode | GroupNode, /) -> Role | None:
            if isinstance(node, StageNode):
                return node.role
            laid = node.node_tree.wiring if isinstance(node.node_tree, DesignTree) else None
            return Role.SUBSTANCE if laid is None else laid.role

        def origin(link: bpy.types.NodeLink, passed: frozenset[bpy.types.Node] = frozenset(), /) -> StageNode | GroupNode | None:
            node = link.from_node
            if node is None or node in passed or (isinstance(node, StageNode | GroupNode) and not node.mute):
                return node if node not in passed and isinstance(node, StageNode | GroupNode) else None
            bypassed = next((held.from_socket for held in node.internal_links if held.to_socket == link.from_socket), None)
            before = feeding.get(node.inputs[0] if isinstance(node, bpy.types.NodeReroute) else bypassed)
            return None if before is None or before.is_muted else origin(before, passed | {node})

        def taken(node: bpy.types.Node, /) -> Iterator[tuple[str, StageNode | GroupNode, bool]]:
            for socket in node.inputs:
                link = feeding.get(socket)
                source = None if link is None or (link.is_muted and not isinstance(socket, ControlSocket)) else origin(link)
                if link is not None and source is not None and (roles[source] is Role.FIELD) is isinstance(socket, FieldSocket):
                    yield socket.name if isinstance(socket, InputSocket) else socket.identifier, source, link.is_muted

        roles = {node: role(node) for node in nodes}
        held, names = {node: tuple(taken(node)) for node in nodes}, self.names
        ends = ({path: source for path, source, _ in taken(node)} for node in self.nodes if isinstance(node, OutputNode))
        shown = next((end for end in ends if "surface" in end), {})
        return Wiring(
            roles=roles,
            names={node: names[node] for node in nodes},
            sources={node: {path: source for path, source, _ in rows} for node, rows in held.items()},
            paused=frozenset((node, path) for node, rows in held.items() for path, _, muted in rows if muted),
            surface=shown.get("surface"),
            relief=shown.get("relief"),
        )

    @property
    def nested(self) -> Mapping["DesignTree", Wiring[StageNode | GroupNode]]:
        """What this tree and every shared design its surface lays hand on, each once."""
        held = dict[DesignTree, Wiring[StageNode | GroupNode]]()

        def inside(tree: DesignTree, /) -> Iterator[DesignTree]:
            held[tree] = tree.wiring
            return (node.node_tree for node in held[tree].steps if isinstance(node, GroupNode) and isinstance(node.node_tree, DesignTree))

        return {tree: held[tree] for tree in reachable((self,), inside)}

    @property
    def attributes(self) -> frozenset[str]:
        """Attributes of the mesh the design reads."""
        nodes = (node for tree in reachable((self,), lambda held: held.laid) for node in tree.nodes if isinstance(node, StageNode))
        painted = {node: names for node in nodes if (names := tuple(name for slot in node.slots for name in (slot.attribute, slot.edges) if name))}
        return frozenset(name for wiring in (self.nested.values() if painted else ()) for field in wiring.fields for name in painted.get(field, ()))

    @property
    def sources(self) -> frozenset[bpy.types.ID]:
        """Trees, images and drawn curves the design is made of, those of the designs it lays included."""
        return frozenset(reachable((self,), lambda block: tuple(row.item for row in block.reads if row.item is not None) if isinstance(block, DesignTree) else ()))

    @property
    def folder(self) -> Path:
        """Folder the images of its text are relative to."""
        return Path(bpy.path.abspath("//", library=self.library))

    def design(self, library: MaterialLibrary, receiver: Receiver | None = None, /) -> Outcome[Design]:
        """Reads the shown surface as a design, shared designs as the chains it lays.

        `receiver` is what the design is formed over. A control whose field reads an attribute that
        object lacks keeps its own value. Without a receiver the design states each attribute by its
        name and drawn curves where they stand in the world, and leaves out strokes along edges, which have no mesh.

        Returns:
            Design, or a fault for a picture or curve that cannot be read or a value the library refuses.
        """
        world = receiver or Receiver.plane()
        drawn = world.strokes or (lambda source: read_strokes(source, world, NAMESPACE))

        def supplied(tree: DesignTree, slot: MaterialDesignSlot, /) -> Outcome[object]:
            match slot.shown:
                case None:
                    return Ok(None)
                case DrawnObject() | MarkedEdges() as strokes:
                    return drawn(strokes)
                case picture:
                    return picture_of(picture, tree.folder, receiver)

        return self._read(library, supplied, whole=False)

    def _read(self, library: MaterialLibrary, supplied: Callable[["DesignTree", MaterialDesignSlot], Outcome[object]], /, *, whole: bool) -> Outcome[Design]:
        """States the trees as one design, every slot by what `supplied` answers for it."""
        wirings = self.nested
        nodes = tuple((tree, node) for tree, held in wirings.items() for node in held.used)

        def lacked(node: StageNode | GroupNode, /) -> str:
            """What a node stands for that neither the file nor the library holds."""
            if isinstance(node, GroupNode):
                return "" if isinstance(node.node_tree, DesignTree) else "shared design"
            return "" if node.listed is not None else f"stage {node.stage} in the shader library"

        lacking = next(((node, member) for _, node in nodes if (member := lacked(node))), None if wirings[self].steps else (self, "surface at its output"))
        if lacking is not None:
            return Error(Fault.of(Reason.ABSENT, lacking[0], member=lacking[1]))
        slots = keyed(((node, slot.name), supplied(tree, slot)) for tree, node in nodes if isinstance(node, StageNode) for slot in node.sources().values())
        writer = slots.map(lambda held: _Writer(wirings=wirings, titles=_titles(wirings), supplied=held, whole=whole))
        return writer.bind(lambda held: Design.read(library, held.document(self), folder=self.folder))

    # --- [WRITING]

    def place(self, design: Design, /) -> Outcome[bool]:
        """Brings the nodes to a design, keeping the node of every step it still holds.

        Chains of the design become shared designs, each a tree of its own that other designs can lay.
        Reroutes, frames, positions, labels and nodes the shown surface does not use stay as they are.

        Returns:
            Whether anything changed, or a fault naming a stage nothing defines or the library a tree belongs to.
        """
        pointers = _Pointers()
        return self._placed(design, self._read(design.library, pointers.supplied, whole=True).to_option().to_optional(), pointers)

    def edit(self, library: MaterialLibrary, places: Mapping[str, object] = MappingProxyType({}), /, *, change: Callable[[Design], Outcome[Design]] = Ok) -> Outcome[bool]:
        """Changes the design through its own operations, then by places and values, and brings the nodes to the result in one step.

        A picture is stated by a Blender image or an attribute of a mesh too, and strokes by a
        `DrawnObject` or `MarkedEdges`. The node then points to those. A shared design the change reaches changes
        for every material that lays it.

        Returns:
            Whether anything changed, or the fault of the change with every node as it was.
        """
        pointers = _Pointers()

        def changed(design: Design, /) -> Outcome[Design]:
            return change(design).bind(lambda held: held.edited({place: pointers.stated(value) for place, value in places.items()}))

        return self._read(library, pointers.supplied, whole=True).bind(lambda before: changed(before).bind(lambda after: self._placed(after, before, pointers)))

    def _placed(self, design: Design, before: Design | None, pointers: "_Pointers", /) -> Outcome[bool]:
        """Brings this tree and one for every chain to a design, in place of the one they were read into."""
        chains = {title: tree for tree, title in _titles(self.nested).items() if tree != self}
        trees = dict[str, DesignTree]()

        def filled(texts: Mapping[str, Text], prior: Mapping[str, Text], scope: ExitStack, /) -> Outcome[bool]:
            def fill(name: str, text: Text, /) -> Outcome[bool]:
                made = Ok(self) if not name else Ok(chains[name]) if name in chains else DesignTree.new(name, scope)

                def brought(tree: DesignTree, /) -> Outcome[bool]:
                    trees[name] = tree
                    same = bool(name) and before is not None and before.value(f"chains.{name}") == design.value(f"chains.{name}")
                    return Ok(False) if name in chains and same else tree._filled(design, text, prior.get(name), trees, pointers, scope)

                return made.bind(brought)

            return completed(starmap(fill, texts.items())).map(any)

        with ExitStack() as scope:
            prior = Ok(dict[str, Text]()) if before is None else Text.read(before)
            placed = commit(Text.read(design).bind(lambda texts: prior.bind(lambda held: filled(texts, held, scope))), scope)
        for _ in placed.to_option().to_list():
            self.seed = ctypes.c_int32(design.seed).value
            self.notes = msgspec.json.encode({name: part for name, part in design.document.items() if name not in {"seed", "formed", "weathered", "fields", "chains"}}).decode()
        return placed

    def _filled(self, design: Design, text: Text, prior: Text | None, trees: Mapping[str, "DesignTree"], pointers: "_Pointers", scope: ExitStack, /) -> Outcome[bool]:
        """Brings the nodes of this one tree to a text, those whose step says what it said before as they are."""
        if self.is_linked:
            return self.editable.map(lambda _: False)
        live, wiring = self.wiring, text.wiring

        stages = {node: node.stage if isinstance(node, StageNode) else None for node in live.roles}
        nodes = text.matched(live, stages)
        stood = {} if prior is None else {node: prior.holds[place] for place, node in prior.matched(live, stages).items()}
        keys = {place: f"step_{index}" for index, place in enumerate(text.holds)}

        def node(place: str, held: Step | Laying, /) -> Outcome[Node]:
            found, name = nodes.get(place), wiring.names[place]
            label = {} if not name or (found is not None and live.names[found] == name) else {"label": name}
            if isinstance(held, Laying):
                members = {**label, "node_tree": IdName.of(trees[held.chain]), "times": held.times, "counter": held.counter}
                return Ok(Node(kind=_registered(GroupNode), members=members))
            before = None if found is None else stood.get(found)
            content = Ok(None) if isinstance(before, Step) and before.document == held.document else pointers.resolved(design, held, scope).map(lambda shown: StageSettings(step=held, pointers=shown))
            return content.map(lambda settings: Node(kind=_registered(StageNode), members=label, content=settings))

        def graph(placed: Mapping[str, Node], /) -> Graph:
            usual = msgspec.structs.replace(wiring, relief=None)
            chosen = next((place for place, node in nodes.items() if node == live.relief), None) if wiring.relief is None else None if usual.formation == wiring.formation else wiring.relief
            links = (
                Link(source=End(node=keys[source], socket="out"), target=End(node=keys[place], socket=path), muted=(place, path) in wiring.paused)
                for place, sources in wiring.sources.items()
                for path, source in sources.items()
            )
            ends = (Link(source=End(node=keys[place], socket="out"), target=End(node=_OUTPUT, socket=path)) for path, place in (("surface", wiring.surface), ("relief", chosen)) if place is not None)
            return Graph(kind=type(self), nodes={**{keys[place]: held for place, held in placed.items()}, _OUTPUT: Node(kind=_registered(OutputNode))}, links=(*links, *ends))

        def varied(changed: bool, /) -> Outcome[bool]:  # ruff: ignore[boolean-annotated-positional-parameter]
            owned = KeyedTree.of(self, NAMESPACE).nodes
            laid = tuple((made, held.values) for place, held in text.holds.items() if isinstance(held, Laying) and isinstance(made := owned[keys[place]], GroupNode) and made.varied != held.values)
            for made, values in laid:
                scope.callback(made.vary, {**dict.fromkeys(values), **made.varied})
            return completed(made.vary({**dict.fromkeys(made.varied), **values}) for made, values in laid).map(lambda _: changed or bool(laid))

        seq.iter(lambda node: node.pop(NAMESPACE, None))(node for node in self.nodes if node not in live.used)
        gone = {f"gone_{index}": node for index, node in enumerate(live.used) if node not in nodes.values()}
        shown = _CHAIN.end(self)
        adopt = {**{keys[place]: node for place, node in nodes.items()}, **gone, **({_OUTPUT: shown.node} if shown is not None and shown.node is not None else {})}
        placed = (
            keyed((place, node(place, held)) for place, held in text.holds.items()).map(graph).bind(lambda desired: reconcile_tree(desired, self, NAMESPACE, adopt=adopt, scope=scope)).bind(varied)
        )
        self.update()
        return placed

    # --- [STEPS]

    @property
    def runs(self) -> tuple[tuple[bpy.types.Node, ...], ...]:
        """Steps in unbroken runs, the shown surface first and each surface joined to it after."""
        wiring = self.wiring
        joined = (wiring.sources[node]["with"] for node in reversed(wiring.steps) if "with" in wiring.sources[node])
        return tuple(filter(None, dict.fromkeys((_CHAIN.nodes(self), *map(_CHAIN.nodes, joined)))))

    def add(self, stage: str, base: str = "", /, *, after: StageNode | GroupNode | None = None) -> StageNode:
        """Adds a stage at the end of the shown surface or after another step, or a field beside the rest, with the fields its preset follows. A name nobody lists, or a listing that cannot be read, raises that fault with the tree as it was."""
        listed = unwrap(self.listing().bind(lambda listing: named("listing", stage, listing.stages)))
        made = self.nodes.new(StageNode.bl_idname)
        if not isinstance(made, StageNode):
            raise TypeError(made)
        with writing():
            made.stage, made.base = stage, base
        made.refresh()
        if listed.role is not Role.FIELD:
            return self._inserted(made, after)
        beside, (x, y) = self.wiring.followed((made,)), made.location_absolute
        others = tuple(node.location_absolute for node in self.nodes if node not in beside)
        _shift(beside, min((place.x for place in others), default=0.0) - made.width - GAP - x, max((place.y for place in others), default=0.0) - y)
        return made

    def lay(self, tree: "DesignTree", /, *, after: StageNode | GroupNode | None = None) -> GroupNode:
        """Lays another design as one node, its named fields open to this one and the rest following it."""
        made = self.nodes.new(GroupNode.bl_idname)
        if not isinstance(made, GroupNode):
            raise TypeError(made)
        tree.settle()
        made.node_tree = tree
        return self._inserted(made, after)

    def remove(self, node: StageNode | GroupNode, /) -> Outcome[None]:
        """Removes a step and joins what stood on either side of it, or removes a field. The fields its preset brought go with it where nobody changed, named or used them since."""
        if isinstance(node, StageNode):
            node.withdraw()
        return Ok(self.nodes.remove(node)) if isinstance(node, StageNode) and node.role is Role.FIELD else _CHAIN.remove(node)

    @staticmethod
    def move(node: StageNode | GroupNode, offset: int, /) -> Outcome[object]:
        """Moves a step within its run, with the relief measured where it was measured before."""
        return _CHAIN.move(node, offset)

    @staticmethod
    def inlet(node: StageNode | GroupNode, control: str, /) -> Outcome[FieldSocket]:
        """Finds what takes a field on a node: a control by its path, or an input of a shared design by its name."""
        found = (
            node.socket(control) if isinstance(node, StageNode) else next((socket for socket in node.inputs if isinstance(socket, InputSocket) and control in {socket.identifier, socket.name}), None)
        )
        return present(node, control, found)

    def follow(self, node: StageNode | GroupNode, control: str, field: StageNode, /) -> Outcome[None]:
        """Has a control of a stage, a field that combines others or an input of a shared design follow a field.

        A control gets its socket and an answer across its usual range. An input goes by its name.

        Returns:
            Nothing, or a fault for a node that gives no field, a control the node lacks, or a field that follows the node itself.
        """

        def linked(socket: FieldSocket, /) -> Outcome[None]:
            if field == node or node in self.wiring.followed((field,)):
                return Error(Fault.of(Reason.INVALID, field, "It follows this node already, and neither can follow the other both ways"))
            if isinstance(socket, ControlSocket):
                socket.begin()
            self.links.new(field.outputs["out"], socket)
            return Ok(None)

        return self.inlet(node, control).bind(linked) if field.role is Role.FIELD else Error(Fault.of(Reason.INVALID, field, "It forms the surface, and a control follows a field"))

    def release(self, node: StageNode | GroupNode, control: str, /) -> Outcome[None]:
        """Returns a control or an input to its own value, and takes the socket of a control off the node."""

        def freed(socket: FieldSocket, /) -> None:
            seq.iter(self.links.remove)(tuple(link for link in self.links if link.to_socket == socket))
            if isinstance(socket, ControlSocket) and isinstance(node, StageNode) and not control.endswith("]"):
                node.drop_socket(control)

        return self.inlet(node, control).map(freed)

    def measure_after(self, node: StageNode | GroupNode, /) -> None:
        """Measures the relief just after a step, so the ones behind it wear it."""
        output = next((held for held in self.nodes if isinstance(held, OutputNode)), None) or self.nodes.new(OutputNode.bl_idname)
        self.links.new(node.outputs["out"], output.inputs["relief"])

    def _inserted[N: StageNode | GroupNode](self, made: N, after: StageNode | GroupNode | None, /) -> N:
        """Puts a step into the surface, the fields it follows beside it."""
        if _CHAIN.end(self) is None:
            self.nodes.new(OutputNode.bl_idname)
        x, y = made.location_absolute
        unwrap(_CHAIN.insert(made, after=after))
        _shift(self.wiring.followed((made,)), made.location_absolute.x - x, made.location_absolute.y - y)
        return made


class _Pointers:
    """What the slots of some nodes point to while their design is edited as text, so an edit reads no picture and no curve and each comes back as it was, on a copy of its step too."""

    def __init__(self) -> None:
        self.images, self.strokes = dict[str, bpy.types.Image](), list[Drawn]()

    def stated(self, value: object, /) -> object:
        """States an image by a word that stands for it, an attribute by its name, and strokes by one place that follows none there is."""
        match value:
            case bpy.types.Image():
                word = f"image://{value.name_full}"
                self.images[word] = value
                return word
            case bpy.types.Attribute():
                return value.name
            case DrawnObject() | MarkedEdges() as strokes:
                self.strokes.append(strokes)
                return [{"position": [0.0, 0.0, 0.0], "from": len(self.strokes)}]
            case Mapping():
                return {name: self.stated(held) for name, held in value.items()}
            case list() | tuple():
                return list(map(self.stated, value))
            case _:
                return value

    def supplied(self, _tree: DesignTree, slot: MaterialDesignSlot, /) -> Outcome[object]:
        """States what a slot points to."""
        return Ok(self.stated(slot.shown))

    def resolved(self, design: Design, step: Step, scope: ExitStack, /) -> Outcome[dict[str, Pointer]]:
        """Finds what each slot of a step points to, a picture or strokes that are new opened or drawn."""
        document, name = step.document, step.name or step.stage.name

        def pointer(path: str, kind: SlotKind, /) -> Outcome[Pointer]:
            held = stated(document, path)
            if kind is SlotKind.PICTURE:
                file, data = (str(held.get("path", "")), held.get("content") == "data") if isinstance(held, Mapping) else (str(held or ""), False)
                return Ok(self.images[file]) if file in self.images else open_picture(file, design.planes.get(file), design.folder, name, scope, data=data)
            match held:
                case [{"from": int(index)}] if 0 < index <= len(self.strokes):
                    return Ok(self.strokes[index - 1])
                case list(rows) if rows:
                    return draw_strokes(rows, name, length_scale(bpy.context.scene), scope).map(lambda item: DrawnObject(item, relative=True))
                case _:
                    return Ok("")

        shown = keyed((path, pointer(path, slot.kind)) for path, slot in step.slots.items() if slot.kind is SlotKind.PICTURE or slot.part == WAYPOINT)
        return shown.map(lambda held: {path: found for path, found in held.items() if found})


@dataclasses.dataclass(slots=True, eq=False, kw_only=True)
class _Writer:
    """Writes trees as the text of one design. `whole` keeps every shared design in one chain with every step named, for an edit that comes back to the nodes.

    A field without the picture or curve it reads waits: the controls that follow it hold their own values. `given`
    names the fields of a shared design that the node laying it hands another in place of, so those wait for nothing.
    """

    wirings: Mapping[DesignTree, Wiring[StageNode | GroupNode]]
    titles: Mapping[DesignTree, str]
    supplied: Mapping[tuple[StageNode, str], object]
    whole: bool
    chains: dict[str, object] = dataclasses.field(default_factory=dict)

    def document(self, tree: DesignTree, /) -> dict[str, object]:
        """States a tree as a design, with a chain for every shared design it lays."""
        rows, formed = self.rows(tree, frozenset())
        parts = {"seed": ctypes.c_uint32(tree.seed).value, "formed": rows[:formed], "weathered": rows[formed:], "fields": self.fields(tree, frozenset()), "chains": self.chains}
        return {**msgspec.json.decode(tree.notes, type=dict[str, object]), **{name: part for name, part in parts.items() if part or name == "formed"}}

    # --- [STEPS]

    def rows(self, tree: DesignTree, given: frozenset[str], /) -> tuple[list[dict[str, object]], int]:
        """States the steps of a tree in order.

        A shared design that holds its own wear, last before the wear of this one, is laid as two chains, so
        that the relief is measured inside it.

        Returns:
            One row for each step, two for a design laid in two, and the count of rows before the wear.
        """
        held, rows, formed = self.wirings[tree], list[dict[str, object]](), 0
        for index, (before, node, behind) in enumerate(zip((None, *held.steps), held.steps, (*held.steps[1:], None)), 1):
            taken, last = held.sources[node], index == held.formation
            parts = [self.stage(tree, node, given)] if isinstance(node, StageNode) else self.laid(tree, node, given, split=last and held.relief is None and not self.whole)
            if (stands := taken.get("on")) != before:
                parts[0]["on"] = [] if stands is None else held.names[stands]
            if "with" in taken:
                parts[0]["with"] = held.names[taken["with"]]
            if self.whole or node.label or any((reader, path) != (behind, "on") for reader, path in held.readers[node]):
                parts[-1]["name"] = held.names[node]
            formed = len(rows) + 1 if last else formed
            rows.extend(parts)
        return rows, formed

    def laid(self, tree: DesignTree, node: GroupNode, given: frozenset[str], /, *, split: bool) -> list[dict[str, object]]:
        """States a shared design as the chains it is laid as, and what this node hands to its fields."""
        inner, outer = node.node_tree, self.wirings[tree]
        if not isinstance(inner, DesignTree):
            raise TypeError(inner)
        held = self.wirings[inner]
        offered = {held.names[field]: field for field in node.fields.values() if field in held.names}
        sources = {name: source for name, source in outer.sources[node].items() if name in offered and not self.waits(tree, source, given)}
        handed = frozenset(name for name in sources if self.waits(inner, offered[name], frozenset()))
        rows, formed = self.rows(inner, handed)
        fields = self.fields(inner, handed)
        values = {
            **{name: self.stage(inner, offered[name], handed, value) for name, value in node.varied.items() if name in offered},
            **{name: self.field(tree, source, given) for name, source in sources.items()},
        }
        earlier, later = held.steps[: held.formation], held.steps[held.formation - (len(rows) > len(held.steps)) :]
        crossing = (source for step in (*later, *held.followed(later)) for path, source in held.sources[step].items() if path != "on" or step != later[0])
        divided = split and node.times == 1 and 0 < formed < len(rows) and not any(source in earlier for source in crossing)

        def lay(part: list[dict[str, object]], needed: Iterable[str], suffix: str, /) -> dict[str, object]:
            title, names = " ".join((self.titles[inner], *sorted(handed), *filter(None, (suffix,)))), frozenset(needed)
            self.chains[title] = {"fields": {name: field for name, field in fields.items() if name in names}, "stages": part}
            repeat = {"repeat": {"times": node.times, **({"field": node.counter} if node.counter in names else {})}} if node.times > 1 else {}
            return {"chain": title, "fields": {name: field for name, field in values.items() if name in names}, **repeat}

        if not divided:
            return [lay(rows, fields, "")]
        return [lay(part, (held.names[field] for field in held.followed(steps)), suffix) for part, steps, suffix in ((rows[:formed], earlier, ""), (rows[formed:], later, "wear"))]

    def stage(self, tree: DesignTree, node: StageNode | GroupNode, given: frozenset[str], value: ControlValue | None = None, /) -> dict[str, object]:
        """States a stage or field, each control by what it follows and the number it returns to, or a constant field at another value."""
        if not isinstance(node, StageNode):
            raise TypeError(node)
        held, slots = self.wirings[tree], node.outline.slots
        taken = {path: source for path, source in held.sources[node].items() if path not in {"on", "with"}}
        waiting = frozenset(path for path, source in taken.items() if held.is_field(source) and self.waits(tree, source, given))
        named = {path: self.field(tree, source, given) if held.is_field(source) else held.names[source] for path, source in taken.items()}
        shown = {path: _picture(slot, source) if slots[path].kind is SlotKind.PICTURE else source or [] for path, slot in node.sources().items() for source in (self.supplied.get((node, path)),)}
        following = {path: field for path, field in named.items() if path not in slots or (slots[path].kind is SlotKind.GUIDE and path not in waiting)}
        read = {path: field for path, field in named.items() if path in slots and slots[path].kind is not SlotKind.GUIDE}
        return node.document(following, {**shown, **read}, paused=waiting.union(path for owner, path in held.paused if owner == node), value=value)

    # --- [FIELDS]

    def fields(self, tree: DesignTree, given: frozenset[str], /) -> dict[str, object]:
        """States the fields a design holds by name: every named one, and every one that not exactly one input reads."""
        held = self.wirings[tree]
        return {held.names[field]: self.stage(tree, field, given) for field in held.fields if field.label or len(held.readers[field]) != 1}

    def field(self, tree: DesignTree, node: StageNode | GroupNode, given: frozenset[str], /) -> object:
        """States a field by its name, or in line where one control alone reads it."""
        held = self.wirings[tree]
        return held.names[node] if node.label or len(held.readers[node]) != 1 else self.stage(tree, node, given)

    def waits(self, tree: DesignTree, node: StageNode | GroupNode, given: frozenset[str], /) -> bool:
        """Whether a field, or one it combines, reads a picture or curve that is not there."""
        held = self.wirings[tree]
        if self.whole or held.names[node] in given or not isinstance(node, StageNode):
            return False
        lacking = any(self.supplied.get((node, path)) is None for path in node.sources())
        read = (source for path, source in held.sources[node].items() if path in node.outline.slots)
        return lacking or any(self.waits(tree, source, given | {held.names[node]}) for source in read)


# --- [OPERATIONS] -----------------------------------------------------------------------


def design_trees() -> tuple[DesignTree, ...]:
    """Every design of the open file, as a list of its own that an edit can add to."""
    return tuple(tree for tree in bpy.data.node_groups if isinstance(tree, DesignTree))


def _shift(nodes: Iterable[bpy.types.Node], x: float, y: float, /) -> None:
    """Moves nodes on the canvas together."""
    for node in nodes:
        node.location_absolute = (node.location_absolute.x + x, node.location_absolute.y + y)


def _registered(kind: type[bpy.types.Node], /) -> type[bpy.types.Node]:
    return unwrap(bpy_type(bpy.types.Node, kind.bl_idname))


def _titles(trees: Iterable[DesignTree], /) -> Mapping[DesignTree, str]:
    """Name of each tree as a chain."""
    return distinct_names(((tree, tree.name) for tree in trees), most=255)


def _picture(slot: MaterialDesignSlot, source: object, /) -> dict[str, object]:
    """States a picture with whether it holds color."""
    color = slot.image is not None and not slot.attribute and not slot.image.colorspace_settings.is_data
    return {"path": "" if source is None else source, "content": "color" if color else "data"}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["DesignTree"]
