"""Material designs as node trees: read into a design, written back from one, and changed in place."""

from collections.abc import Callable, Iterable, Iterator, Mapping
from contextlib import ExitStack
from functools import cache, cached_property, reduce
from itertools import chain, count, pairwise
from pathlib import Path
from typing import Annotated, ClassVar, override

import bpy
from expression import Error, Ok, option, Some
from expression.collections import seq
import msgspec
import numpy
import PyOpenColorIO
from rasm.image_data.pixels.arrays import filled
from rasm.image_data.pixels.conversion import normalized
from rasm.image_data.sources.files import disk_path

from rasm.addons.lifecycle.identity import Identity
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.blocks import build_id
from rasm.datablocks.ids.ownership import OwnershipTag
from rasm.datablocks.rna.structs import bpy_type
from rasm.materials.designs.controls import list_size, outline
from rasm.materials.designs.nodes import ControlSocket, DesignClasses, FlowSocket, MeasuredTree, OutputNode, StageNode, StageSettings
from rasm.nodes.graphs.topology import End, Graph, Link, Node
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.nodes.trees.traversal import feeds, SocketOccurrence, upstream
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.names import label, words
from rasm.records.transactions import commit
from rasm.records.traversal import reachable
from rasm.textures.materials.designs import Design, Step
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.listing import Listing, Plane, Role, Value

# --- [TYPES] ----------------------------------------------------------------------------


class _Relations(msgspec.Struct, frozen=True, eq=False, dict=True):
    """What each node of a tree stands on, through reroutes and past muted nodes."""

    tree: "DesignTree"

    @cached_property
    def sources(self) -> Mapping[StageNode | OutputNode, Mapping[str, StageNode]]:
        """Stage or field behind every linked input, by the input's identifier."""
        follow = upstream(feeds((self.tree,)))

        def origin(occurrence: SocketOccurrence, /) -> StageNode | None:
            match follow(occurrence):
                case None:
                    return occurrence.node if isinstance(occurrence.node, StageNode) else None
                case (first, *_):
                    return origin(first)
                case _:
                    return None

        nodes = (node for node in self.tree.nodes if isinstance(node, StageNode | OutputNode))
        return {node: {socket.identifier: found for socket in node.inputs if socket.is_linked and (found := origin(SocketOccurrence(socket))) is not None} for node in nodes}

    @cached_property
    def output(self) -> OutputNode | None:
        """The output that shows a surface, the first of several."""
        return next((node for node, held in self.sources.items() if isinstance(node, OutputNode) and "surface" in held), None)

    @cached_property
    def steps(self) -> tuple[StageNode, ...]:
        """Stages of the shown surface, each after those it stands on, the main chain last and unbroken."""

        def visited(seen: Mapping[StageNode, None], node: StageNode, /) -> Mapping[StageNode, None]:
            held = self.sources[node]
            return seen if node in seen else {**reduce(visited, (held[name] for name in ("with", "on") if name in held), seen), node: None}

        return () if self.output is None else tuple(visited({}, self.sources[self.output]["surface"]))

    @cached_property
    def fields(self) -> tuple[StageNode, ...]:
        """Fields the surface follows, and those beside them that wait for no picture."""
        followed = frozenset(reachable(self.steps, lambda node: self.sources[node].values()))
        return tuple(node for node in self.sources if isinstance(node, StageNode) and node.is_field and not node.mute and (node in followed or not len(node.pictures)))

    @cached_property
    def names(self) -> Mapping[StageNode, str]:
        """Name of every stage and field in a design: its label, else its key, told apart by a number."""
        taken: set[str] = set()

        def named(node: StageNode, /) -> str:
            stem = node.label.translate(str.maketrans(".[]", "___")).strip() or OwnershipTag.read(self.tree.classes.namespace, node).map(lambda mark: mark.key).default_value(_key(node.stage))
            name = next(name for index in count(1) if (name := stem if index == 1 else f"{stem}_{index}") not in taken)
            taken.add(name)
            return name

        return {node: named(node) for node in self.sources if isinstance(node, StageNode)}

    @cached_property
    def formation(self) -> int:
        """Steps whose relief is measured, those before the wear where nobody chose."""
        chosen = None if self.output is None else self.sources[self.output].get("relief")
        worn = (index for index, node in enumerate(self.steps, 1) if node.listed.map(lambda stage: stage.role is not Role.WEAR).default_value(value=True))
        return self.steps.index(chosen) + 1 if chosen in self.steps else max(worn, default=0)


class DesignTree(MeasuredTree):
    """Stages and fields of a material, every relationship between them a link."""

    bl_label = "Material Design"
    bl_icon = "MATERIAL"
    classes: ClassVar[DesignClasses]
    source: Annotated[str, bpy.props.StringProperty(name="Source", description="Where the design comes from")]

    @override
    def update(self) -> None:
        for link in self.links:
            source, target = link.from_socket, link.to_socket
            if link.is_valid and target is not None and source is not None and not isinstance(link.to_node, bpy.types.NodeReroute) and not isinstance(link.from_node, bpy.types.NodeReroute):
                wanted = self.classes.field if isinstance(target, ControlSocket) else target.bl_idname
                link.is_valid = source.bl_idname == wanted

    # --- [DESIGNS]

    @property
    def attributes(self) -> frozenset[str]:
        """Attributes of the mesh that the design reads."""
        return frozenset(slot.attribute for node in _Relations(self).fields for slot in node.pictures if slot.attribute)

    def design(self, library: MaterialLibrary, /, *, attributes: Mapping[str, Plane] | None = None, named: bool = False) -> Outcome[Design]:
        """Reads the shown surface as a design, painted images as planes and every step under a name where `named`.

        `attributes` holds the planes a mesh supplies. A control whose field reads an attribute they
        lack keeps its own value, and without any the design states each attribute by its name.

        Returns:
            Design, or a fault for a picture that cannot be read or a value the library refuses.
        """
        held = _Relations(self)
        slots = ((node, slot) for node in (*held.fields, *held.steps) for slot in node.pictures)
        planes = accumulated(_picture(self, slot.held, attributes).map(lambda plane, node=node, slot=slot: ((node, slot.name), plane)) for node, slot in slots)

        def stated(pictures: Mapping[tuple[StageNode, str], object], /) -> Mapping[str, object]:
            @cache
            def bound(node: StageNode, /) -> bool:
                """Whether a field has every picture it reads, those it combines included."""
                taken = (held.sources[node][name] for name in ("on", "with") if name in held.sources[node])
                return node in held.fields and all(pictures[node, slot.name] is not None for slot in node.pictures) and all(map(bound, taken))

            def document(node: StageNode, /) -> Mapping[str, object]:
                following = {path: held.names[field] for path, field in held.sources[node].items() if path not in {"on", "with"} and bound(field)}
                slots = {slot.name: picture for slot in node.pictures if (picture := pictures[node, slot.name]) is not None}
                return StageSettings.of(node).document(following, slots)

            reused = {
                source for previous, node in pairwise((None, *held.steps)) if node is not None for name, source in held.sources[node].items() if name == "with" or (name == "on" and source != previous)
            }

            def step(previous: StageNode | None, node: StageNode, /) -> Mapping[str, object]:
                before, second = (held.sources[node].get(name) for name in ("on", "with"))
                return {
                    **document(node),
                    **({"name": held.names[node]} if named or node.label or node in reused else {}),
                    **({} if before == previous else {"on": [] if before is None else held.names[before]}),
                    **({} if second is None else {"with": held.names[second]}),
                }

            steps = [step(previous, node) for previous, node in pairwise((None, *held.steps)) if node is not None]
            fields = {
                held.names[node]: {**document(node), **{name: held.names[source] for name, source in held.sources[node].items() if name in {"on", "with"}}} for node in held.fields if bound(node)
            }
            parts = {"formed": steps[: held.formation], "weathered": steps[held.formation :], "fields": fields, "source": self.source}
            return {name: part for name, part in parts.items() if part or name == "formed"}

        if not held.steps:
            return Error(Fault.of(Reason.ABSENT, self, member="surface at its output"))
        return planes.map(dict).bind(lambda pictures: Design.read(library, stated(pictures), folder=_folder(self)))

    def place(self, design: Design, /) -> Outcome[bool]:
        """Brings the nodes to a design, keeping the node of every step it still holds.

        Reroutes, frames, positions, labels and nodes the shown surface does not use stay as they are.

        Returns:
            Whether anything changed, or a fault naming a field that has no node.
        """
        held, namespace = _Relations(self), self.classes.namespace
        fields = {name: field for name, field in design.fields.items() if isinstance(field, Step)}
        steps = (*fields.values(), *{step.place: step for step in design.steps}.values())
        inline = next((f"{step.place}.{path}" for step in steps for path, law in step.varying.items() if not isinstance(law.field, str) or law.field not in fields), None)
        if inline is not None:
            return Error(Fault.of(Reason.INVALID, inline, "Its field stands alone and has no node. Name it among the fields of the design"))
        used = dict.fromkeys((*held.fields, *held.steps))
        nodes = dict(_matched(steps, {node: held.names[node] for node in used}))
        keys = _keys(steps, {place: OwnershipTag.read(namespace, node).map(lambda mark: mark.key).to_optional() for place, node in nodes.items()})
        output = "output"

        def node(step: Step, settings: StageSettings, /) -> Node:
            live = nodes.get(step.place)
            title = step.name or ""
            kept = live is not None and held.names[live] == title
            return Node(kind=_registered(self.classes.stage), members={} if kept else {"label": title}, content=Some(settings))

        def links(places: tuple[Step, ...], /) -> Iterator[Link]:
            for step in places:
                for name, index in (("on", step.before), ("with", step.second)):
                    if index is not None:
                        yield Link(source=End(node=keys[places[index].place], socket="out"), target=End(node=keys[step.place], socket=name))
                for path, law in step.varying.items():
                    if isinstance(law.field, str):
                        yield Link(source=End(node=keys[fields[law.field].place], socket="out"), target=End(node=keys[step.place], socket=path))

        def graph(settings: tuple[StageSettings, ...], /) -> Graph:
            shown = (("surface", len(design.steps)), *((("relief", design.formation),) if design.formation != _usual_formation(design) else ()))
            ends = (Link(source=End(node=keys[design.steps[at - 1].place], socket="out"), target=End(node=output, socket=name)) for name, at in shown if at)
            wired = tuple(chain(links(tuple(fields.values())), links(design.steps), ends))
            placed = {keys[step.place]: node(step, held) for step, held in zip(steps, settings, strict=True)}
            return Graph(kind=type(self), nodes={**placed, output: Node(kind=_registered(self.classes.output))}, links=tuple(dict.fromkeys(wired)))

        def installed(scope: ExitStack, desired: Graph, /) -> Outcome[bool]:
            stages = tuple(node for node in self.nodes if isinstance(node, StageNode))
            seq.iter(lambda node: node.pop(namespace, None))(node for node in stages if node not in nodes.values())
            claimed = {keys[place]: node for place, node in nodes.items()} | ({} if held.output is None else {output: held.output})
            wanted = {(link.source.node, link.target.node, link.target.socket) for link in desired.links}
            owners = {node: key for key, node in claimed.items()}
            stale = tuple(
                link
                for node, key in owners.items()
                for socket in node.inputs
                for link in self.links
                if link.to_socket == socket and (owners.get(held.sources[node].get(socket.identifier)), key, socket.identifier) not in wanted
            )
            seq.iter(self.links.remove)(stale)
            marked = accumulated(OwnershipTag(key=key).write(namespace, node) for key, node in claimed.items())
            return marked.bind(lambda _: reconcile_tree(desired, self, namespace, scope=Some(scope)))

        with ExitStack() as scope:
            settings = accumulated(_settings(design, step, scope) for step in steps)
            changed = settings.map(graph).bind(lambda desired: installed(scope, desired))
            source = design.document.get("source")
            if changed.is_ok():
                self.source = source if isinstance(source, str) else ""
                seq.iter(self.nodes.remove)(node for node in used if node not in nodes.values())
            return commit(changed, scope)

    def edit(self, library: MaterialLibrary, change: Callable[[Design], Outcome[Design]], /) -> Outcome[bool]:
        """Changes the design through its own operations and brings the nodes to the result, all in one step."""
        return self.design(library, named=True).bind(change).bind(self.place)

    # --- [CHAINS]

    @property
    def chains(self) -> tuple[tuple[StageNode, ...], ...]:
        """Stages in unbroken runs, the shown surface first and each surface joined to it after."""
        held = _Relations(self)

        def run(last: StageNode, taken: frozenset[StageNode], /) -> tuple[StageNode, ...]:
            before = held.sources[last].get("on")
            return (last,) if before is None or before in taken else (*run(before, taken), last)

        def joined(runs: tuple[tuple[StageNode, ...], ...], node: StageNode, /) -> tuple[tuple[StageNode, ...], ...]:
            taken = frozenset(chain.from_iterable(runs))
            return runs if node in taken else (*runs, run(node, taken))

        ends = (*held.steps[-1:], *(source for node in reversed(held.steps) for name, source in held.sources[node].items() if name == "with"))
        return reduce(joined, ends, ())

    def chain_of(self, node: StageNode, /) -> tuple[StageNode, ...]:
        """The run of stages a node stands in, itself alone where the shown surface does not use it."""
        return next((run for run in self.chains if node in run), (node,))

    def rechain(self, old: tuple[StageNode, ...], new: tuple[StageNode, ...], /) -> None:
        """Joins the stages of one run in a new order, on what the run stood on and feeding what it fed."""
        start = next((link.from_socket for link in self.links if old and link.to_socket == old[0].inputs["on"]), None)
        fed = tuple(link.to_socket for link in self.links if old and link.from_node == old[-1] and link.to_socket is not None and link.to_socket.identifier != "relief")
        output = _Relations(self).output or next((node for node in self.nodes if isinstance(node, OutputNode)), None) or self.nodes.new(self.classes.output)
        ends = fed or (output.inputs["surface"],)
        stale = tuple(link for link in self.links if link.to_node in {*old, *new} and link.to_socket is not None and link.to_socket.identifier == "on")
        seq.iter(self.links.remove)(stale)
        for previous, node in pairwise(new):
            self.links.new(previous.outputs["out"], node.inputs["on"])
        if start is not None and new:
            self.links.new(start, new[0].inputs["on"])
        source = new[-1].outputs["out"] if new else start
        if source is not None:
            seq.iter(lambda socket: self.links.new(source, socket))(ends)

    def add(self, stage: str, base: str = "", /, *, after: StageNode | None = None) -> StageNode:
        """Adds a stage at the end of the shown surface or after another, or a field beside the rest."""
        made = self.nodes.new(self.classes.stage)
        if not isinstance(made, StageNode):
            raise TypeError(made)
        made.stage = stage
        if base:
            made.base = base
        run = next(iter(self.chains), ()) if after is None else self.chain_of(after)
        at = len(run) if after is None else run.index(after) + 1
        beside = run[at - 1] if at else next((node for node in self.nodes if isinstance(node, OutputNode)), None)
        if made.is_field:
            left = min((node.location_absolute.x for node in self.nodes if node != made), default=0.0)
            made.location_absolute = (left - made.width - 80.0, beside.location_absolute.y if beside is not None else 0.0)
            return made
        if beside is not None:
            shift = made.width + 80.0
            x, y = beside.location_absolute.x + (beside.width + 80.0 if at else -shift), beside.location_absolute.y
            following = tuple(node for node in self.nodes if node != made and node.location_absolute.x >= x and not isinstance(node, bpy.types.NodeFrame))
            for node in following if at else ():
                node.location_absolute.x += shift
            made.location_absolute = (x, y)
        self.rechain(run, (*run[:at], made, *run[at:]))
        return made

    def remove(self, node: StageNode, /) -> None:
        """Removes a stage and joins what stood on either side of it, or removes a field."""
        run = self.chain_of(node)
        if not node.is_field:
            self.rechain(run, tuple(held for held in run if held != node))
        self.nodes.remove(node)

    def move(self, node: StageNode, offset: int, /) -> None:
        """Moves a stage within its run, with the relief measured where it was measured before."""
        run = self.chain_of(node)
        others = tuple(held for held in run if held != node)
        at = min(max(run.index(node) + offset, 0), len(others))
        self.rechain(run, (*others[:at], node, *others[at:]))

    def rescale(self, unit: float, /) -> None:
        """Holds every length anew at a number of meters per unit, the design itself unchanged."""
        nodes = tuple(node for node in self.nodes if isinstance(node, StageNode))
        held = tuple(map(StageSettings.of, nodes))
        self.unit = unit
        for node, settings in zip(nodes, held, strict=True):
            settings.write(node)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [REGISTRATION]


def design_classes(identity: Identity, listing: Callable[[], Outcome[Listing]], /) -> tuple[type, ...]:
    """Builds the tree, node and socket classes of one extension under its own names."""
    held = DesignClasses.of(identity, listing)

    def built(base: type, name: str, /, **members: object) -> type:
        return type(name, (base,), {"bl_idname": name, "classes": held, **members})

    def colored(*color: float) -> classmethod[type, [], tuple[float, ...]]:
        return classmethod(lambda _cls: color)

    return (
        built(FlowSocket, held.surface, bl_label="Surface", draw_color_simple=colored(0.39, 0.78, 0.39, 1.0)),
        built(FlowSocket, held.field, bl_label="Field", draw_color_simple=colored(0.63, 0.63, 0.63, 1.0)),
        built(ControlSocket, held.control, draw_color_simple=colored(0.63, 0.63, 0.63, 1.0)),
        built(StageNode, held.stage),
        built(OutputNode, held.output),
        built(DesignTree, held.tree),
    )


def new_design_tree(namespace: str, name: str, unit: float, /) -> Outcome[DesignTree]:
    """Creates an empty design tree of the extension registered under a namespace, its lengths at `unit` meters each."""

    def measured(tree: DesignTree, /) -> DesignTree:
        tree.unit = unit
        return tree

    registered = (kind for kind in reachable((DesignTree,), type.__subclasses__) if "bl_rna" in vars(kind) and kind.classes.namespace == namespace)
    found = option.of_optional(next(registered, None)).to_result_with(lambda: Fault.of(Reason.ABSENT, namespace, member=DesignTree))

    def created(kind: type[DesignTree], /) -> Outcome[DesignTree]:
        made = bpy_call(name, bpy.data.node_groups.new, name, kind.bl_idname)
        return made.bind(lambda tree: Ok(tree) if isinstance(tree, DesignTree) else Error(Fault.of(Reason.OUTSIDE, name, type(tree), member=DesignTree)))

    return found.bind(created).map(measured)


# --- [PICTURES]


def _folder(tree: DesignTree, /) -> Path:
    return Path(bpy.path.abspath("//", library=tree.library))


def _picture(tree: DesignTree, held: bpy.types.Image | str | None, attributes: Mapping[str, Plane] | None, /) -> Outcome[object]:
    """States a picture by its file, by the attribute it names, or by its pixels, none for one that is not there."""
    match held:
        case None:
            return Ok(None)
        case str():
            return Ok(held if attributes is None else attributes.get(held))
        case image:
            folder = _folder(tree)
            file = disk_path(image).map(lambda path: str(path.relative_to(folder) if path.is_relative_to(folder) else path))
            return file.to_result(None).or_else_with(lambda _: normalized(image, PyOpenColorIO.GetCurrentConfig(), working="lin_rec709").map(lambda read: read.pixels))


def _image(design: Design, step: Step, slot: str, path: str, scope: ExitStack, /) -> Outcome[bpy.types.Image | str]:
    """Opens the picture of a slot, a name that is no file standing for an attribute of the mesh."""
    plane, file = design.pictures.get(f"{step.place}.{slot}"), design.folder / path
    if plane is not None:
        rows, columns = plane.shape[:2]
        made = bpy_call(slot, bpy.data.images.new, step.name or label(slot), columns, rows, alpha=plane.ndim > 2 and plane.shape[-1] > 3, float_buffer=True)
        opaque = numpy.ascontiguousarray(plane.reshape(rows, columns, -1), numpy.float32)
        return build_id(made, lambda image: filled(image, opaque).bind(lambda _: bpy_call(image, image.pack)).map(lambda _: image), Some(scope))
    return bpy_call(file, bpy.data.images.load, str(file), check_existing=True) if path and file.is_file() else Ok(path)


# --- [STEPS]


def _settings(design: Design, step: Step, scope: ExitStack, /) -> Outcome[StageSettings]:
    """Reads what the node of a step holds, a control that follows a field by the number it returns to."""
    stated = (*step.values, *step.varying)
    held = outline(step.stage, design.library.listing, _sizes(step, design.library.listing, stated))
    slots = ((path, name) for path in held.pictures if isinstance(name := design.value(f"{step.place}.{path}"), str))
    pictures = accumulated(_image(design, step, slot, name, scope).map(lambda image, slot=slot: (slot, image)) for slot, name in slots)
    answers = {path: answer for path in step.varying if isinstance(answer := design.value(f"{step.place}.{path}"), Mapping)}
    usual = held.usual({path: entry.base for path, entry in step.entries.items() if entry.base})

    def returned(path: str, otherwise: Value, /) -> Value:
        value = answers.get(path, {}).get("value")
        return step.values.get(path, otherwise if value is None else msgspec.convert(value, type(otherwise), strict=False))

    def value(path: str, standard: Value, /) -> Value:
        whole = returned(path, standard)
        return tuple(msgspec.convert(returned(f"{path}[{index}]", lane), float) for index, lane in enumerate(whole)) if isinstance(whole, tuple) else whole

    own = step.entries[""]
    entries = {path: {key: text for key, text in msgspec.structs.asdict(entry).items() if text} for path, entry in step.entries.items() if path}
    return pictures.map(
        lambda images: StageSettings(
            stage=step.stage.name,
            base=own.base or "",
            source=own.source or "",
            values={path: value(path, standard) for path, standard in usual.items()},
            entries={path: entry for path, entry in entries.items() if entry},
            pictures=dict(images),
            answers=answers,
        )
    )


def _sizes(step: Step, listing: Listing, paths: tuple[str, ...], sizes: tuple[tuple[str, int], ...] = (), /) -> tuple[tuple[str, int], ...]:
    """Counts the entries of every list a step states, lists inside entries after those around them."""
    found = tuple((path, list_size(paths, path)) for path in outline(step.stage, listing, sizes).lists)
    return found if found == sizes else _sizes(step, listing, paths, found)


def _usual_formation(design: Design, /) -> int:
    return max((index for index, step in enumerate(design.steps, 1) if step.stage.role is not Role.WEAR), default=0)


def _matched(steps: Iterable[Step], names: Mapping[StageNode, str], /) -> Iterator[tuple[str, StageNode]]:
    """Pairs steps with live nodes by name, then the rest with the unnamed nodes of the same stage in order."""
    by_name = {(node.is_field, name): node for node, name in names.items()}
    found = {step.place: node for step in steps if (node := by_name.get((step.stage.role is Role.FIELD, step.name or ""))) is not None}
    free = [node for node in names if node not in found.values()]
    yield from found.items()
    for step in steps:
        match next((node for node in free if step.place not in found and node.stage == step.stage.name), None):
            case None:
                pass
            case node:
                free.remove(node)
                yield step.place, node


def _key(text: str, /) -> Identifier:
    stem = "_".join(words(text)).lower()
    return stem if stem[:1].isalpha() else f"stage_{stem}".rstrip("_")


def _keys(steps: Iterable[Step], held: Mapping[str, Identifier | None], /) -> Mapping[str, Identifier]:
    """Gives each step the key its node has, or a new one read from its name."""
    taken = {key for key in held.values() if key is not None} | {"output"}

    def keyed(step: Step, /) -> Identifier:
        present = held.get(step.place)
        if present is not None:
            return present
        stem = _key(step.name or step.stage.name)
        key = next(key for index in count(1) if (key := stem if index == 1 else f"{stem}_{index}") not in taken)
        taken.add(key)
        return key

    return {step.place: keyed(step) for step in steps}


def _registered(name: str, /) -> type[bpy.types.Node]:
    match bpy_type(bpy.types.Node, name):
        case Ok(kind):
            return kind
        case Error(faults):
            raise LookupError("\n".join(fault.message for fault in faults))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["DesignTree", "design_classes", "new_design_tree"]
