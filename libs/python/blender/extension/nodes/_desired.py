"""Desired node tree state: node content, menu items, link ends, links, nodes, frames, and graphs."""

from abc import abstractmethod
from collections import defaultdict
from collections.abc import Iterable, Iterator, Mapping
from enum import Enum
from functools import partial
import inspect
from itertools import chain, islice
from types import MappingProxyType, MemberDescriptorType
from typing import ClassVar, Final, get_args, override, Self, TypeAliasType

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import msgspec.structs

from rasm.records import accumulated, Fault, Outcome, Reason, words

from ..data._lifecycle.identity import Identity, Key
from ..data._lifecycle.reports import Refusal
from ..data._rna.descriptors import differing, Value, written
from ..data._rna.paths import RnaPath
from ..data._rna.properties import titled
from ._trees import GraphTree, matched_items, ordered_items

# --- [TYPES] ----------------------------------------------------------------------------

type Members = Mapping[str | RnaPath, Value]
type Choice = Enum | type[msgspec.Struct]

# --- [CONSTANTS] ------------------------------------------------------------------------

INPUTS: Final[Key] = "inputs"
OUTPUTS: Final[Key] = "outputs"
RESULT: Final[Key] = "result"

# --- [MODELS] ---------------------------------------------------------------------------

# --- [CONTENT]


class Content(msgspec.Struct, frozen=True, kw_only=True):
    """Node content a node's own members cannot state (ramp stops, curve points, images, groups, menu items, File Output items), each case writing and reading itself."""

    @property
    def digest_form(self) -> object:
        """Builtin form the lowering digest reads."""
        return msgspec.to_builtins(self, enc_hook=str)

    @abstractmethod
    def holds(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[bool]:
        """Whether the live node holds this content."""

    @abstractmethod
    def write(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[None]:
        """Writes this content onto the live node."""


class ItemContent(Content, frozen=True, kw_only=True):
    """Node content whose items add sockets that links and values address by item key or item name."""

    @abstractmethod
    def sockets(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[str, str]:
        """Socket identifiers by the item key or item name the content addresses them through."""

    def positions(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[bool, Mapping[int, str]]:
        """Native item identifiers the write retains, by enabled position per output side.

        Raises:
            NotImplementedError: For a case whose sockets follow a group interface in place of native items.
        """
        raise NotImplementedError(type(self).__name__)


class MenuItem(msgspec.Struct, frozen=True, kw_only=True):
    """Menu Switch item."""

    name: str
    description: str = ""

    @classmethod
    def of(cls, choice: Choice, /) -> Self:
        """Builds the item an enum member or union case class selects, a member named by its name in words, a case by its class name in `titled` words and described by its own docstring."""
        match choice:
            case Enum(name=name):
                return cls(name=bpy.path.display_name(name.lower()))
            case _:
                return cls(name=titled(choice), description=option.of_optional(choice.__doc__).map(inspect.cleandoc).default_value(""))

    @staticmethod
    def member[C: Choice](choices: Iterable[C], name: str, /) -> Option[C]:
        """Returns the enum member or case class whose item `of` names `name`, the inverse of `of` over an enum class or a union alias's `get_args(alias.__value__)`."""
        return option.of_optional(next((choice for choice in choices if MenuItem.of(choice).name == name), None))


class MenuItems(ItemContent, frozen=True, kw_only=True):
    """Ordered Menu Switch items, the content a Menu Switch node holds, an absent selection keeping a native one that names an item and taking the first item otherwise."""

    items: tuple[MenuItem, ...]
    selected: MenuItem | None = None
    _key: ClassVar[Key] = "menu_items"

    @staticmethod
    def _bound(live: bpy.types.GeometryNodeMenuSwitch, identity: Identity) -> tuple[Mapping[str, Mapping[str, str]], dict[str, bpy.types.NodeEnumItem], bpy.types.NodeInputs, bpy.types.NodeOutputs]:
        bindings = msgspec.convert(live.get(identity.identifier(MenuItems._key), {}), dict[str, dict[str, str]])
        match live:
            case bpy.types.GeometryNodeMenuSwitch(inputs=bpy.types.bpy_prop_collection() as inputs, outputs=bpy.types.bpy_prop_collection() as outputs):
                return bindings, {socket.identifier: item for item, socket in zip(live.enum_items, islice(outputs, 1, None))}, inputs, outputs
            case _:
                raise TypeError(live)

    @classmethod
    def of(cls, source: bpy.types.EnumProperty | Iterable[Choice] | TypeAliasType, /) -> Self:
        """Builds items from the RNA enum the menu matches, from enum members or case classes, or from a union alias's cases, each item named and described as `MenuItem.of` states it."""
        match source:
            case bpy.types.EnumProperty(enum_items=items):
                return cls(items=tuple(MenuItem(name=item.name, description=item.description) for item in items))
            case TypeAliasType():
                return cls.of(get_args(source.__value__))
            case _:
                return cls(items=tuple(map(MenuItem.of, source)))

    @override
    def holds(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[bool]:
        def matched(switch: bpy.types.GeometryNodeMenuSwitch) -> bool:
            bindings, inventory, inputs, _ = self._bound(switch, identity)
            selection = None if self.selected is None else next((native.name for native, wanted in zip(inventory.values(), self.items) if wanted == self.selected), self.selected.name)
            return (
                len(inventory) == len(self.items)
                and tuple(bindings[identifier]["request"] for identifier in inventory if identifier in bindings) == tuple(item.name for item in self.items)
                and all(native.name == bindings[identifier]["name"] and native.description == wanted.description for (identifier, native), wanted in zip(inventory.items(), self.items))
                and (selection is None or not differing(inputs["Menu"], {("default_value",): selection}))
            )

        return _switch(live).map(matched)

    @override
    def write(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[None]:
        match _switch(live):
            case Ok(switch):
                pass
            case Error(errors):
                return Error(errors)
        bindings, inventory, inputs, outputs = self._bound(switch, identity)
        matched = matched_items(((bindings[identifier]["request"], identifier) for identifier in inventory if identifier in bindings), (item.name for item in self.items))
        retained_ids = frozenset(matched)
        names = {identifier: item.name for identifier, item in inventory.items()}
        selected = next((index for index, item in enumerate(self.items) if item == self.selected), None)
        answers: list[Outcome[object]] = []
        refused = partial(Fault.of, Refusal.REFUSED, switch)

        def retain(wanted: MenuItem, retained: str | None, /) -> tuple[str, dict[str, str]]:
            item = switch.enum_items[names[retained]] if retained is not None else switch.enum_items.new(wanted.name)
            match retained:
                case str(held) if item.name != bindings[held]["name"]:
                    item.name = wanted.name
                case _:
                    pass
            identifier = retained if retained is not None else outputs[len(switch.enum_items)].identifier
            row = {"request": wanted.name, "name": item.name}
            answers.append(written(item, ("description",), wanted.description))
            return identifier, row

        @catch(exception=Exception)
        def reordered() -> dict[str, dict[str, str]]:
            removed = (switch.enum_items[index] for index in reversed(tuple(index for index, identifier in enumerate(inventory) if identifier not in retained_ids)))
            seq.iter(switch.enum_items.remove)(removed)
            rows = tuple(map(retain, self.items, matched))
            kept = dict(rows)
            current = (*(identifier for identifier in inventory if identifier in kept), *(identifier for (identifier, _), retained in zip(rows, matched) if retained is None))
            ordered_items(current, kept, switch.enum_items.move)
            selection = rows[selected][1]["name"] if selected is not None else self.selected.name if self.selected is not None else None
            selection = (
                next((item.name for item in switch.enum_items), None)
                if selection is None and all(differing(inputs["Menu"], {("default_value",): item.name}) for item in switch.enum_items)
                else selection
            )
            answers.extend(written(inputs["Menu"], ("default_value",), name) for name in option.of_optional(selection).to_list())
            return kept

        @catch(exception=Exception)
        def stored(kept: dict[str, dict[str, str]], /) -> None:
            switch[identity.identifier(self._key)] = kept

        def rejected(failure: tuple[Exception, tuple[type[Exception], ...]], /) -> None:
            error, expected = failure
            match isinstance(error, expected):
                case True:
                    answers.append(Error(refused(error)))
                case False:
                    raise error

        seq.iter(rejected)(
            reordered()
            .map_error(lambda error: (error, (RuntimeError, TypeError, ValueError)))
            .bind(lambda kept: stored(kept).map_error(lambda error: (error, (KeyError, TypeError, ValueError))))
            .swap()
            .to_option()
            .to_list()
        )
        return accumulated(answers).map(lambda _: None)

    @override
    def sockets(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[str, str]:
        match live:
            case bpy.types.GeometryNodeMenuSwitch() as switch:
                bindings, inventory, inputs, outputs = self._bound(switch, identity)
            case _:
                return dict[str, str]()
        fixed = {socket.identifier for socket in chain(inputs, outputs)}
        rows = tuple(
            (name, identifier)
            for name, identifier in chain(
                ((bindings[identifier]["request"], identifier) for identifier in inventory if identifier in bindings), ((item.name, identifier) for identifier, item in inventory.items())
            )
            if name not in fixed
        )
        first = dict(reversed(rows))
        return {name: first[name] for name, _ in rows}

    @override
    def positions(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[bool, Mapping[int, str]]:
        match live:
            case bpy.types.GeometryNodeMenuSwitch() as switch:
                bindings, inventory, inputs, outputs = self._bound(switch, identity)
            case _:
                return {False: dict[int, str](), True: dict[int, str]()}
        matched = matched_items(((bindings[identifier]["request"], identifier) for identifier in inventory if identifier in bindings), (item.name for item in self.items))
        return {
            output: {
                index: identifier
                for index, identifier in enumerate((
                    sockets[0].identifier,
                    *matched,
                    *(socket.identifier for socket in islice(sockets, 1, None) if socket.identifier not in inventory and socket.enabled),
                ))
                if identifier is not None
            }
            for output, sockets in ((False, inputs), (True, outputs))
        }


# --- [GRAPHS]


class End(msgspec.Struct, frozen=True, kw_only=True):
    """Link end at node key and socket address: identifier, item key, item name, or position among the enabled sockets once node members are written."""

    node: Key
    socket: str | int = "Value"


class Link(msgspec.Struct, frozen=True, kw_only=True):
    """Declared link between two ends, equal links one link."""

    source: End
    target: End


class Membered(msgspec.Struct, frozen=True, kw_only=True):
    """Record holding RNA members under their paths, an identifier given as its one-step path."""

    members: Members = MappingProxyType({})

    def __post_init__(self) -> None:
        """Holds members under their paths."""
        msgspec.structs.force_setattr(self, "members", member_paths(self.members))

    @property
    def paths(self) -> Mapping[RnaPath, Value]:
        """Members by RNA path."""
        return member_paths(self.members)


class Node(Membered, frozen=True, kw_only=True):
    """Desired node with members by path and socket values by address."""

    kind: type[bpy.types.Node]
    inputs: Mapping[str | int, Value] = MappingProxyType({})
    outputs: Mapping[str | int, Value] = MappingProxyType({})
    content: Option[Content] = NOTHING


class FrameNode(Membered, frozen=True, kw_only=True):
    """Frame node members and framed nodes."""

    nodes: Mapping[Key, "Node | FrameNode"] = MappingProxyType({})


class Graph(Membered, frozen=True, kw_only=True):
    """Desired contents of one node tree, or of a part of one that joins others."""

    kind: type[GraphTree]
    nodes: Mapping[Key, Node | FrameNode] = MappingProxyType({})
    links: tuple[Link, ...] = ()

    @property
    def placed(self) -> dict[Key, tuple[Node, Option[Key]]]:
        """Node and parent frame key per key in preorder, frames as `NodeFrame` nodes."""

        def rows(key: Key, node: Node | FrameNode, parent: Option[Key], /) -> Iterator[tuple[Key, tuple[Node, Option[Key]]]]:
            match node:
                case FrameNode(members=members, nodes=inner):
                    yield key, (Node(kind=bpy.types.NodeFrame, members=members), parent)
                    yield from (row for name, child in inner.items() for row in rows(name, child, Some(key)))
                case Node():
                    yield key, (node, parent)

        return dict(row for key, node in self.nodes.items() for row in rows(key, node, NOTHING))

    @property
    def contents(self) -> dict[Key, Content]:
        """Content each placed node holds, by key."""
        return {key: content for key, (node, _) in self.placed.items() for content in node.content.to_list()}

    @classmethod
    def merged(cls, kind: type[GraphTree], parts: Iterable["Graph"]) -> Outcome["Graph"]:
        """Joins graph parts of one tree class, keeping one node per key and each link once.

        Args:
            kind: Tree class of the joined graph.
            parts: Parts to join, earlier keys first.

        Returns:
            `Ok` of joined graph. `Error` of `refused` per key holding different nodes.
        """
        held = tuple(parts)
        claims: defaultdict[Key, list[Node | FrameNode]] = defaultdict(list)
        seq.iter(lambda row: row[0].append(row[1]))((distinct, item) for part in held for key, item in part.nodes.items() for distinct in (claims[key],) if item not in distinct)
        return accumulated(
            Ok((key, first)) if not rest else Error(Fault.of(Refusal.REFUSED, f"Graph.nodes[{key!r}]", ValueError(f"{len(rest) + 1} different nodes share key {key!r}")))
            for key, (first, *rest) in claims.items()
        ).map(
            lambda nodes: cls(
                kind=kind, members={path: value for part in held for path, value in part.members.items()}, nodes=dict(nodes), links=tuple(dict.fromkeys(link for part in held for link in part.links))
            )
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def member_paths(members: Members) -> Mapping[RnaPath, Value]:
    """Returns members by RNA path, an identifier as its one-step path."""
    return MappingProxyType({(key,) if isinstance(key, str) else key: value for key, value in members.items()})


def item_key(*parts: object) -> Key:
    """Joins key path into item key: field descriptors by name, case classes in snake case, other parts as text."""

    def part(value: object) -> str:
        match value:
            case MemberDescriptorType():
                return value.__name__
            case type():
                return "_".join(word.lower() for word in words(value.__name__))
            case _:
                return str(value)

    return "_".join(map(part, parts))


def _switch(live: bpy.types.Node) -> Outcome[bpy.types.GeometryNodeMenuSwitch]:
    """Node as Menu Switch, else `absent` fault naming its items."""
    return option.of_optional(try_downcast(bpy.types.GeometryNodeMenuSwitch, live)).to_result_with(lambda: Fault.of(Reason.ABSENT, live, member="enum_items"))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["INPUTS", "OUTPUTS", "RESULT", "Choice", "Content", "End", "FrameNode", "Graph", "ItemContent", "Link", "Membered", "Members", "MenuItem", "MenuItems", "Node", "item_key", "member_paths"]
