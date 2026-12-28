"""Material designs as node trees: read into a design, written back from one, and changed in place."""

from collections.abc import Callable, Iterable, Iterator, Mapping
from contextlib import ExitStack
from functools import cache, cached_property, reduce
from itertools import chain, count, starmap
from pathlib import Path
from typing import Annotated, Final, override, Self

import bpy
from expression import Error, Ok, option, Some
from expression.collections import seq
import msgspec
import numpy

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.blocks import build_id
from rasm.datablocks.ids.ownership import OwnershipTag
from rasm.datablocks.rna.structs import bpy_type, PropertyCollection
from rasm.materials.designs.controls import document_sizes, outline, stated
from rasm.materials.designs.documents import distinct_names, Element, Laying, name_key, Run, Text
from rasm.materials.designs.nodes import (
    CONSTANT,
    ControlSocket,
    FieldSocket,
    GroupNode,
    GroupSettings,
    input_identifier,
    MaterialDesignSource,
    MeasuredTree,
    OutputNode,
    StageNode,
    StageSettings,
    SurfaceSocket,
    TREE,
)
from rasm.materials.designs.sources import draw_strokes, open_picture, picture_of, read_strokes, Receiver, WAYPOINT
from rasm.nodes.groups.graphs import End, Graph, Link, Node
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.iterables import reachable
from rasm.records.names import label
from rasm.records.transactions import commit
from rasm.textures.materials.designs import Design, Step
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.listing import Listing, Role, Value

# --- [VALUES] ---------------------------------------------------------------------------

NAMESPACE: Final = "material_design"
_OUTPUT: Final = "output"
_GAP: Final = 80.0

# --- [TYPES] ----------------------------------------------------------------------------


class _Relations(msgspec.Struct, frozen=True, eq=False, dict=True):
    """What each node of a tree stands on, through reroutes and past muted nodes."""

    tree: "DesignTree"

    @cached_property
    def _incoming(self) -> Mapping[bpy.types.NodeSocket, bpy.types.NodeLink]:
        return {link.to_socket: link for link in self.tree.links if link.to_socket is not None}

    def _behind(self, link: bpy.types.NodeLink | None, /) -> "StageNode | GroupNode | None":
        """Follows a link to the stage, field or shared design it comes from."""
        outlet, node = (None, None) if link is None else (link.from_socket, link.from_node)
        match node:
            case bpy.types.NodeReroute():
                inlet = node.inputs[0]
            case StageNode() | GroupNode() if not node.mute:
                return node
            case bpy.types.Node():
                inlet = next((held.from_socket for held in node.internal_links if held.to_socket == outlet), None)
            case _:
                return None
        before = self._incoming.get(inlet) if inlet is not None else None
        return None if before is None or before.is_muted else self._behind(before)

    @cached_property
    def _read(self) -> Mapping[bpy.types.Node, Mapping[str, tuple["StageNode | GroupNode", bool]]]:
        """Node behind every linked input with whether it waits, by the input's identifier.

        A link that joins a surface to a control, or a field to a surface, has no meaning and is left
        out, as is a muted link to anything but a control.
        """

        def rows(node: bpy.types.Node, /) -> Iterator[tuple[str, tuple["StageNode | GroupNode", bool]]]:
            for socket in node.inputs:
                link = self._incoming.get(socket)
                found = None if link is None or (link.is_muted and not isinstance(socket, ControlSocket)) else self._behind(link)
                if link is not None and found is not None and _gives_field(found) is not isinstance(socket, SurfaceSocket):
                    yield socket.identifier, (found, link.is_muted)

        return {node: dict(rows(node)) for node in self.tree.nodes if isinstance(node, StageNode | GroupNode | OutputNode)}

    @cached_property
    def sources(self) -> Mapping[bpy.types.Node, Mapping[str, "StageNode | GroupNode"]]:
        """Node behind every linked input, those a control only keeps for later included."""
        return {node: {socket: source for socket, (source, _) in held.items()} for node, held in self._read.items()}

    def paused(self, node: bpy.types.Node, /) -> frozenset[str]:
        """Controls that keep their field and hold their own value, by a muted link."""
        return frozenset(socket for socket, (_, muted) in self._read[node].items() if muted)

    @cached_property
    def output(self) -> OutputNode | None:
        """The output that shows a surface, the first of several."""
        return next((node for node, held in self.sources.items() if isinstance(node, OutputNode) and "surface" in held), None)

    @cached_property
    def steps(self) -> tuple["StageNode | GroupNode", ...]:
        """Stages and shared designs of the shown surface, each after those it stands on, and what a stage joins just before it."""

        def visited(seen: Mapping["StageNode | GroupNode", None], node: "StageNode | GroupNode", /) -> Mapping["StageNode | GroupNode", None]:
            held = self.sources[node]
            return seen if node in seen else {**reduce(visited, (held[name] for name in ("on", "with") if name in held), seen), node: None}

        return () if self.output is None else tuple(visited({}, self.sources[self.output]["surface"]))

    @cached_property
    def main(self) -> tuple["StageNode | GroupNode", ...]:
        """Steps that follow each other to the shown surface."""
        return self.run(self.steps[-1]) if self.steps else ()

    def run(self, last: "StageNode | GroupNode", /) -> tuple["StageNode | GroupNode", ...]:
        """Steps that follow each other up to one."""
        before = self.sources[last].get("on")
        return (last,) if before is None else (*self.run(before), last)

    @cached_property
    def fields(self) -> tuple[StageNode, ...]:
        """Fields the surface follows, those named for others to set, and those beside them that wait for no source."""
        followed = self.followed(self.steps)
        fields = (node for node in self.sources if isinstance(node, StageNode) and node.is_field and not node.mute)
        return tuple(node for node in fields if node in followed or node.label or not (len(node.pictures) or node.strokes))

    def followed(self, steps: Iterable["StageNode | GroupNode"], /) -> frozenset[StageNode]:
        """Fields some steps follow, through the fields those read."""
        walked = reachable(steps, lambda node: (source for source in self.sources[node].values() if _gives_field(source)))
        return frozenset(node for node in walked if isinstance(node, StageNode) and node.is_field)

    @cached_property
    def shared(self) -> frozenset[StageNode]:
        """Fields the design states by name: every named one, and every one that not exactly one input reads."""
        readers = [source for node in (*self.steps, *self.fields) for source in self.sources[node].values() if _gives_field(source)]
        return frozenset(node for node in self.fields if node.label or readers.count(node) != 1)

    @cached_property
    def names(self) -> Mapping["StageNode | GroupNode", str]:
        """Name of every step and field."""
        return self.tree.names

    @cached_property
    def relief(self) -> "StageNode | GroupNode | None":
        """Step somebody chose to measure the relief on."""
        return None if self.output is None else self.sources[self.output].get("relief")

    @cached_property
    def formation(self) -> int:
        """Steps whose relief is measured, those before the wear where nobody chose."""
        usual = next((node for node in reversed(self.main) if not _wears(node)), None)
        last = self.relief if self.relief in self.steps else usual
        return 0 if last is None else self.steps.index(last) + 1


class DesignTree(MeasuredTree):
    """Stages and fields of a material, every relationship between them a link."""

    bl_idname = TREE
    bl_label = "Material Design"
    bl_icon = "MATERIAL"
    bl_use_group_interface = False
    source: Annotated[str, bpy.props.StringProperty(name="Source", description="Where the design comes from")]
    variants: Annotated[str, bpy.props.StringProperty(options={"HIDDEN"})]
    reads: Annotated[PropertyCollection[MaterialDesignSource], bpy.props.CollectionProperty(type=MaterialDesignSource, options={"HIDDEN"})]
    inputs_made: Annotated[int, bpy.props.IntProperty(description="Inputs ever offered, so that a number is never given to another field", min=0, options={"HIDDEN"})]

    @override
    def update(self) -> None:
        """Offers every named field as an input on the nodes that lay this design, and tells Blender what the design reads.

        Blender follows what registered properties of a tree point to and not what those of its nodes do, so
        that stands on the tree too. An edit of a shared design or a painted image then counts as one of
        everything that shows it.
        """
        if self.library is not None:
            return
        taken = set[int]()
        for node in (node for node in self.nodes if isinstance(node, StageNode)):
            named = bool(node.label) and node.is_field
            number = node.input_number if named and node.input_number not in taken else 0
            if named and not number:
                self.inputs_made += 1
                number = self.inputs_made
            if node.input_number != number:
                node.input_number = number
            taken.add(number)
        reads = tuple(dict.fromkeys((*self.laid, *_pointed(self))))
        if tuple(row.item for row in self.reads) != reads:
            self.reads.clear()
            for block in reads:
                self.reads.add().item = block
        self.update_tag()
        seq.iter(GroupNode.arrange)(
            node for tree in bpy.data.node_groups if isinstance(tree, DesignTree) and tree.library is None for node in tree.nodes if isinstance(node, GroupNode) and node.node_tree == self
        )

    @classmethod
    def new(cls, name: str, unit: float, scope: ExitStack | None = None, /) -> Outcome["DesignTree"]:
        """Creates an empty design, its lengths at `unit` meters each, removed again when a given scope unwinds."""

        def measured(tree: bpy.types.NodeTree, /) -> Outcome[DesignTree]:
            if not isinstance(tree, DesignTree):
                return Error(Fault.of(Reason.OUTSIDE, name, type(tree), member=DesignTree))
            tree.unit = unit
            return Ok(tree)

        absent = f"No enabled extension offers {cls.bl_label} trees"
        made = bpy_call(name, bpy.data.node_groups.new, name, TREE).map_error(lambda _: Fault.of(Reason.ABSENT, "Blender", absent, member=TREE))
        return build_id(made, measured, scope)

    # --- [READING]

    @property
    def editable(self) -> Outcome[Self]:
        """The tree itself, or a fault naming the library that holds it."""
        return Ok(self) if self.library is None else Error(Fault.of(Reason.UNWRITABLE, self, f"It belongs to {self.library.filepath}. Vary it on this object, or change it there"))

    @property
    def nested(self) -> tuple["DesignTree", ...]:
        """This tree and every shared design it lays, each once."""
        return tuple(reachable((self,), lambda tree: (node.node_tree for node in _Relations(tree).steps if isinstance(node, GroupNode) and isinstance(node.node_tree, DesignTree))))

    @property
    def attributes(self) -> frozenset[str]:
        """Attributes of the mesh the design reads."""
        return frozenset(slot.attribute for tree in self.nested for node in _Relations(tree).fields for slot in node.pictures if slot.attribute)

    @property
    def sources(self) -> frozenset[bpy.types.ID]:
        """Trees, images and drawn curves the design is made of, those of the designs it lays included."""
        return frozenset(reachable((self,), lambda block: tuple(row.item for row in block.reads if row.item is not None) if isinstance(block, DesignTree) else ()))

    def design(self, library: MaterialLibrary, receiver: Receiver | None = None, /) -> Outcome[Design]:
        """Reads the shown surface as a design, shared designs as the chains it lays.

        `receiver` is what the design is formed over. A control whose field reads an attribute that
        object lacks keeps its own value. Without a receiver the design states each attribute by its
        name and drawn curves where they stand in the world, as a file does.

        Returns:
            Design, or a fault for a picture or curve that cannot be read or a value the library refuses.
        """
        return self._read(library, receiver, whole=False).map(lambda read: read[0])

    def _read(self, library: MaterialLibrary, receiver: Receiver | None, /, *, whole: bool) -> Outcome[tuple[Design, Mapping[tuple[StageNode, str], object]]]:
        trees = self.nested
        relations = {tree: _Relations(tree) for tree in trees}
        if not relations[self].steps:
            return Error(Fault.of(Reason.ABSENT, self, member="surface at its output"))
        missing = next((node for tree in trees for node in relations[tree].steps if isinstance(node, GroupNode) and not isinstance(node.node_tree, DesignTree)), None)
        if missing is not None:
            return Error(Fault.of(Reason.ABSENT, missing, member="shared design"))
        world = receiver or Receiver(frame=numpy.diag((self.unit, self.unit, self.unit, 1.0)), unit=self.unit)
        nodes = tuple(node for tree in trees for node in (*relations[tree].fields, *relations[tree].steps) if isinstance(node, StageNode))
        pictures = (((node, slot.name), Ok(None) if slot.held is None else picture_of(slot.held, _folder(node.id_data), receiver)) for node in nodes for slot in node.pictures)
        drawn = world.strokes or (lambda source, relative: read_strokes(source, world, NAMESPACE, relative=relative))
        strokes = (((node, held.name), Ok(None) if held.drawn is None else drawn(held.drawn, held.relative)) for node in nodes for held in node.strokes)

        def read(supplied: Mapping[tuple[StageNode, str], object], /) -> Outcome[tuple[Design, Mapping[tuple[StageNode, str], object]]]:
            text = _Writer(relations=relations, titles=_titles(trees), supplied=supplied, listing=library.listing, whole=whole).document(self)
            return Design.read(library, text, folder=_folder(self)).map(lambda design: (design, supplied))

        return accumulated(outcome.map(lambda value, place=place: (place, value)) for place, outcome in chain(pictures, strokes)).map(dict).bind(read)

    # --- [WRITING]

    def place(self, design: Design, /) -> Outcome[bool]:
        """Brings the nodes to a design, keeping the node of every step it still holds.

        Chains of the design become shared designs, each a tree of its own that other designs can lay.
        Reroutes, frames, positions, labels and nodes the shown surface does not use stay as they are.

        Returns:
            Whether anything changed, or a fault naming a stage nothing defines or the library a tree belongs to.
        """
        return self._placed(design, None, _Sources())

    def edit(self, library: MaterialLibrary, change: Mapping[str, object] | Callable[[Design], Outcome[Design]], /) -> Outcome[bool]:
        """Changes the design by places and values, or through its own operations, and brings the nodes to the result in one step.

        A picture is stated by a Blender image or an attribute of a mesh too, which its node then points to. A shared design the
        change reaches changes for every material that lays it.

        Returns:
            Whether anything changed, or the fault of the change with every node as it was.
        """
        given = list[tuple[object, bpy.types.Image]]()

        def stated_picture(value: object, /) -> Outcome[object]:
            match value:
                case bpy.types.Image():
                    source = picture_of(value, _folder(self), None)
                    seq.iter(lambda held: given.append((held, value)))(source.to_list())
                    return source.map(lambda held: _picture_text(library.listing, held, value))
                case bpy.types.Attribute():
                    return Ok(value.name)
                case Mapping():
                    return accumulated(stated_picture(held).map(lambda shown, name=name: (name, shown)) for name, held in value.items()).map(dict)
                case list() | tuple():
                    return accumulated(map(stated_picture, value)).map(list)
                case _:
                    return Ok(value)

        def changed(design: Design, /) -> Outcome[Design]:
            if callable(change):
                return change(design)
            return accumulated(stated_picture(value).map(lambda shown, place=place: (place, shown)) for place, value in change.items()).bind(lambda rows: design.edited(dict(rows)))

        return self._read(library, None, whole=True).bind(lambda read: changed(read[0]).bind(lambda design: self._placed(design, read[0], _Sources(slots=read[1], images=tuple(given)))))

    def _placed(self, design: Design, before: Design | None, supplied: "_Sources", /) -> Outcome[bool]:
        chains = {title: tree for tree, title in _titles(self.nested).items() if tree != self}

        def unchanged(name: str, /) -> bool:
            now, then = (None if held is None else msgspec.convert(held.document.get("chains", {}), dict[str, object]).get(name) for held in (design, before))
            return name in chains and before is not None and now == then

        def filled(text: Text, scope: ExitStack, /) -> Outcome[bool]:
            trees, changes = dict[str, DesignTree](), list[bool]()
            for name, run in text.chains.items():
                made = Ok(chains[name]) if name in chains else DesignTree.new(name, self.unit, scope)

                def fill(tree: DesignTree, name: str = name, run: Run = run, /) -> Outcome[bool]:
                    trees[name] = tree
                    return Ok(False) if unchanged(name) else tree._filled(design, run, text.chains, trees, supplied, scope)

                outcome = made.bind(fill)
                if isinstance(outcome, Error):
                    return outcome
                changes.append(outcome.ok)
            return self._filled(design, text.run, text.chains, trees, supplied, scope).map(lambda done: done or any(changes))

        with ExitStack() as scope:
            placed = commit(Text.read(design).bind(lambda text: filled(text, scope)), scope)
        if placed.is_ok():
            source, variants = design.document.get("source"), design.document.get("variants")
            self.source = source if isinstance(source, str) else ""
            self.variants = msgspec.json.encode(variants).decode() if variants else ""
        return placed

    def _filled(self, design: Design, run: Run, chains: Mapping[str, Run], trees: Mapping[str, "DesignTree"], supplied: "_Sources", scope: ExitStack, /) -> Outcome[bool]:
        """Brings the nodes of this one tree to a run."""
        if self.library is not None:
            return self.editable.map(lambda _: False)
        held = _Relations(self)

        def constant(element: Element | None, /) -> bool:
            return element is not None and isinstance(element.holds, Step) and element.holds.stage.name == CONSTANT

        varied = {
            (joint.target, joint.socket): element.holds.values["value"]
            for joint in run.joints
            for element, laying in ((run.elements[joint.source], run.elements[joint.target].holds),)
            if isinstance(laying, Laying) and not element.name and constant(element) and constant(chains[laying.chain].elements.get(f"chains.{laying.chain}.fields.{joint.socket}"))
            if isinstance(element.holds, Step) and "value" in element.holds.values
        }
        inside = {joint.source for joint in run.joints if (joint.target, joint.socket) in varied}
        elements = {place: element for place, element in run.elements.items() if place not in inside}
        joints = tuple(joint for joint in run.joints if joint.source not in inside)
        used = dict.fromkeys((*held.fields, *held.steps))
        nodes = _matched(run, elements, held, used)
        keys = _keys(elements, nodes)

        def content(element: Element, /) -> Outcome[StageSettings | GroupSettings]:
            match element.holds:
                case Step() as step:
                    live = nodes.get(element.place)
                    return _settings(design, step, live if isinstance(live, StageNode) else None, supplied, self.unit, scope)
                case Laying(chain=name, times=times, counter=counter):
                    values = {socket: value for (place, socket), value in varied.items() if place == element.place}
                    return Ok(GroupSettings(tree=trees[name], values=values, times=times, counter=counter))

        def node(element: Element, settings: StageSettings | GroupSettings, /) -> Node:
            live = nodes.get(element.place)
            named = live is not None and held.names[live] == element.name
            return Node(kind=_registered(StageNode if isinstance(settings, StageSettings) else GroupNode), members={} if named else {"label": element.name}, content=Some(settings))

        def end(place: str, socket: str, /, *, output: bool) -> End:
            holds = elements[place].holds
            inside = isinstance(holds, Laying) and not output and socket != "on"
            return End(node=keys[place], socket="out" if output else trees[holds.chain].offered[socket] if inside else socket)

        def graph(contents: tuple[StageSettings | GroupSettings, ...], /) -> Graph:
            wears = {place: element.holds.stage.role is Role.WEAR if isinstance(element.holds, Step) else _wears(trees[element.holds.chain]) for place, element in elements.items()}
            usual = next((element.place for element in reversed(run.main) if not wears[element.place]), None)
            chosen = next((place for place, node in nodes.items() if node == held.relief), None) if run.relief is None else run.relief if run.relief != usual else None
            shown = (("surface", run.surface), ("relief", chosen))
            links = (Link(source=end(joint.source, "", output=True), target=end(joint.target, joint.socket, output=False), muted=joint.paused) for joint in joints)
            ends = (Link(source=end(place, "", output=True), target=End(node=_OUTPUT, socket=name)) for name, place in shown if place is not None)
            placed = {keys[place]: node(element, settings) for (place, element), settings in zip(elements.items(), contents, strict=True)}
            return Graph(kind=type(self), nodes={**placed, _OUTPUT: Node(kind=_registered(OutputNode))}, links=(*links, *ends))

        def installed(desired: Graph, /) -> Outcome[bool]:
            idle = (node for node in self.nodes if isinstance(node, StageNode | GroupNode) and node not in used)
            seq.iter(lambda node: node.pop(NAMESPACE, None))(idle)
            gone = {f"gone_{index}": node for index, node in enumerate(used) if node not in nodes.values()}
            shown = {} if held.output is None else {_OUTPUT: held.output}
            return reconcile_tree(desired, self, NAMESPACE, adopt={**{keys[place]: node for place, node in nodes.items()}, **gone, **shown}, scope=scope)

        placed = accumulated(map(content, elements.values())).map(graph).bind(installed)
        self.update()
        return placed

    @property
    def offered(self) -> Mapping[str, str]:
        """Input behind every named field, by the name of the field."""
        names = self.names
        return {names[node]: input_identifier(node) for node in self.nodes if isinstance(node, StageNode) and node.input_number}

    # --- [RUNS]

    @property
    def runs(self) -> tuple[tuple[StageNode | GroupNode, ...], ...]:
        """Steps in unbroken runs, the shown surface first and each surface joined to it after."""
        held = _Relations(self)

        def joined(runs: tuple[tuple[StageNode | GroupNode, ...], ...], last: StageNode | GroupNode, /) -> tuple[tuple[StageNode | GroupNode, ...], ...]:
            taken = frozenset(chain.from_iterable(runs))
            return runs if last in taken else (*runs, tuple(node for node in held.run(last) if node not in taken))

        return reduce(joined, (*held.main[-1:], *(source for node in reversed(held.steps) for name, source in held.sources[node].items() if name == "with")), ())

    def run_of(self, node: StageNode | GroupNode, /) -> tuple[StageNode | GroupNode, ...]:
        """The run a step stands in, itself alone where the shown surface does not use it."""
        return next((run for run in self.runs if node in run), (node,))

    def reorder(self, old: tuple[StageNode | GroupNode, ...], new: tuple[StageNode | GroupNode, ...], /) -> None:
        """Joins the steps of one run in a new order, on what the run stood on and feeding what it fed."""
        start = next((link.from_socket for link in self.links if old and link.to_socket == old[0].inputs["on"]), None)
        fed = tuple(link.to_socket for link in self.links if old and link.from_node == old[-1] and link.to_socket is not None and link.to_socket.identifier != "relief")
        output = _Relations(self).output or next((node for node in self.nodes if isinstance(node, OutputNode)), None) or self.nodes.new(OutputNode.bl_idname)
        inlets = {node.inputs["on"] for node in (*old, *new)}
        seq.iter(self.links.remove)(tuple(link for link in self.links if link.to_socket in inlets))
        outlets = (*((start,) if start is not None else ()), *(node.outputs["out"] for node in new))
        seq.iter(lambda pair: self.links.new(*pair))(zip(outlets, (node.inputs["on"] for node in (new if start is not None else new[1:]))))
        seq.iter(lambda inlet: self.links.new(outlets[-1], inlet))((fed or (output.inputs["surface"],)) if outlets else ())

    def add(self, stage: str, base: str = "", /, *, after: StageNode | GroupNode | None = None) -> StageNode:
        """Adds a stage at the end of the shown surface or after another step, or a field beside the rest."""
        made = self.nodes.new(StageNode.bl_idname)
        if not isinstance(made, StageNode):
            raise TypeError(made)
        made.stage = stage
        if base:
            made.base = base
        if made.is_field:
            left = min((node.location_absolute.x for node in self.nodes if node != made), default=0.0)
            top = max((node.location_absolute.y for node in self.nodes if node != made), default=0.0)
            made.location_absolute = (left - made.width - _GAP, top)
        else:
            self._insert(made, after)
        return made

    def lay(self, tree: "DesignTree", /, *, after: StageNode | GroupNode | None = None) -> GroupNode:
        """Lays another design as one node, its named fields open to this one and the rest following it."""
        made = self.nodes.new(GroupNode.bl_idname)
        if not isinstance(made, GroupNode):
            raise TypeError(made)
        made.node_tree = tree
        self._insert(made, after)
        return made

    def _insert(self, made: StageNode | GroupNode, after: StageNode | GroupNode | None, /) -> None:
        run = next(iter(self.runs), ()) if after is None else self.run_of(after)
        at = len(run) if after is None else run.index(after) + 1
        beside = run[at - 1] if at else next((node for node in self.nodes if isinstance(node, OutputNode)), None)
        if beside is not None:
            shift = made.width + _GAP
            x, y = beside.location_absolute.x + (beside.width + _GAP if at else -shift), beside.location_absolute.y
            for node in tuple(node for node in self.nodes if at and node != made and node.location_absolute.x >= x and not isinstance(node, bpy.types.NodeFrame)):
                node.location_absolute.x += shift
            made.location_absolute = (x, y)
        self.reorder(run, (*run[:at], made, *run[at:]))

    def remove(self, node: StageNode | GroupNode, /) -> None:
        """Removes a step and joins what stood on either side of it, or removes a field."""
        if not _gives_field(node):
            run = self.run_of(node)
            self.reorder(run, tuple(held for held in run if held != node))
        self.nodes.remove(node)

    def move(self, node: StageNode | GroupNode, offset: int, /) -> None:
        """Moves a step within its run, with the relief measured where it was measured before."""
        run = self.run_of(node)
        others = tuple(held for held in run if held != node)
        at = min(max(run.index(node) + offset, 0), len(others))
        self.reorder(run, (*others[:at], node, *others[at:]))

    def follow(self, node: StageNode | GroupNode, control: str, field: StageNode, /) -> Outcome[None]:
        """Has a control of a stage, a field that combines others or an input of a shared design follow a field.

        A control gets its socket and an answer across its usual range. An input goes by its name.

        Returns:
            Nothing, or a fault for a node that gives no field or a control the node lacks.
        """

        def linked(socket: FieldSocket, /) -> None:
            if isinstance(socket, ControlSocket):
                socket.begin()
            self.links.new(field.outputs["out"], socket)

        return _inlet(node, control).map(linked) if field.is_field else Error(Fault.of(Reason.INVALID, field, "It forms the surface, and a control follows a field"))

    def release(self, node: StageNode | GroupNode, control: str, /) -> Outcome[None]:
        """Returns a control or an input to its own value, and takes the socket of a control off the node."""

        def freed(socket: FieldSocket, /) -> None:
            seq.iter(self.links.remove)(tuple(link for link in self.links if link.to_socket == socket))
            if isinstance(socket, ControlSocket) and isinstance(node, StageNode) and not control.endswith("]"):
                node.hide_control(control)

        return _inlet(node, control).map(freed)

    def measure_after(self, node: StageNode | GroupNode, /) -> None:
        """Measures the relief just after a step, so the ones behind it wear it."""
        output = next((held for held in self.nodes if isinstance(held, OutputNode)), None) or self.nodes.new(OutputNode.bl_idname)
        self.links.new(node.outputs["out"], output.inputs["relief"])

    def rescale(self, unit: float, /) -> None:
        """Holds every length anew at a number of meters per unit, the design itself unchanged."""
        held = {node: StageSettings.of(node) for node in self.nodes if isinstance(node, StageNode)}
        laid = {node: GroupSettings.of(node) for node in self.nodes if isinstance(node, GroupNode)}
        self.unit = unit
        for node, settings in (*held.items(), *laid.items()):
            settings.write(node)


class _Sources(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """What stands behind the pictures and strokes of a design on its way to the nodes.

    - `slots`: What the slot of each live node gave the design it was read into
    - `images`: Blender images an edit handed in, each with what the design states for it
    """

    slots: Mapping[tuple[StageNode, str], object] = {}
    images: tuple[tuple[object, bpy.types.Image], ...] = ()

    def before(self, node: StageNode | None, path: str, /) -> object:
        """What a slot of a live node gave, none for a new node."""
        return None if node is None else self.slots.get((node, path))

    def image(self, stated: object, /) -> bpy.types.Image | None:
        """Image an edit handed in for what a design states."""
        return next((image for held, image in self.images if held is stated or (isinstance(held, str) and held == stated)), None)


class _Writer(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Writes trees as the text of one design. `whole` keeps every shared design in one chain with every step named, for an edit that comes back to the nodes."""

    relations: Mapping[DesignTree, _Relations]
    titles: Mapping[DesignTree, str]
    supplied: Mapping[tuple[StageNode, str], object]
    listing: Listing
    whole: bool

    @cached_property
    def marked(self) -> bool:
        """Whether the library tells what somebody set from what a preset gave."""
        node = self.listing.interface.records.get("material_node")
        return node is not None and "stated" in node.members

    def document(self, tree: DesignTree, /) -> Mapping[str, object]:
        """States a tree as a design, with a chain for every shared design it lays."""
        held = self.relations[tree]
        chains = dict[str, Mapping[str, object]]()
        rows, formed = self._rows(held, frozenset(), chains)
        fields = {held.names[node]: self._stage(held, node, frozenset()) for node in held.fields if node in held.shared and self._bound(held, node, frozenset())}
        variants = msgspec.json.decode(tree.variants or "{}", type=dict[str, object])
        parts = {"formed": rows[:formed], "weathered": rows[formed:], "fields": fields, "chains": chains, "variants": variants, "source": tree.source}
        return {name: part for name, part in parts.items() if part or name == "formed"}

    # --- [STEPS]

    def _rows(self, held: _Relations, given: frozenset[str], chains: dict[str, Mapping[str, object]], /) -> tuple[list[Mapping[str, object]], int]:
        """States the steps of a tree in order, and how many of the rows come before the wear.

        A shared design that holds its own wear, last before the wear of this one, is laid as two chains, so
        that the relief is measured inside it.

        Returns:
            One row for each step, two for a design laid in two, and the count of rows before the wear.
        """
        steps = tuple(zip((None, *held.steps), held.steps))
        named = (source for node in (*held.steps, *held.fields) for socket, source in held.sources[node].items() if socket != "on" and not _gives_field(source))
        reused = {*named, *(source for previous, node in steps for source in (held.sources[node].get("on"),) if source is not None and source != previous)}
        rows, formed = list[Mapping[str, object]](), 0
        for index, (previous, node) in enumerate(steps, 1):
            before, second = (held.sources[node].get(name) for name in ("on", "with"))
            head = {**({} if before == previous else {"on": [] if before is None else held.names[before]}), **({} if second is None else {"with": held.names[second]})}
            title = {"name": held.names[node]} if self.whole or node.label or node in reused else {}
            last = index == held.formation
            first, *rest = (self._stage(held, node, given),) if isinstance(node, StageNode) else self._laid(held, node, given, chains, split=last and held.relief is None and not self.whole)
            rows.extend(({**first, **head, **({} if rest else title)}, *({**row, **title} for row in rest)))
            formed = len(rows) - len(rest) if last else formed
        return rows, formed

    def _laid(self, held: _Relations, node: GroupNode, given: frozenset[str], chains: dict[str, Mapping[str, object]], /, *, split: bool) -> tuple[Mapping[str, object], ...]:
        """States a shared design as the chains it is laid as, and what this node hands to its fields."""
        tree = node.node_tree
        if not isinstance(tree, DesignTree):
            raise TypeError(tree)
        inner, varied = self.relations[tree], node.varied
        named = {inner.names[field]: (identifier, field) for identifier, field in node.fields.items()}
        sources = {name: source for name, (identifier, _) in named.items() if (source := held.sources[node].get(identifier)) is not None and self._bound(held, source, given)}
        handed = frozenset(name for name in sources if not self._bound(inner, named[name][1], frozenset()))
        rows, formed = self._rows(inner, handed, chains)
        fields = {inner.names[field]: self._stage(inner, field, handed) for field in inner.fields if field in inner.shared and self._bound(inner, field, handed)}
        earlier, later = inner.steps[: inner.formation], inner.steps[inner.formation - (len(rows) > len(inner.steps)) :]
        crossing = (source for step in (*later, *inner.followed(later)) for socket, source in inner.sources[step].items() if socket != "on" or step != later[0])
        divided = split and node.times == 1 and 0 < formed < len(rows) and not any(source in earlier for source in crossing)
        beside = fields.keys() - {inner.names[field] for field in inner.followed(inner.steps)}

        def laid(part: list[Mapping[str, object]], steps: tuple[StageNode | GroupNode, ...], suffix: tuple[str, ...], extra: frozenset[str], /) -> Mapping[str, object]:
            title = " ".join((self.titles[tree], *sorted(handed), *suffix))
            needed = {*(inner.names[field] for field in inner.followed(steps)), *extra}
            chains[title] = {"fields": {name: field for name, field in fields.items() if name in needed}, "stages": part}
            offered = {
                **{name: self._stage(inner, named[name][1], handed, value) for name, value in varied.items() if name in named},
                **{name: self._field(held, source, given) for name, source in sources.items()},
            }
            repeat = {"repeat": {"times": node.times, **({"field": node.counter} if node.counter in needed else {})}} if node.times > 1 else {}
            return {"chain": title, "fields": {name: field for name, field in offered.items() if name in needed}, **repeat}

        counted = frozenset(beside | ({node.counter} & fields.keys()))
        return (laid(rows[:formed], earlier, (), counted), laid(rows[formed:], later, ("wear",), frozenset())) if divided else (laid(rows, inner.steps, (), counted),)

    def _stage(self, held: _Relations, node: StageNode, given: frozenset[str], value: Value | None = None, /) -> Mapping[str, object]:
        """States a stage or field, each control by what it follows and the number it returns to, or a constant field at another value."""
        settings = StageSettings.of(node)
        varied = settings if value is None else msgspec.structs.replace(settings, values={**settings.values, "value": value}, author=(settings.author or frozenset()) | {"value"})
        read = {path: source for path, source in held.sources[node].items() if path not in {"on", "with"}}
        named = {path: held.names[source] for path, source in read.items() if not _gives_field(source)}
        fields = {path: self._field(held, source, given) for path, source in read.items() if _gives_field(source) and self._bound(held, source, given)}
        supplied = {path: shown for (owner, path), source in self.supplied.items() if owner == node and (shown := self._supply(node, path, source)) is not None}
        reads = {path: fields[path] for path in node.reads if path in fields}
        following = {path: field for path, field in fields.items() if path not in reads}
        return varied.document(following, {**supplied, **named, **reads}, paused=held.paused(node), marked=self.marked)

    def _supply(self, node: StageNode, path: str, source: object, /) -> object:
        """States a picture with whether it holds color, where the library asks, and drawn places as they are."""
        slot = next((slot for slot in node.pictures if slot.name == path), None)
        return source if slot is None else _picture_text(self.listing, "" if source is None else source, None if slot.attribute else slot.image)

    # --- [FIELDS]

    def _bound(self, held: _Relations, node: StageNode | GroupNode, given: frozenset[str], /) -> bool:
        """Whether a field has every source it reads, those of the fields it combines included, or another is handed in its place."""
        ready = all(source is not None for (owner, _), source in self.supplied.items() if owner == node)
        combined = (held.sources[node][path] for path in (node.reads if isinstance(node, StageNode) else ()) if path in held.sources[node])
        return self.whole or held.names[node] in given or (node in held.fields and ready and all(self._bound(held, source, given) for source in combined))

    def _field(self, held: _Relations, node: StageNode | GroupNode, given: frozenset[str], /) -> object:
        """States a field by its name, or in line where one control alone reads it."""
        return self._stage(held, node, given) if isinstance(node, StageNode) and node not in held.shared else held.names[node]


# --- [OPERATIONS] -----------------------------------------------------------------------


def _folder(tree: bpy.types.NodeTree, /) -> Path:
    return Path(bpy.path.abspath("//", library=tree.library))


def _registered(kind: type[bpy.types.Node], /) -> type[bpy.types.Node]:
    match bpy_type(bpy.types.Node, kind.bl_idname):
        case Ok(found):
            return found
        case Error(faults):
            raise LookupError("\n".join(fault.message for fault in faults))


# --- [RELATIONS]


def _gives_field(node: bpy.types.Node, /) -> bool:
    return isinstance(node, StageNode) and node.is_field


def _inlet(node: StageNode | GroupNode, control: str, /) -> Outcome[FieldSocket]:
    """Finds what takes a field on a node: a control by its path, or an input of a shared design by its name."""
    found = next((socket for socket in node.inputs if isinstance(socket, FieldSocket) and control in {socket.identifier, socket.name if isinstance(node, GroupNode) else ""}), None)
    held = node.control(control).to_optional() if found is None and isinstance(node, StageNode) else found
    return option.of_optional(held).to_result_with(lambda: Fault.of(Reason.ABSENT, node, member=control))


def _pointed(tree: DesignTree, /) -> tuple[bpy.types.ID, ...]:
    """Images and drawn curves the nodes of one tree point to."""
    nodes = tuple(node for node in tree.nodes if isinstance(node, StageNode))
    return (*(slot.image for node in nodes for slot in node.pictures if slot.image and not slot.attribute), *(held.drawn for node in nodes for held in node.lists if held.drawn))


def _wears(step: StageNode | GroupNode | DesignTree, /) -> bool:
    """Whether a step only removes or deposits matter, as a shared design does whose every step is wear."""
    match step:
        case StageNode():
            return step.listed.map(lambda stage: stage.role is Role.WEAR).default_value(value=False)
        case DesignTree():
            return all(map(_wears, _Relations(step).main))
        case _:
            return isinstance(step.node_tree, DesignTree) and _wears(step.node_tree)


def _titles(trees: Iterable[DesignTree], /) -> Mapping[DesignTree, str]:
    """Name of each tree as a chain."""
    return distinct_names((tree, tree.name) for tree in trees)


# --- [PLACING]


def _picture_text(listing: Listing, source: object, image: bpy.types.Image | None, /) -> object:
    """States a picture as a design does, with whether it holds color where the library asks."""
    color = image is not None and not image.colorspace_settings.is_data
    return {"path": source, "content": "color" if color else "data"} if "field_picture_content" in listing.interface.cases else source


def _settings(design: Design, step: Step, live: StageNode | None, supplied: _Sources, unit: float, scope: ExitStack, /) -> Outcome[StageSettings]:
    """Reads what the node of a step holds, a control that follows a field by the number it returns to.

    An image or drawn curve the live node already shows stays on it.

    Returns:
        Settings in the units of the listing, or the fault of a picture that cannot be opened.
    """
    listing, document = design.library.listing, step.document
    strokes = tuple(path for path, part in outline(step.stage, listing, document_sizes(step.stage, listing, document)).lists.items() if part == WAYPOINT)
    sizes = tuple((path, 0 if path in strokes else size) for path, size in document_sizes(step.stage, listing, document))
    held = outline(step.stage, listing, sizes)
    name = step.name or label(step.stage.name)

    def picture(path: str, /) -> Outcome[tuple[str, bpy.types.Image | str]]:
        value = stated(document, path)
        file, data = (str(value.get("path", "")), value.get("content") == "data") if isinstance(value, Mapping) else (value if isinstance(value, str) else "", False)
        place = f"{step.place}.{path}"
        plane = design.pictures.get(place, design.pictures.get(f"{place}.path"))
        slot = next((slot for slot in live.pictures if slot.name == path), None) if live is not None else None
        before, given = supplied.before(live, path), supplied.image(file if plane is None else plane)
        same = before is not None and (before is plane if plane is not None else before == file)
        held = given or (slot.held if same and slot is not None else None)
        return open_picture(file, plane, design.folder, name, scope, data=data).map(lambda image: (path, image)) if held is None else Ok((path, held))

    def drawn(path: str, /) -> Outcome[tuple[str, tuple[bpy.types.Object, bool]]]:
        rows = stated(document, path)
        listed = next((row for row in live.lists if row.name == path), None) if live is not None else None
        same = listed is not None and listed.drawn is not None and _alike(supplied.before(live, path), rows)
        return Ok((path, (listed.drawn, listed.relative))) if same else draw_strokes(rows, name, unit, scope).map(lambda item: (path, (item, True)))

    answers = {
        path: {name: value for name, value in (answer if isinstance(answer, Mapping) else {"knots": answer}).items() if name not in {"field", "value", "follows"}}
        for path in (*held.controls, *(f"{path}[{lane}]" for path, control in held.controls.items() for lane in range(control.lanes)), *held.guides, *held.responses)
        for answer in (stated(document, path),)
        if isinstance(answer, Mapping | list) and not (path in held.controls and isinstance(answer, list))
    }
    usual = held.usual({path: entry.base for path, entry in step.entries.items() if entry.base is not None})

    def value(path: str, standard: Value, /) -> Value:
        """Number, lanes or name a control holds, one number standing for all of its lanes."""

        def own(row: object, otherwise: Value, /) -> Value:
            row = row.get("value") if isinstance(row, Mapping) else row
            return otherwise if row is None else row if isinstance(row, str) else held.controls[path].number(msgspec.convert(row, float))

        match stated(document, path), standard:
            case list() as lanes, tuple():
                return tuple(starmap(own, zip(lanes, standard, strict=True)))
            case Mapping(value=list() as lanes), tuple():
                return tuple(starmap(own, zip(lanes, standard, strict=True)))
            case row, tuple():
                return tuple(own(row, lane) for lane in standard)
            case row, _:
                return own(row, standard)

    places = document.get("stated")
    entries = {path: {key: text for key, text in msgspec.structs.asdict(entry).items() if text} for path, entry in step.entries.items() if path}
    filled = tuple(path for path in strokes if stated(document, path))
    return accumulated(map(picture, held.pictures)).bind(
        lambda images: accumulated(map(drawn, filled)).map(
            lambda curves: StageSettings(
                stage=step.stage.name,
                base=step.entries[""].base or "",
                source=step.entries[""].source or "",
                values={path: value(path, standard) for path, standard in usual.items()},
                author=frozenset(map(str, places)) & held.controls.keys() if isinstance(places, list) else None,
                entries={path: entry for path, entry in entries.items() if entry},
                sizes=dict(sizes),
                drawn=dict(curves),
                pictures={path: image for path, image in images if image},
                answers=answers,
            )
        )
    )


def _alike(before: object, rows: object, /) -> bool:
    """Whether two lists of places along strokes agree at the precision a shader reads."""
    if not isinstance(before, tuple | list) or not isinstance(rows, tuple | list) or len(before) != len(rows):
        return False
    first, second = (numpy.array([(*row["position"], row.get("width", 0.0), row.get("pressure", 1.0)) for row in held], numpy.float32) for held in (before, rows))
    return numpy.allclose(first, second, rtol=1e-5, atol=1e-6)


def _matched(run: Run, elements: Mapping[str, Element], held: _Relations, used: Iterable[StageNode | GroupNode], /) -> Mapping[str, StageNode | GroupNode]:
    """Finds the live node of each element: by name, then by what reads it, then the first free one of its kind."""
    by_name = {(_gives_field(node), held.names[node]): node for node in used}
    found = {place: node for place, element in elements.items() if element.name and (node := by_name.get((element.is_field, element.name))) is not None}
    readers = {joint.source: joint for joint in run.joints}

    def alike(element: Element, node: bpy.types.Node, /) -> bool:
        return node.stage == element.holds.stage.name if isinstance(element.holds, Step) and isinstance(node, StageNode) else isinstance(element.holds, Laying) and isinstance(node, GroupNode)

    def reading(place: str, /) -> StageNode | GroupNode | None:
        """Node that hands the reader of an element what the element hands it."""
        joint = readers.get(place)
        reader = None if joint is None else found.get(joint.target) or reading(joint.target)
        return None if reader is None or joint is None else held.sources[reader].get(joint.socket)

    for place, element in elements.items():
        node = reading(place) if place not in found else None
        if node is not None and node not in found.values() and alike(element, node):
            found[place] = node
    free = [node for node in used if node not in found.values()]
    for place, element in elements.items():
        node = next((node for node in free if place not in found and alike(element, node)), None)
        if node is not None:
            free.remove(node)
            found[place] = node
    return found


def _keys(elements: Mapping[str, Element], nodes: Mapping[str, bpy.types.Node], /) -> Mapping[str, Identifier]:
    """Gives each element the key its node has, or a new one read from its name."""
    held = {place: OwnershipTag.read(NAMESPACE, node).map(lambda mark: mark.key).to_optional() for place, node in nodes.items()}
    taken = {key for key in held.values() if key is not None} | {_OUTPUT}

    @cache
    def keyed(place: str, /) -> Identifier:
        present, element = held.get(place), elements[place]
        if present is not None:
            return present
        stem = name_key(element.name or (element.holds.stage.name if isinstance(element.holds, Step) else element.holds.chain))
        key = next(key for index in count(1) if (key := stem if index == 1 else f"{stem}_{index}") not in taken)
        taken.add(key)
        return key

    return {place: keyed(place) for place in elements}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["DesignTree"]
