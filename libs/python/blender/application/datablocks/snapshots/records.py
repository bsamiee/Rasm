"""Durable RNA value snapshots, projection, and JSON interchange."""

from collections import defaultdict
from collections.abc import Callable, Collection, Mapping
import copy
from functools import partial
from typing import Final, Self

import bpy
from expression import Error, identity, NOTHING, Ok, Option, Some, try_downcast
from expression.extra.result import catch
import msgspec

from rasm.datablocks.errors import HostReason
from rasm.datablocks.rna.availability import effective
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import Native, rna_definition, RnaPath, Struct
from rasm.datablocks.rna.values import Value
from rasm.datablocks.snapshots.assignments import Applied, applied_tree
from rasm.datablocks.snapshots.capture import Capture
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.trees import merge, Owner, transfer, Tree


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
        """Capture assignable values by their paths relative to the owner."""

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

# --- [EXPORTS] -------------------------------------------------------------------------

__all__ = ["SNAPSHOT_DECODER", "Snapshot"]
