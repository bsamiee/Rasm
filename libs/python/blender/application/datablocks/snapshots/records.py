"""Durable RNA value snapshots, projection, and JSON interchange."""

from collections.abc import Callable, Collection, Mapping
from contextlib import ExitStack
import copy
from functools import partial
from types import MappingProxyType
from typing import Final, Self

import bpy
from expression import Error, NOTHING, Ok, Option, Some, try_downcast
from expression.extra.result import catch
import msgspec

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.availability import effective
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import beneath, joined
from rasm.datablocks.rna.structs import BpyStruct, is_collection, rna_definition, RnaOwner, struct_at
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import differing, held_beside, owned_tree, relocated, restore, WriteReport, written_tree
from rasm.datablocks.snapshots.capture import Ancestors, Capture, held_value
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.trees import Node, Tree

# --- [TYPES] ----------------------------------------------------------------------------


class Snapshot(msgspec.Struct, frozen=True, kw_only=True):
    """Values of one struct type by data path, captured, compared, applied to others and kept as JSON."""

    struct: str
    tree: Tree[Value, str, str]

    @property
    def values(self) -> Mapping[str, Value]:
        """Values by data path from the struct."""
        return MappingProxyType({joined(owner, name): value for owner, held in self.tree.rows for name, value in held.rows})

    # --- [CAPTURE]

    @classmethod
    def of(cls, struct: type[BpyStruct], values: Mapping[str, Value]) -> Self:
        """Returns the snapshot of stated values by data path from the struct type."""
        return cls(struct=rna_definition(struct).identifier, tree=owned_tree(values))

    @classmethod
    def capture(cls, owner: RnaOwner, selection: Option[tuple[Descriptor, ...]] = NOTHING, *, owned: Callable[[str], bool] = lambda _: False, inactive: bool = False) -> Outcome[Self]:
        """Capture assignable values by their paths relative to the owner."""

        def stored_value(descriptor: Descriptor, struct: RnaOwner, _above: Ancestors = frozenset()) -> Option[Value]:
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
                            (descriptor.prop.identifier, value)
                            for descriptor in descriptors
                            if try_downcast(bpy.types.Property, props.get(descriptor.prop.identifier)) == descriptor.prop
                            for value in stored_value(descriptor, owner).to_list()
                        )
                        if inactive or effective(owner)
                        else ()
                    )
                    tree = Tree(roots=("",), rows=(("", Node[Value, str, str](rows=rows)),)) if rows else Tree(roots=(), rows=())
                case _:
                    tree = Capture[Value](owner, stored_value, selection, owned=owned, inactive=inactive).tree()
            return kind(struct=definition.identifier, tree=tree)

        return catch(captured, exception=ReferenceError)(cls).map_error(partial(Fault.of, BlenderReason.REFUSED, owner))

    # --- [APPLICATION]

    def apply(self, owner: RnaOwner, /, *, scope: ExitStack | None = None) -> WriteReport:
        """Writes snapshot to owner in host order. A scope puts every value back when it closes, together with what a setting among them reset."""

        def undoable(scope: ExitStack) -> WriteReport:
            paths = self.reached(owner)
            own, beside = {path: value for path in paths for value in held_value(owner, path).to_list()}, held_beside(owner, paths)
            report = written_tree(owner, self.tree)
            if report.prior:
                scope.callback(restore, relocated(owner), own, beside)
            return report

        match rna_definition(owner).identifier:
            case self.struct:
                return written_tree(owner, self.tree) if scope is None else undoable(scope)
            case identifier:
                return WriteReport.refused(Fault.of(Reason.OUTSIDE, owner, self.struct, member=identifier))

    def selection(self, owner: RnaOwner) -> tuple[Descriptor, ...]:
        """Resolves the properties the snapshot writes on an owner, and the curves and collections holding any of them."""
        nested = (descriptor for path in filter(None, self.tree.nodes) for descriptor in Descriptor.resolve(owner, path, bpy.types.Property).to_option().to_list() if descriptor.compound)
        members = (descriptor for path in self.values for descriptor in Descriptor.resolve(owner, path, bpy.types.Property).to_option().to_list())
        return (*nested, *members)

    def reached(self, owner: RnaOwner) -> tuple[str, ...]:
        """Returns the paths a write to an owner changes, a curve or collection whole in place of what it holds."""
        chosen = self.selection(owner)
        whole = tuple(descriptor.path for descriptor in chosen if descriptor.compound)
        return tuple(dict.fromkeys(descriptor.path for descriptor in chosen if not any(beneath(descriptor.path, root) and descriptor.path != root for root in whole)))

    def matches(self, owner: RnaOwner, locked: frozenset[str] = frozenset()) -> Outcome[bool]:
        """Whether an owner holds every value and collection length, those beneath locked paths left out."""

        def free(path: str) -> bool:
            return not any(beneath(path, root) for root in locked)

        def sized(path: str, held: Node[Value, str, str]) -> bool:
            return struct_at(owner, path).filter(lambda live: not is_collection(live) or len(live) == len(held.children)).is_some()

        identifier = rna_definition(owner).identifier
        if self.struct != identifier:
            return Error(Fault.of(Reason.OUTSIDE, owner, self.struct, member=identifier))
        return Ok(all(sized(path, held) for path, held in self.tree.rows if free(path)) and not differing(owner, {path: value for path, value in self.values.items() if free(path)}))

    def projected(self, owner: RnaOwner, current: "Snapshot", locked: frozenset[str] = frozenset()) -> Outcome[tuple["Snapshot", "Snapshot"]]:
        """Returns unlocked assignments with resulting current state."""
        identifier = rna_definition(owner).identifier
        owners, present = self.tree.nodes, current.tree.nodes

        def within(path: str, roots: Collection[str]) -> bool:
            return any(beneath(path, root) for root in roots)

        def split() -> tuple[Snapshot, Snapshot]:
            free = {
                key: Node[Value, str, str](
                    rows=tuple((name, value) for name, value in held.rows if not locked or not within(joined(key, name), locked)),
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
                else Node[Value, str, str](rows=tuple({**previous.values, **held.values}.items()), children=tuple(dict.fromkeys((*previous.children, *held.children))))
                for key, held in free.items()
                for previous in (base.get(key, Node[Value, str, str]()),)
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
        return catch(_DECODER.decode, exception=msgspec.DecodeError)(text).map_error(partial(Fault.of, Reason.UNREADABLE, subject))

    def copied(self, manager: bpy.types.WindowManager) -> None:
        """Copies snapshot to the system clipboard as JSON."""
        manager.clipboard = self.text

    @staticmethod
    def pasted(manager: bpy.types.WindowManager, owners: tuple[BpyStruct, ...]) -> Outcome[tuple[WriteReport, ...]]:
        """Applies the clipboard snapshot to each owner of its struct over the values it holds now."""
        subject = f"{manager!r}.clipboard"

        def paste(clip: Snapshot) -> Outcome[tuple[WriteReport, ...]]:
            def apply(owner: BpyStruct, target: Snapshot) -> Outcome[WriteReport]:
                report = copy.replace(clip, tree=target.tree.patched(target.tree.updates_from(clip.tree))).apply(owner)
                return report.outcome.map(lambda _: report)

            candidates = tuple((rna_definition(owner).identifier, owner) for owner in owners)
            targets = tuple(owner for identifier, owner in candidates if identifier == clip.struct)
            if not targets:
                return Error(Fault.of(Reason.OUTSIDE, subject, clip.struct, member=", ".join(dict.fromkeys(identifier for identifier, _ in candidates))))
            return accumulated(Snapshot.capture(owner).bind(partial(apply, owner)) for owner in targets)

        return Snapshot.parsed(subject, manager.clipboard).bind(paste)


_DECODER: Final = msgspec.json.Decoder(Snapshot)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Snapshot"]
