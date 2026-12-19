"""RNA value snapshots: bounded recursive walks, flat-member fast paths, host-ordered writes, projection, and clipboard transfer."""

from collections import defaultdict
from collections.abc import Callable, Collection, Iterable, Iterator, Mapping
import copy
from functools import partial
from itertools import chain, starmap
from typing import Final, Protocol, Self, TypeIs

import bpy
from expression import Error, identity, NOTHING, Ok, Option, option, Some, try_downcast
from expression.extra.result import catch
import msgspec
import numpy

from rasm.records.faults import accumulated, Fault, Faults, Outcome, Reason
from rasm.records.trees import merge, Owner, transfer, Tree

from ...errors import HostReason
from .descriptors import Descriptor, effective, LEADING, sequenced, Value
from .paths import defined, id_path, is_collection, Native, NativeOwner, rna, rna_definition, RnaPath, Step, Struct, struct_at, target_type

# --- [TYPES] ----------------------------------------------------------------------------


class Elements(Protocol):
    """Struct collection the host grows and shrinks through its own calls."""

    def __len__(self) -> int: ...

    def __getitem__(self, index: int, /) -> object: ...

    def __iter__(self) -> Iterator[object]: ...

    def add(self, *values: object) -> object: ...

    def new(self, *values: object) -> object: ...

    def remove(self, item: object, /) -> object: ...


# --- [CONSTANTS] ------------------------------------------------------------------------

MAX_DEPTH: Final = 64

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
        return answer.map(lambda prior: cls(written=(path,)) if prior.is_some() else cls(unchanged=(path,))).default_with(lambda faults: cls.refused(at_path(path, faults)))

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
    def of[P: RnaPath](cls, struct: type[Struct], values: Mapping[P, Value]) -> Self:
        """Returns snapshot of member values, each path placed under the owner its last identifier names."""
        rows: defaultdict[RnaPath, list[tuple[RnaPath, Value]]] = defaultdict(list)

        for path, value in values.items():
            last = max((index for index, step in enumerate(path) if isinstance(step, str)), default=0)
            rows[path[:last]].append((path[last:], value))
        owners = tuple(sorted(rows, key=len))
        return cls(struct=rna_definition(struct).identifier, tree=Tree(roots=owners, rows=tuple((owner, Owner[Value, RnaPath, RnaPath](rows=tuple(rows[owner]))) for owner in owners)))

    @classmethod
    def capture(cls, owner: Native, selection: Option[tuple[Descriptor, ...]] = NOTHING, *, owned: Callable[[str], bool] = lambda _: False, inactive: bool = False) -> Outcome[Self]:
        """Captures assignable values keyed by owner path, using a direct flat-member fast path for flat selections.

        Args:
            owner: Struct whose members the snapshot holds.
            selection: Members to capture, every host-declared saved member when Nothing.
            owned: Whether the capturing extension declares a script property by its identifier, captured beside the host's own.
            inactive: Whether latent saved values disabled by their current governors join the snapshot.

        Returns:
            Snapshot, refused fault for a removed struct.
        """

        def stored_value(descriptor: Descriptor, struct: Native, _compound: Option[Tree[Value, RnaPath, RnaPath]] = NOTHING) -> Option[Value]:
            match descriptor.prop, descriptor.read(struct):
                case bpy.types.EnumProperty(is_enum_flag=False), "":
                    return NOTHING
                case bpy.types.PointerProperty(is_never_none=True), None:
                    return NOTHING
                case _, value:
                    return Some(value)

        def captured(kind: type[Self]) -> Self:
            definition = rna_definition(owner)
            match selection:
                case Some(descriptors) if all(
                    not descriptor.owner and not descriptor.coordinates and descriptor.valued() and not descriptor.compound and isinstance(owner, descriptor.root) for descriptor in descriptors
                ):
                    props = definition.properties
                    rows = (
                        tuple(
                            ((descriptor.prop.identifier,), value)
                            for descriptor in descriptors
                            if try_downcast(bpy.types.Property, props.get(descriptor.prop.identifier)) == descriptor.prop
                            for value in stored_value(descriptor, owner).to_list()
                        )
                        if inactive or effective(owner)
                        else ()
                    )
                    tree = Tree(roots=((),), rows=(((), Owner[Value, RnaPath, RnaPath](rows=rows)),)) if rows else Tree(roots=(), rows=())
                case _:
                    tree = Capture[Value](owner, stored_value, selection, owned=owned, inactive=inactive).tree()
            return kind(struct=definition.identifier, tree=tree)

        return catch(captured, exception=ReferenceError)(cls).map_error(partial(Fault.of, HostReason.REFUSED, owner))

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
        """Returns unlocked assignments with resulting current state."""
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
        """Applies the clipboard snapshot to each owner of its struct over the values it holds now."""
        subject = f"{manager!r}.clipboard"
        match Snapshot.parsed(subject, manager.clipboard):
            case Error(faults):
                return Error(faults)
            case Ok(clip):
                pass

        def apply(owner: Struct) -> Outcome[Applied]:
            match Snapshot.capture(owner):
                case Error(faults):
                    return Error(faults)
                case Ok(target):
                    report = copy.replace(clip, tree=merge(target.tree, transfer(target.tree, clip.tree))).apply(owner)
                    return report.outcome.map(lambda _: report)

        candidates = tuple((rna_definition(owner).identifier, owner) for owner in owners)
        targets = tuple(owner for identifier, owner in candidates if identifier == clip.struct)
        return accumulated(map(apply, targets)) if targets else Error(Fault.of(Reason.OUTSIDE, subject, clip.struct, member=", ".join(dict.fromkeys(identifier for identifier, _ in candidates))))


# --- [CODECS] ---------------------------------------------------------------------------

SNAPSHOT_DECODER: Final = msgspec.json.Decoder(Snapshot)

# --- [SERVICES] -------------------------------------------------------------------------


class Capture[W]:
    """One bounded recursive walk of a source into value tree rows with a call-local cycle guard."""

    # --- [STATE]

    __slots__ = ("expanded", "inactive", "native", "owned", "owner", "owners", "read", "roots", "seen", "selection", "source", "valued")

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
        """Initializes one capture walk with a local cycle-guard set."""
        self.owner, self.read, self.native, self.owned = owner, read, native or nested.is_some(), owned
        self.inactive = inactive
        self.valued = valued.default_with(lambda: partial(Descriptor.valued, native=self.native))
        match nested:
            case Some((source, descriptor, ancestors)):
                self.source, self.expanded, self.seen, self.selection = source, Some(descriptor), set(ancestors), Some((descriptor,))
            case _:
                self.source, self.expanded, self.seen, self.selection = owner, NOTHING, set(), selection
        self.roots, self.owners = prior.map(lambda tree: (tree.roots, dict(tree.rows))).default_value(((), {}))

    # --- [KEYS]

    @staticmethod
    def beneath(path: RnaPath, root: RnaPath) -> bool:
        """Whether path sits strictly under root."""
        return len(path) > len(root) and path[: len(root)] == root

    @staticmethod
    def address(struct: Native) -> tuple[int, str]:
        """Returns the call-local walk identity of a struct or collection for cycle detection."""
        return (struct.as_pointer() if isinstance(struct, bpy.types.bpy_struct) else id(struct), rna_definition(struct).identifier)

    def keyed(self, struct: Native, path: RnaPath) -> RnaPath:
        """Returns the row key of a struct, a native top-level walk keying by session UID and path."""
        match self.native, self.expanded.is_none():
            case True, True:
                block, at = referenced(self.owner, struct, path)
                return (block.session_uid, *at) if isinstance(block, bpy.types.ID) else path
            case _:
                return path

    # --- [WALKS]

    def _read_value(self, descriptor: Descriptor, struct: Native, inside: frozenset[tuple[int, str]], depth: int) -> Option[W]:
        """Expands native compounds via bounded recursion before reading one member."""
        compound: Option[Tree[W, RnaPath, RnaPath]] = (
            Some(
                Capture(
                    self.owner, self.read, nested=Some((struct, Descriptor(root=type(struct), prop=descriptor.prop), inside)), owned=self.owned, valued=Some(self.valued), inactive=self.inactive
                ).tree(depth=depth + 1)
            )
            if self.native and descriptor.compound and depth < MAX_DEPTH
            else NOTHING
        )
        return self.read(descriptor, struct, compound)

    def _values(self, descriptor: Descriptor, struct: Native, prior: Mapping[RnaPath, W], inside: frozenset[tuple[int, str]], depth: int) -> Iterator[tuple[RnaPath, W]]:
        name = descriptor.prop.identifier
        arrayed = not descriptor.coordinates and isinstance(descriptor.prop, bpy.types.BoolProperty | bpy.types.IntProperty | bpy.types.FloatProperty) and descriptor.prop.is_array
        indices = numpy.ndindex(*Descriptor.dimensions(descriptor.prop)) if arrayed and any(len(path) > 1 and path[0] == name for path in prior) else (descriptor.coordinates,)
        return (
            ((name, *at), value)
            for at in indices
            if (name,) not in prior and (name, *at) not in prior
            for picked in (descriptor if at == descriptor.coordinates else copy.replace(descriptor, coordinates=at),)
            for value in self._read_value(picked, struct, inside, depth).to_list()
        )

    def _branched(self, struct: Native, key: RnaPath, prop: bpy.types.Property, inside: frozenset[tuple[int, str]], depth: int, *, selected: bool = False) -> tuple[RnaPath, ...]:
        """Returns pointer or collection child keys in native order."""
        if depth >= MAX_DEPTH:
            return ()
        path = (*key, prop.identifier)
        match prop:
            case bpy.types.CollectionProperty():
                kind = target_type(prop)
                match kind is not None and issubclass(kind, bpy.types.ID), path in self.owners:
                    case True, _ if not selected:
                        return ()
                    case _, True:
                        return (path,)
                    case True, _:
                        children = ()
                    case _:
                        children = tuple(child for step, item in collection_rows(struct, prop, indexed=self.expanded.is_some()) for child in self._walked(item, (*path, step), inside, depth + 1))
                match children:
                    case () if not selected and getattr(struct, prop.identifier):
                        return ()
                    case _:
                        self.owners[path] = Owner(children=children)
                        return (path,)
            case bpy.types.PointerProperty(is_readonly=True):
                kind = target_type(prop)
                if kind is not None and issubclass(kind, bpy.types.ID):
                    return ()
                child = getattr(struct, prop.identifier)
                return self._walked(child, path, inside, depth + 1) if child is not None and (self.inactive or effective(child)) else ()
            case _:
                return ()

    def _walked(self, struct: Native, path: RnaPath, above: frozenset[tuple[int, str]], depth: int) -> tuple[RnaPath, ...]:
        """Reserves one unseen owner, reads values and descendants directly, and returns its key tuple."""
        if depth >= MAX_DEPTH:
            return ()
        identity_key = self.address(struct)
        if identity_key in self.seen:
            return ()
        self.seen.add(identity_key)
        inside, key = above | {identity_key}, self.keyed(struct, path)
        members = (
            *Descriptor.saved(struct, owned=self.owned, inactive=self.inactive),
            *(
                Descriptor(root=type(struct), prop=prop)
                for prop in option.of_optional(rna_definition(struct).name_property).filter(lambda prop: self.expanded.is_some() and not prop.is_readonly).to_list()
            ),
        )
        held = self.owners.setdefault(key, Owner())
        rows = tuple(row for descriptor in members if self.valued(descriptor) for row in self._values(descriptor, struct, held.values, inside, depth))
        nested = tuple(child for descriptor in members if not (self.native and descriptor.compound) for child in self._branched(struct, path, descriptor.prop, inside, depth))
        self.owners[key] = Owner(rows=(*held.rows, *rows), children=tuple(dict.fromkeys((*held.children, *nested))))
        return (key,)

    def _picked(self, descriptor: Descriptor, above: frozenset[tuple[int, str]], depth: int) -> tuple[RnaPath, ...]:
        """Reads selected members, expanding array elements and enclosing native compounds via direct recursion."""
        if depth >= MAX_DEPTH:
            return ()
        match descriptor.owner_of(self.source, inactive=self.inactive):
            case Some(struct):
                pass
            case _:
                return ()
        inside = above | {self.address(struct)}

        def enclosure() -> Descriptor | None:
            source = self.source
            if not (self.native and self.expanded.is_none() and not is_collection(source) and not is_collection(struct)):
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

        if (found := enclosure()) is not None:
            return self._picked(found, above, depth + 1)
        if self.expanded != Some(descriptor) and self.valued(descriptor):
            key = self.keyed(struct, descriptor.owner)
            name: RnaPath = (descriptor.prop.identifier, *descriptor.coordinates)
            held = self.owners.get(key, Owner[W, RnaPath, RnaPath]())
            match name:
                case _ if self.native and any(self.beneath(key, (*at, *held_name)) for at, kept in self.owners.items() for held_name in kept.values):
                    return ()
                case _ if rows := tuple(self._values(descriptor, struct, held.values, inside, depth)):
                    self.owners[key] = copy.replace(held, rows=(*held.rows, *rows))
                    return (key,)
                case _:
                    return (key,) if any(path[: len(name)] == name or path == name[:1] for path in held.values) else ()

        nested = self._branched(struct, descriptor.owner, descriptor.prop, inside, depth, selected=True)
        if self.expanded != Some(descriptor) and not isinstance(descriptor.prop, bpy.types.CollectionProperty):
            return nested
        parent = self.owners.setdefault(descriptor.owner, Owner())
        self.owners[descriptor.owner] = copy.replace(parent, children=tuple(dict.fromkeys((*parent.children, *nested))))
        return (descriptor.owner,)

    def tree(self, *, depth: int = 0) -> Tree[W, RnaPath, RnaPath]:
        """Returns selected or whole-source values under owner paths, preserving prior roots and rows."""
        ancestors = frozenset(self.seen)
        collected = self.selection.map(lambda descriptors: tuple(chain.from_iterable(self._picked(descriptor, ancestors, depth) for descriptor in descriptors))).default_with(
            lambda: self._walked(self.source, (), ancestors, depth)
        )
        roots = (*self.roots, *collected)
        nested = frozenset(child for held in self.owners.values() for child in held.children)
        return Tree(roots=tuple(dict.fromkeys(key for key in roots if key not in nested)), rows=tuple(self.owners.items()))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [CAPTURE]


def collection_rows(owner: Native, prop: bpy.types.CollectionProperty, /, *, indexed: bool = False) -> tuple[tuple[Step, Struct], ...]:
    """Reads collection rows with unique native keys or their live indices."""
    items: tuple[tuple[int, Struct], ...] = tuple((index, item) for index, item in enumerate(getattr(owner, prop.identifier)) if isinstance(item, bpy.types.bpy_struct))
    name = prop.fixed_type.name_property if prop.fixed_type is not None and not indexed else None
    keys = tuple(getattr(item, name.identifier) for _, item in items) if name is not None else ()
    return tuple(((key,), item) for key, (_, item) in zip(keys, items)) if keys and all(keys) and len(set(keys)) == len(keys) else items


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
    """Writes stored or native values in host order via direct bounded recursion, reporting every write, resize, and skip once."""

    def application(target_owner: Native, target_tree: Tree[W, RnaPath, RnaPath], depth: int) -> Applied:
        if depth >= MAX_DEPTH:
            return Applied()
        owners = target_tree.owners
        completed: set[tuple[RnaPath, RnaPath]] = set()

        def current(struct: Native) -> Native:
            match struct:
                case bpy.types.bpy_struct(id_data=bpy.types.ID() as block):
                    return id_path(struct).bind(lambda path: struct_at(block, path)).default_value(struct)
                case _:
                    return struct

        def member(struct: Native, key: RnaPath, descriptor: Descriptor, value: W) -> Applied:
            desired = projected(value)
            holder = current(struct)
            return application(holder, desired, depth + 1) if is_compound(desired) else Applied.reported((*key, *descriptor.path), descriptor.write(holder, desired))

        def resized(struct: Native, path: RnaPath, prop: bpy.types.CollectionProperty, kind: type[Struct], children: tuple[RnaPath, ...], /) -> Applied:
            items: Elements = getattr(struct, prop.identifier)
            subject = f"{struct!r}.{prop.identifier}"

            def value(at: RnaPath, name: str, default: object = None) -> object:
                match owners[at].values:
                    case held if (name,) in held:
                        return projected(held[name,])
                    case _:
                        return default

            @catch(exception=RuntimeError)
            def resize(add: Callable[[RnaPath], object], remove_last: Callable[[], object]) -> Applied:
                size = len(items)
                for at in children[size:]:
                    add(at)
                for _ in range(size - len(children)):
                    items.remove(remove_last())
                return Applied(written=(path,) if size != len(children) else ())

            match kind:
                case bpy.types.CurveMapPoint | bpy.types.CurveProfilePoint:
                    create = items.new if kind is bpy.types.CurveMapPoint else items.add
                    result = resize(lambda at: create(*numpy.asarray(value(at, "location"), dtype=numpy.float64)), lambda: items[-1])
                case bpy.types.ColorRampElement | bpy.types.FreestyleLineSet:
                    parameter = next(param for param in rna_definition(items).functions["new"].parameters if not param.is_output)

                    def create_element(at: RnaPath) -> object:
                        match parameter, at[-1]:
                            case bpy.types.StringProperty(), (str(key),):
                                return items.new(key)
                            case bpy.types.StringProperty(default=default), _:
                                return items.new(str(value(at, parameter.identifier, default)))
                            case bpy.types.FloatProperty(default=default), _:
                                return items.new(value(at, parameter.identifier, default))
                            case _:
                                raise TypeError(parameter)

                    result = resize(create_element, lambda: items[-1])
                case _ if prop.is_runtime and issubclass(kind, bpy.types.PropertyGroup):
                    result = resize(lambda _: items.add(), lambda: len(items) - 1)
                case _:
                    present = sum(item is not None for item in items)
                    return Applied() if present == len(children) else Applied.refused(Fault.of(Reason.OUTSIDE, subject, len(children), member=present))
            return result.map_error(partial(Fault.of, HostReason.REFUSED, subject)).default_with(Applied.refused)

        def wrote(struct: Native, key: RnaPath, node_depth: int) -> Applied:
            report = _written_members(struct, key, tuple((name, value) for name, value in owners[key].values.items() if (key, name) not in completed), member, node_depth)
            refined = current(struct)
            result = report.then(
                lambda: Applied.join(
                    resized(refined, path, prop, kind, owners[path].children)
                    for held in defined(refined).to_list()
                    for prop in held.properties
                    if isinstance(prop, bpy.types.CollectionProperty) and (kind := target_type(prop)) is not None and not issubclass(kind, bpy.types.ID)
                    for path in ((*key, prop.identifier),)
                    if path in owners
                )
            )
            child_outcomes = tuple(located(child, node_depth + 1) for child in (owners[key].children if result.outcome.is_ok() and node_depth < MAX_DEPTH else ()))
            updated_curve(refined)
            return Applied.join((result, *child_outcomes))

        def located(key: RnaPath, node_depth: int) -> Applied:
            match struct_at(target_owner, key):
                case Some(struct):
                    return wrote(struct, key, node_depth)
                case _:
                    return Applied(skipped=(key,))

        def phases() -> Iterator[Applied]:
            for prop in LEADING:
                name: RnaPath = (prop.identifier,)
                leads = tuple(
                    (struct, key, Descriptor(root=type(struct), prop=prop), held.values[name])
                    for key, held in owners.items()
                    if name in held.values
                    for struct in struct_at(target_owner, key, bpy.types.bpy_struct).to_list()
                    if try_downcast(bpy.types.Property, rna_definition(struct).properties.get(prop.identifier)) == prop
                )
                completed.update((key, name) for _, key, _, _ in leads)
                report = Applied.join(starmap(member, leads))
                yield report
                if report.outcome.is_error():
                    return
            yield from (located(key, depth) for key in target_tree.roots)

        try:
            return Applied.join(phases())
        except ReferenceError as error:
            return Applied.refused(Fault.of(HostReason.REFUSED, target_owner, error))

    return application(owner, tree, 0)


def at_path(path: RnaPath, faults: Faults, /) -> Faults:
    subject = rna(path)
    return (copy.replace(faults[0], subject=subject), *(copy.replace(fault, subject=subject) for fault in faults[1:]))


def updated_curve(holder: Native, /) -> None:
    match holder:
        case bpy.types.CurveMapping() | bpy.types.CurveProfile():
            holder.update()
        case _:
            pass


def _written_members[W](struct: Native, key: RnaPath, rows: tuple[tuple[RnaPath, W], ...], apply: Callable[[Native, RnaPath, Descriptor, W], Applied], depth: int = 0, /) -> Applied:
    schema = defined(struct).to_optional()

    def locate(path: RnaPath) -> Option[tuple[Native, Descriptor]]:
        match path:
            case (str(name),) if schema is not None:
                return option.of_optional(try_downcast(bpy.types.Property, schema.properties.get(name))).map(lambda prop: (struct, Descriptor(root=type(struct), prop=prop)))
            case _:
                return Descriptor.located(struct, path).to_option()

    resolved = tuple((path, value, locate(path)) for path, value in rows)
    ordered = sequenced((descriptor.owner, holder, descriptor, value) for _, value, found in resolved for holder, descriptor in found.to_list())
    remaining = tuple((path, value) for path, value, found in resolved if found.is_none())
    written = Applied.join(apply(holder, key, descriptor, value) for _, holder, descriptor, value in ordered)
    match remaining:
        case ():
            return written
        case _ if written.outcome.is_ok() and ordered and depth < MAX_DEPTH:
            return Applied.join((written, _written_members(struct.type_recast() if not is_collection(struct) else struct, key, remaining, apply, depth + 1)))
        case _:
            return copy.replace(written, skipped=(*written.skipped, *((*key, *path) for path, _ in remaining)))


def assigned(root: Struct, members: Mapping[RnaPath, Value]) -> Outcome[None]:
    """Writes members under root in host order, using a direct `Descriptor` fast path for flat single-segment paths.

    Args:
        root: Struct the member paths start from.
        members: Value per member path.

    Returns:
        Faults of every refused write and of every path naming no member, accumulated.
    """

    def flat() -> Applied:
        report = _written_members(root, (), tuple(members.items()), lambda holder, _, descriptor, value: Applied.reported(descriptor.path, descriptor.write(holder, value)))
        match report.outcome, report.skipped:
            case Ok(), ():
                updated_curve(root)
            case _:
                pass
        return report

    if not members:
        return Ok(None)
    try:
        written = flat() if all(len(path) == 1 and isinstance(path[0], str) for path in members) else Snapshot.of(type(root), members).apply(root)
        return accumulated((written.outcome, *(Error(Fault.of(Reason.ABSENT, root, member=rna(path))) for path in written.skipped))).map(lambda _: None)
    except ReferenceError as error:
        return Error(Fault.of(HostReason.REFUSED, root, error))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SNAPSHOT_DECODER", "Applied", "Capture", "Snapshot", "applied_tree", "assigned", "is_compound", "referenced"]
