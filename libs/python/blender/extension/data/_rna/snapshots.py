"""RNA value snapshots: capture walks into value trees, values by owner path, host-ordered writes, projection, and clipboard transfer."""

from collections import defaultdict, deque
from collections.abc import Callable, Collection, Generator, Iterable, Iterator, Mapping
import copy
from functools import partial
from itertools import groupby, starmap
from types import MappingProxyType
from typing import Final, Protocol, Self, TypeIs

import bpy
from expression import Error, identity, NOTHING, Ok, Option, option, Some, try_downcast
from expression.extra.result import catch
import msgspec
import numpy

from rasm.records import accumulated, Fault, Faults, merge, Outcome, Owner, Reason, transfer, Tree

from .._lifecycle.reports import Refusal
from .descriptors import Descriptor, effective, LEADING, sequenced, Value
from .paths import defined, id_path, is_collection, Native, NativeOwner, rna, rna_definition, RnaPath, Struct, struct_at

# --- [TYPES] ----------------------------------------------------------------------------

type _Walk = Generator[_Walk]


class _Elements(Protocol):
    """Struct collection the host grows and shrinks through its own calls."""

    def __len__(self) -> int: ...

    def __getitem__(self, index: int, /) -> object: ...

    def __iter__(self) -> Iterator[object]: ...

    def add(self, *values: object) -> object: ...

    def new(self, *values: object) -> object: ...

    def remove(self, item: object, /) -> object: ...


# --- [CONSTANTS] ------------------------------------------------------------------------

_ADDED: Final[Mapping[type[Struct], Callable[[_Elements, Mapping[str, object]], object]]] = MappingProxyType({
    bpy.types.CurveMapPoint: lambda items, values: items.new(*numpy.asarray(values["location"], dtype=numpy.float64)),
    bpy.types.CurveProfilePoint: lambda items, values: items.add(*numpy.asarray(values["location"], dtype=numpy.float64)),
    bpy.types.ColorRampElement: lambda items, values: items.new(values["position"]),
    bpy.types.FreestyleLineSet: lambda items, values: items.new(str(values.get("name", "LineSet"))),
})

# --- [MODELS] ---------------------------------------------------------------------------


class Applied(msgspec.Struct, frozen=True, kw_only=True):
    """Snapshot write outcome per path."""

    written: tuple[RnaPath, ...] = ()
    unchanged: tuple[RnaPath, ...] = ()
    skipped: tuple[RnaPath, ...] = ()
    outcome: Outcome[None] = Ok(None)

    @classmethod
    def join(cls, outcomes: Iterable[Self]) -> Self:
        """Concatenates each path category in operation order."""
        held = tuple(outcomes)
        return cls(
            written=tuple(path for outcome in held for path in outcome.written),
            unchanged=tuple(path for outcome in held for path in outcome.unchanged),
            skipped=tuple(path for outcome in held for path in outcome.skipped),
            outcome=accumulated(outcome.outcome for outcome in held).map(lambda _: None),
        )

    @classmethod
    def refused(cls, faults: Faults) -> Self:
        """Returns outcome failing with faults."""
        return cls(outcome=Error(faults))

    @classmethod
    def reported(cls, path: RnaPath, answer: Outcome[Option[Value | Struct]]) -> Self:
        """Classifies one member write as written, unchanged, or refused, each fault naming the member by its full path."""

        def renamed(fault: Fault) -> Fault:
            return copy.replace(fault, subject=rna(path))

        return answer.map(lambda prior: cls(written=(path,)) if prior.is_some() else cls(unchanged=(path,))).default_with(lambda faults: cls.refused((renamed(faults[0]), *map(renamed, faults[1:]))))

    def then(self, step: Callable[[], Self]) -> Self:
        """Joins the outcome of a step that runs once this one holds."""
        return type(self).join((self, step())) if self.outcome.is_ok() else self


class Snapshot(msgspec.Struct, frozen=True, kw_only=True):
    """Assignable values keyed by owner path under struct type, each value named by its member path under that owner."""

    # --- [STATE]

    struct: str
    tree: Tree[Value, RnaPath, RnaPath]

    # --- [CAPTURE]

    @classmethod
    def of(cls, struct: type[Struct], values: Mapping[RnaPath, Value]) -> Self:
        """Returns snapshot of member values, each path placed under the owner its last identifier names.

        Args:
            struct: Struct type the paths start from.
            values: Value per member path.

        Returns:
            Snapshot holding one owner row per owner path, an owner written before the owners beneath it.
        """
        rows: defaultdict[RnaPath, list[tuple[RnaPath, Value]]] = defaultdict(list)

        def held(path: RnaPath, value: Value, /) -> None:
            last = max((index for index, step in enumerate(path) if isinstance(step, str)), default=0)
            rows[path[:last]].append((path[last:], value))

        deque(starmap(held, values.items()), maxlen=0)
        owners = tuple(sorted(rows, key=len))
        return cls(struct=rna_definition(struct).identifier, tree=Tree(roots=owners, rows=tuple((owner, Owner[Value, RnaPath, RnaPath](rows=tuple(rows[owner]))) for owner in owners)))

    @classmethod
    def capture(cls, owner: Native, selection: Option[tuple[Descriptor, ...]] = NOTHING, *, owned: Callable[[str], bool] = lambda _: False, inactive: bool = False) -> Outcome[Self]:
        """Captures assignable values keyed by owner path, the selected members alone when given.

        Args:
            owner: Struct whose members the snapshot holds.
            selection: Members to capture, every host-declared saved member when Nothing.
            owned: Whether the capturing extension declares a script property by its identifier, captured beside the host's own.
            inactive: Whether latent saved values disabled by their current governors join the snapshot.

        Returns:
            Snapshot, refused fault for a removed struct.
        """

        def stored(descriptor: Descriptor, struct: Native, _compound: Option[Tree[Value, RnaPath, RnaPath]]) -> Option[Value]:
            match descriptor.prop, descriptor.read(struct):
                case bpy.types.EnumProperty(is_enum_flag=False), "":
                    return NOTHING
                case bpy.types.PointerProperty(is_never_none=True), None:
                    return NOTHING
                case _, value:
                    return Some(value)

        return (
            catch(Capture[Value](owner, stored, selection, owned=owned, inactive=inactive).tree, exception=ReferenceError)()
            .map_error(partial(Fault.of, Refusal.REFUSED, owner))
            .map(lambda tree: cls(struct=rna_definition(owner).identifier, tree=tree))
        )

    # --- [APPLICATION]

    def apply(self, owner: Native) -> Applied:
        """Writes snapshot to owner in host order."""
        match rna_definition(owner).identifier:
            case self.struct:
                return applied_tree(owner, self.tree, identity)
            case identifier:
                return Applied.refused(Fault.of(Reason.OUTSIDE, owner, self.struct, member=identifier))

    def selection(self, owner: Native) -> tuple[Descriptor, ...]:
        """Resolves members and compound roots assigned on owner."""
        owners = self.tree.owners
        return (
            *(descriptor for key in owners if key for descriptor in Descriptor.resolve(owner, key, bpy.types.Property).to_option().to_list() if descriptor.compound),
            *(descriptor for key, held in owners.items() for name in held.values for descriptor in Descriptor.resolve(owner, (*key, *name), bpy.types.Property).to_option().to_list()),
        )

    def projected(self, owner: Native, current: "Snapshot", locked: frozenset[RnaPath] = frozenset()) -> Outcome[tuple["Snapshot", "Snapshot"]]:
        """Returns unlocked assignments with resulting current state.

        Args:
            owner: Struct both snapshots describe.
            current: Snapshot of owner's present values.
            locked: Paths whose members and owners stay as current holds them.

        Returns:
            Sparse assignments and the state they leave, outside fault for a snapshot of another struct.
        """
        identifier = rna_definition(owner).identifier
        owners, present = self.tree.owners, current.tree.owners

        def within(path: RnaPath, roots: Collection[RnaPath]) -> bool:
            return any(path[: len(root)] == root for root in roots)

        def split() -> tuple[Snapshot, Snapshot]:
            free = {
                key: Owner[Value, RnaPath, RnaPath](
                    rows=tuple((name, value) for name, value in held.rows if not locked or not within((*key, *name), locked)),
                    children=tuple(child for child in held.children if not within(child, locked)),
                )
                for key, held in owners.items()
                if not within(key, locked)
            }
            compounds = frozenset(key for key in free if key for descriptor in Descriptor.resolve(owner, key, bpy.types.Property).to_option().to_list() if descriptor.compound)
            base = {key: held for key, held in present.items() if not within(key, compounds)}
            values = base | {
                key: held
                if within(key, compounds)
                else Owner[Value, RnaPath, RnaPath](rows=tuple({**previous.values, **held.values}.items()), children=tuple(dict.fromkeys((*previous.children, *held.children))))
                for key, held in free.items()
                for previous in (base.get(key, Owner[Value, RnaPath, RnaPath]()),)
            }
            nested = frozenset(child for held in values.values() for child in held.children)
            sparse = copy.replace(self, tree=Tree(roots=tuple(key for key in self.tree.roots if key in free), rows=tuple(free.items())))
            matching = copy.replace(self, tree=Tree(roots=tuple(dict.fromkeys(key for key in (*current.tree.roots, *sparse.tree.roots) if key not in nested)), rows=tuple(values.items())))
            return sparse, matching

        return accumulated(
            Ok(snapshot).filter_with(lambda held: held.struct == identifier, lambda held: Fault.of(Reason.OUTSIDE, owner, held.struct, member=identifier)) for snapshot in (self, current)
        ).map(lambda _: split())

    # --- [TEXT]

    @property
    def text(self) -> str:
        """JSON text of the snapshot in deterministic key order, the form a clipboard or text block holds."""
        return msgspec.json.encode(self, order="deterministic").decode()

    @staticmethod
    def parsed(subject: object, text: str) -> Outcome["Snapshot"]:
        """Returns the snapshot JSON text holds, unreadable fault over subject for text no snapshot wrote."""
        return catch(SNAPSHOT_DECODER.decode, exception=msgspec.DecodeError)(text).map_error(partial(Fault.of, Reason.UNREADABLE, subject))

    def copied(self, manager: bpy.types.WindowManager) -> None:
        """Copies snapshot to the system clipboard as JSON."""
        manager.clipboard = self.text

    @staticmethod
    def pasted(manager: bpy.types.WindowManager, owners: tuple[Struct, ...]) -> Outcome[tuple[Applied, ...]]:
        """Applies the clipboard snapshot to each owner of its struct over the values it holds now, outside fault when no owner is of its struct."""
        subject = f"{manager!r}.clipboard"
        return (
            Snapshot
            .parsed(subject, manager.clipboard)
            .map(lambda clip: (clip, tuple(owner for owner in owners if rna_definition(owner).identifier == clip.struct)))
            .filter_with(
                lambda found: bool(found[1]), lambda found: Fault.of(Reason.OUTSIDE, subject, found[0].struct, member=", ".join(dict.fromkeys(rna_definition(owner).identifier for owner in owners)))
            )
            .bind(
                lambda found: accumulated(
                    Snapshot
                    .capture(owner)
                    .map(lambda target: copy.replace(found[0], tree=merge(target.tree, transfer(target.tree, found[0].tree))).apply(owner))
                    .bind(lambda applied: applied.outcome.map(lambda _: applied))
                    for owner in found[1]
                )
            )
        )


# --- [CODECS] ---------------------------------------------------------------------------

SNAPSHOT_DECODER: Final = msgspec.json.Decoder(Snapshot)

# --- [SERVICES] -------------------------------------------------------------------------


class Capture[W]:
    """One walk of a source into value tree rows under a value reader, a native walk holding compounds whole and keying top-level rows by ID session."""

    # --- [STATE]

    __slots__ = ("enclosing", "expanded", "inactive", "native", "owned", "owner", "owners", "read", "roots", "seen", "selection", "source", "valued")

    def __init__(
        self,
        owner: Native,
        read: Callable[[Descriptor, Native, Option[Tree[W, RnaPath, RnaPath]]], Option[W]],
        selection: Option[tuple[Descriptor, ...]] = NOTHING,
        *,
        prior: Option[Tree[W, RnaPath, RnaPath]] = NOTHING,
        native: bool = False,
        nested: Option[tuple[Native, Descriptor, frozenset[tuple[int, str]]]] = NOTHING,
        owned: Callable[[str], bool] = lambda _: False,
        valued: Option[Callable[[Descriptor], bool]] = NOTHING,
        inactive: bool = False,
    ) -> None:
        """Holds the walk's reader, the prior tree it extends, and the members it selects.

        Args:
            owner: Struct the capture started from, root of native references.
            read: Value of one member from its descriptor, holder, and expanded compound tree, Nothing to leave it out.
            selection: Members to capture, every saved member when Nothing.
            prior: Tree whose values the walk keeps.
            native: Whether the walk holds compounds whole and keys top-level rows by ID session.
            nested: Struct, compound member, and enclosing structs of a native walk expanding that member alone.
            owned: Whether the walking extension declares a script property by its identifier, walked beside the host's own.
            valued: Which members the reader captures as values, the walk's assignment policy when absent.
            inactive: Whether the walk includes saved members and owners disabled by their current governors.
        """
        self.owner, self.read, self.native, self.owned = owner, read, native or nested.is_some(), owned
        self.inactive = inactive
        self.valued = valued.default_with(lambda: partial(Descriptor.valued, native=self.native))
        walk: tuple[Native, Option[Descriptor], frozenset[tuple[int, str]]] = nested.map(lambda held: (held[0], Some(held[1]), held[2])).default_value((owner, NOTHING, frozenset[tuple[int, str]]()))
        self.source, self.expanded, self.enclosing = walk
        self.selection = nested.map(lambda held: Some((held[1],))).default_value(selection)
        self.roots: tuple[RnaPath, ...] = prior.map(lambda tree: tree.roots).default_value(())
        self.owners: dict[RnaPath, Owner[W, RnaPath, RnaPath]] = prior.map(lambda tree: dict(tree.rows)).default_with(dict)
        self.seen: set[tuple[int, str]] = set(self.enclosing)

    # --- [KEYS]

    @staticmethod
    def beneath(path: RnaPath, root: RnaPath) -> bool:
        """Whether path sits strictly under root."""
        return len(path) > len(root) and path[: len(root)] == root

    @staticmethod
    def address(struct: Native) -> tuple[int, str]:
        """Returns the walk identity of a struct or collection."""
        return (struct.as_pointer() if isinstance(struct, bpy.types.bpy_struct) else id(struct), rna_definition(struct).identifier)

    @staticmethod
    def arrayed(prop: bpy.types.Property, names: Collection[RnaPath]) -> TypeIs[bpy.types.BoolProperty | bpy.types.IntProperty | bpy.types.FloatProperty]:
        """Whether names hold an element of the numeric array member."""
        return isinstance(prop, bpy.types.BoolProperty | bpy.types.IntProperty | bpy.types.FloatProperty) and prop.is_array and any(len(name) > 1 and name[0] == prop.identifier for name in names)

    def keyed(self, struct: Native, path: RnaPath) -> RnaPath:
        """Returns the row key of a struct, a native top-level walk keying by session and path or by pointer."""
        match self.native, self.expanded.is_none():
            case True, True:
                block, at = referenced(self.owner, struct, path)
                return (block.session_uid, *at) if isinstance(block, bpy.types.ID) else (self.address(struct)[0],)
            case _:
                return path

    # --- [WALKS]

    def _read(self, descriptor: Descriptor, struct: Native, inside: frozenset[tuple[int, str]], values: list[W]) -> _Walk:
        """Expands native compounds before reading one member into values."""
        compound: Option[Tree[W, RnaPath, RnaPath]] = NOTHING
        match self.native, descriptor.compound:
            case True, True:
                trees: list[Tree[W, RnaPath, RnaPath]] = []
                yield Capture(
                    self.owner,
                    self.read,
                    nested=Some((struct, Descriptor(root=type(struct), prop=descriptor.prop), self.enclosing | inside)),
                    owned=self.owned,
                    valued=Some(self.valued),
                    inactive=self.inactive,
                ).captured(trees)
                compound = Some(trees[0])
            case _:
                pass
        values.extend(self.read(descriptor, struct, compound).to_list())

    def _branched(self, struct: Native, key: RnaPath, prop: bpy.types.Property, inside: frozenset[tuple[int, str]], keys: list[RnaPath]) -> _Walk:
        """Appends pointer or collection child keys in native order."""
        path = (*key, prop.identifier)
        match prop:
            case bpy.types.PointerProperty(fixed_type=fixed) | bpy.types.CollectionProperty(fixed_type=fixed) if issubclass(type(fixed), bpy.types.ID):
                return
            case bpy.types.CollectionProperty() if path in self.owners:
                keys.extend(self.owners[path].children)
            case bpy.types.PointerProperty(is_readonly=True) if (child := getattr(struct, prop.identifier)) is not None and (self.inactive or effective(child)):
                yield self._walked(child, path, inside, keys)
            case bpy.types.CollectionProperty():
                items = tuple((index, item) for index, item in enumerate(getattr(struct, prop.identifier)) if item is not None)
                named = (
                    option
                    .of_optional(prop.fixed_type)
                    .bind(lambda fixed: option.of_optional(fixed.name_property))
                    .map(lambda held: tuple[RnaPath, ...](((getattr(item, held.identifier),),) for _, item in items))
                    .filter(lambda found: self.expanded.is_none() and len(set(found)) == len(found))
                )
                steps = named.default_with(lambda: tuple((index,) for index, _ in items))
                yield from (self._walked(item, (*path, *step), inside, keys) for step, (_, item) in zip(steps, items))
            case _:
                pass

    def _walked(self, struct: Native, path: RnaPath, above: frozenset[tuple[int, str]], keys: list[RnaPath]) -> _Walk:
        """Reserves one unseen owner, reads values and descendants, then appends its key."""
        identity = self.address(struct)
        match identity in self.seen:
            case True:
                return
            case False:
                pass
        self.seen.add(identity)
        inside, key = above | {identity}, self.keyed(struct, path)
        members = (
            *Descriptor.saved(struct, owned=self.owned, inactive=self.inactive),
            *(
                Descriptor(root=type(struct), prop=prop)
                for prop in option.of_optional(rna_definition(struct).name_property).filter(lambda prop: self.expanded.is_some() and not prop.is_readonly).to_list()
            ),
        )
        held = self.owners.setdefault(key, Owner())
        previous = held.values
        reads: tuple[tuple[Descriptor, list[W]], ...] = tuple(
            (descriptor, []) for descriptor in members if self.valued(descriptor) and (descriptor.prop.identifier,) not in previous and not self.arrayed(descriptor.prop, previous)
        )
        yield from (self._read(descriptor, struct, inside, read) for descriptor, read in reads)
        branches: tuple[tuple[bpy.types.Property, list[RnaPath]], ...] = tuple((descriptor.prop, []) for descriptor in members if not (self.native and descriptor.compound))
        yield from (self._branched(struct, path, prop, inside, children) for prop, children in branches)

        def grouped(prop: bpy.types.Property, children: list[RnaPath], /) -> Iterable[RnaPath]:
            match prop:
                case bpy.types.CollectionProperty() if not issubclass(type(prop.fixed_type), bpy.types.ID) and (children or not getattr(struct, prop.identifier)):
                    row = (*path, prop.identifier)
                    self.owners.setdefault(row, Owner(children=tuple(children)))
                    return (row,)
                case _:
                    return children

        nested = tuple(child for prop, children in branches for child in grouped(prop, children))
        values: dict[RnaPath, W] = {**previous, **{(descriptor.prop.identifier,): value for descriptor, read in reads for value in read}}
        self.owners[key] = Owner(rows=tuple(values.items()), children=tuple(dict.fromkeys((*held.children, *nested))))
        yield from (
            self._picked(Descriptor(root=type(self.source), owner=path, prop=descriptor.prop, coordinates=at), inside, [])
            for descriptor in members
            if self.arrayed(descriptor.prop, previous)
            for at in numpy.ndindex(*Descriptor.dimensions(descriptor.prop))
        )
        keys.append(key)

    def _picked(self, descriptor: Descriptor, above: frozenset[tuple[int, str]], keys: list[RnaPath]) -> _Walk:
        """Reads selected members, expanding array elements and enclosing native compounds through child walks."""
        match descriptor.owner_of(self.source, inactive=self.inactive):
            case Some(struct):
                pass
            case _:
                return
        inside = above | {self.address(struct)}

        def enclosure() -> Descriptor | None:
            source = self.source
            match self.native and self.expanded.is_none():
                case True if not is_collection(source) and not is_collection(struct):
                    pass
                case _:
                    return None
            enclosing = (
                Descriptor(root=type(self.source), owner=at[len(base) :], prop=found.prop)
                for base, path in id_path(source).map2(lambda base, own: (base, (*own, descriptor.prop.identifier)), id_path(struct)).to_list()
                for ancestor in struct.rna_ancestors()
                for at in id_path(ancestor).to_list()
                for found in Descriptor.saved(ancestor, owned=self.owned, inactive=self.inactive)
                if found.compound
                for prefix in ((*at, found.prop.identifier),)
                if self.beneath(prefix, base) and self.beneath(path, prefix)
            )
            return next(enclosing, None)

        match enclosure():
            case Descriptor() as found:
                yield self._picked(found, above, keys)
                return
            case None:
                pass
        match self.expanded != Some(descriptor) and self.valued(descriptor):
            case True:
                yield self._selected(descriptor, struct, inside, above, keys)
                return
            case False:
                pass

        children: list[RnaPath] = []
        yield self._branched(struct, descriptor.owner, descriptor.prop, inside, children)
        match descriptor.prop, self.expanded == Some(descriptor):
            case bpy.types.CollectionProperty(), _:
                self.owners.setdefault(descriptor.path, Owner(children=tuple(children)))
                nested = (descriptor.path,)
            case _, True:
                nested = tuple(children)
            case _:
                keys.extend(children)
                return
        parent = self.owners.setdefault(descriptor.owner, Owner())
        self.owners[descriptor.owner] = copy.replace(parent, children=tuple(dict.fromkeys((*parent.children, *nested))))
        keys.append(descriptor.owner)

    def _selected(self, descriptor: Descriptor, struct: Native, inside: frozenset[tuple[int, str]], above: frozenset[tuple[int, str]], keys: list[RnaPath]) -> _Walk:
        """Reads the selected value unless an ancestor or the same value already holds it."""
        key = self.keyed(struct, descriptor.owner)
        name: RnaPath = (descriptor.prop.identifier, *descriptor.coordinates)
        held = self.owners.get(key, Owner[W, RnaPath, RnaPath]())
        values = held.values
        match name:
            case _ if self.native and any(self.beneath(key, (*at, *held_name)) for at, kept in self.owners.items() for held_name in kept.values):
                return
            case _ if name in values or (descriptor.prop.identifier,) in values:
                keys.append(key)
            case _ if not descriptor.coordinates and self.arrayed(descriptor.prop, values):
                yield from (self._picked(copy.replace(descriptor, coordinates=coordinates), above, keys) for coordinates in numpy.ndindex(*Descriptor.dimensions(descriptor.prop)))
            case _:
                read: list[W] = []
                yield self._read(descriptor, struct, inside, read)
                match read[-1:]:
                    case [value]:
                        self.owners[key] = Owner(rows=(*held.rows, (name, value)), children=held.children)
                        keys.extend((key,) * len(read))
                    case _:
                        pass

    def captured(self, trees: list[Tree[W, RnaPath, RnaPath]]) -> _Walk:
        """Appends a completed tree after selected or whole-source walks finish."""
        roots = list(self.roots)
        match self.selection:
            case Some(descriptors):
                yield from (self._picked(descriptor, frozenset(), roots) for descriptor in descriptors)
            case _:
                yield self._walked(self.source, (), frozenset(), roots)
        nested = frozenset(child for held in self.owners.values() for child in held.children)
        trees.append(Tree(roots=tuple(dict.fromkeys(key for key in roots if key not in nested)), rows=tuple(self.owners.items())))

    def tree(self) -> Tree[W, RnaPath, RnaPath]:
        """Returns selected or whole-source values under owner paths, preserving prior roots and rows."""
        trees: list[Tree[W, RnaPath, RnaPath]] = []
        _walk(self.captured(trees))
        return trees[0]


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [WALKS]


def _walk(steps: _Walk) -> None:
    """Runs child walks depth first."""
    pending = [steps]

    def advance() -> bool:
        match next(pending[-1], None):
            case None:
                pending.pop()
            case child:
                pending.append(child)
        return bool(pending)

    deque(iter(advance, False), maxlen=0)


# --- [CAPTURE]


def referenced(owner: Native, struct: Native, path: RnaPath) -> NativeOwner:
    """Returns struct as its ID and path, a collection through owner's ID path, else struct itself under an empty path."""
    source, suffix = (owner, path) if is_collection(struct) else (struct, ())
    match source:
        case bpy.types.bpy_struct(id_data=bpy.types.ID() as block):
            return id_path(source).map(lambda at: (block, (*at, *suffix))).default_value((struct, ()))
        case _:
            return struct, ()


# --- [WRITES]


def is_compound[W](value: Value | Struct | Tree[W, RnaPath, RnaPath], /) -> TypeIs[Tree[W, RnaPath, RnaPath]]:
    """Distinguishes a captured subtree from the scalar or struct held at a leaf."""
    return isinstance(value, Tree)


def applied_tree[W](owner: Native, tree: Tree[W, RnaPath, RnaPath], projected: Callable[[W], Value | Struct | Tree[W, RnaPath, RnaPath]]) -> Applied:
    """Writes stored or native values in host order, every write, resize, and skip reported once.

    `LEADING` members go first across every owner, then each root writes its members, resizes its collections, and descends.
    Each write re-reads its holder through its ID, an earlier write (`type`, `dimensions`) refining its class, and missing members resolve again.

    Args:
        owner: Struct or collection the tree's owner paths start from.
        tree: Values keyed by owner path and member path.
        projected: Host value of one held value, a tree for a compound written beneath it.

    Returns:
        Writes, unchanged and skipped paths, and accumulated faults.
    """

    def application(owner: Native, tree: Tree[W, RnaPath, RnaPath]) -> Applied:
        owners = tree.owners
        values = {key: held.values for key, held in owners.items()}
        leads = tuple(
            (struct, key, Descriptor(root=type(struct), prop=prop), held[prop.identifier,])
            for prop in LEADING
            for key, held in values.items()
            if (prop.identifier,) in held
            for struct in struct_at(owner, key, bpy.types.bpy_struct).to_list()
            if try_downcast(bpy.types.Property, rna_definition(struct).properties.get(prop.identifier)) == prop
        )
        completed = frozenset((key, (descriptor.prop.identifier,)) for _, key, descriptor, _ in leads)

        def current(struct: Native) -> Native:
            match struct:
                case bpy.types.bpy_struct(id_data=bpy.types.ID() as block):
                    return id_path(struct).bind(lambda path: struct_at(block, path)).default_value(struct)
                case _:
                    return struct

        def member(struct: Native, key: RnaPath, descriptor: Descriptor, value: W) -> Applied:
            desired = projected(value)
            holder = current(struct)
            return application(holder, desired) if is_compound(desired) else Applied.reported((*key, *descriptor.path), descriptor.write(holder, desired))

        @catch(exception=RuntimeError)
        def changed(
            items: _Elements, path: RnaPath, rows: tuple[Mapping[str, object], ...], adding: Callable[[_Elements, Mapping[str, object]], object], last: Callable[[_Elements], object]
        ) -> Applied:
            report = Applied(written=(path,) if len(items) != len(rows) else ())
            deque((adding(items, values) for values in rows[len(items) :]), maxlen=0)
            deque((items.remove(last(items)) for _ in range(len(items) - len(rows))), maxlen=0)
            return report

        def resized(struct: Native, path: RnaPath, prop: bpy.types.CollectionProperty, fixed: Struct) -> Applied:
            return option.of_optional(owners.get(path)).map(lambda collection: resized_owned(struct, path, prop, fixed, collection.children)).default_with(Applied)

        def resized_owned(struct: Native, path: RnaPath, prop: bpy.types.CollectionProperty, fixed: Struct, children: tuple[RnaPath, ...], /) -> Applied:
            held = rna_definition(fixed).properties
            rows = tuple(
                {identifier: projected(value) for name, value in values[at].items() for identifier in name[:1] if len(name) == 1 and isinstance(identifier, str) and identifier in held}
                for at in children
            )
            items = getattr(struct, prop.identifier)
            subject = f"{struct!r}.{prop.identifier}"
            match _ADDED.get(type(fixed)), fixed:
                case None, bpy.types.PropertyGroup() if prop.is_runtime:
                    return changed(items, path, rows, lambda grown, _: grown.add(), lambda grown: len(grown) - 1).map_error(partial(Fault.of, Refusal.REFUSED, subject)).default_with(Applied.refused)
                case None, _:
                    return Applied() if (present := sum(item is not None for item in items)) == len(rows) else Applied.refused(Fault.of(Reason.OUTSIDE, subject, len(rows), member=present))
                case adding, _:
                    return changed(items, path, rows, adding, lambda grown: grown[-1]).map_error(partial(Fault.of, Refusal.REFUSED, subject)).default_with(Applied.refused)

        def members(struct: Native, key: RnaPath, names: tuple[tuple[RnaPath, W], ...], answers: list[Applied]) -> _Walk:
            found = tuple((name, value, Descriptor.resolve(struct, name, bpy.types.Property).to_option()) for name, value in names)
            ordered = sequenced((descriptor.owner, holder, descriptor, value) for _, value, held in found for descriptor in held.to_list() for holder in struct_at(struct, descriptor.owner).to_list())
            rest: tuple[tuple[RnaPath, W], ...] = tuple((name, value) for name, value, held in found if held.is_none())
            report = Applied.join(member(holder, key, descriptor, value) for _, holder, descriptor, value in ordered)
            retried: list[Applied] = []
            match report.outcome.is_ok() and 0 < len(rest) < len(names):
                case True:
                    yield members(current(struct), key, rest, retried)
                case False:
                    pass
            answers.append(report.then(lambda: retried[0] if retried else Applied(skipped=tuple((*key, *name) for name, _ in rest))))

        def wrote(struct: Native, key: RnaPath, answers: list[Applied]) -> _Walk:
            written: list[Applied] = []
            yield members(struct, key, tuple((name, value) for name, value in values[key].items() if (key, name) not in completed), written)
            refined = current(struct)
            result = written[0].then(
                lambda: Applied.join(
                    resized(refined, (*key, prop.identifier), prop, fixed)
                    for held in defined(refined).to_list()
                    for prop in held.properties
                    if isinstance(prop, bpy.types.CollectionProperty) and not issubclass(type(prop.fixed_type), bpy.types.ID)
                    for fixed in option.of_optional(prop.fixed_type).to_list()
                )
            )
            answers.append(result)
            yield from (located(child, answers) for child in (owners[key].children if result.outcome.is_ok() else ()))
            match refined:
                case bpy.types.CurveMapping() | bpy.types.CurveProfile():
                    refined.update()
                case _:
                    pass

        def located(key: RnaPath, answers: list[Applied]) -> _Walk:
            match struct_at(owner, key):
                case Some(struct):
                    yield wrote(struct, key, answers)
                case _:
                    answers.append(Applied(skipped=(key,)))

        outcomes: list[Applied] = []

        def applied() -> _Walk:
            groups = groupby(leads, key=lambda lead: lead[2].prop)

            def leading(report: Applied, /) -> _Walk:
                match next(groups, None) if report.outcome.is_ok() else None:
                    case _, group:
                        yield leading(report.then(lambda: Applied.join(starmap(member, group))))
                    case None:
                        outcomes.append(report)
                        yield from (located(key, outcomes) for key in tree.roots if report.outcome.is_ok())

            yield leading(Applied())

        return catch(_walk, exception=ReferenceError)(applied()).map(lambda _: Applied.join(outcomes)).map_error(partial(Fault.of, Refusal.REFUSED, owner)).default_with(Applied.refused)

    return application(owner, tree)


def assigned(root: Struct, members: Mapping[RnaPath, Value]) -> Outcome[None]:
    """Writes members under root through the snapshot writer, in host order.

    Args:
        root: Struct the member paths start from.
        members: Value per member path.

    Returns:
        Faults of every refused write and of every path naming no member, accumulated.
    """
    written = Snapshot.of(type(root), members).apply(root)
    return accumulated((written.outcome, *(Error(Fault.of(Reason.ABSENT, root, member=rna(path))) for path in written.skipped))).map(lambda _: None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SNAPSHOT_DECODER", "Applied", "Capture", "Snapshot", "applied_tree", "assigned", "referenced"]
