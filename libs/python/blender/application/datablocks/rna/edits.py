"""RNA property assignment and reversible edits."""

from collections.abc import Iterable, Mapping
from contextlib import ExitStack

from expression import Error, identity, Ok

from rasm.datablocks.errors import HostReason
from rasm.datablocks.rna.paths import rna, rna_definition, RnaPath, Struct
from rasm.datablocks.rna.values import Value
from rasm.datablocks.snapshots.assignments import Applied, applied_tree, owned_tree, updated_curve, written_members
from rasm.records.faults import accumulated, Fault, Outcome, Reason

# --- [OPERATIONS] -----------------------------------------------------------------------


def assigned(root: Struct, members: Mapping[RnaPath, Value | Struct]) -> Outcome[None]:
    """Applies RNA members in host order and reports missing paths alongside refused writes."""

    def flat() -> Applied:
        report = written_members(root, (), tuple(members.items()), lambda holder, _, descriptor, value: Applied.reported(descriptor.path, descriptor.write(holder, value)))
        match report.outcome, report.skipped:
            case Ok(), ():
                updated_curve(root)
            case _:
                pass
        return report

    if not members:
        return Ok(None)
    try:
        written = flat() if all(len(path) == 1 and isinstance(path[0], str) for path in members) else applied_tree(root, owned_tree(members), identity)
        return accumulated((written.outcome, *(Error(Fault.of(Reason.ABSENT, root, member=rna(path))) for path in written.skipped))).map(lambda _: None)
    except ReferenceError as error:
        return Error(Fault.of(HostReason.REFUSED, root, error))


def restored(result: Outcome[object], /) -> None:
    """Raises a restoration failure when a native edit unwinds."""
    match result:
        case Error(faults):
            raise RuntimeError("\n".join(fault.message for fault in faults))
        case Ok():
            return


def edited(scope: ExitStack, owner: Struct, members: Mapping[str, Value | Struct], /, *coupled: str) -> Outcome[None]:
    """Restores requested and coupled properties when the edit scope closes."""
    prior = values_of(owner, (*members, *coupled))
    scope.callback(lambda: restored(assigned(owner, prior)))
    return assigned(owner, {(name,): value for name, value in members.items()})


def values_of(owner: Struct, names: Iterable[str], /) -> dict[RnaPath, Value | Struct]:
    """Reads the requested properties present on the current RNA type."""
    properties = rna_definition(owner).properties
    return {(name,): getattr(owner, name) for name in names if name in properties}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["assigned", "edited", "restored", "values_of"]
