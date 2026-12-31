"""Values of a struct by data path: read whole or selected, compared, applied to others and kept as JSON."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from functools import partial
from typing import Final, Self

import bpy
from expression import Error, Ok
from expression.extra.result import catch
import msgspec

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.rna.contents import contents
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import beneath
from rasm.datablocks.rna.structs import BpyStruct, rna_definition, RnaOwner
from rasm.datablocks.rna.values import snapshot_value, Value
from rasm.datablocks.rna.writes import differing, scoped, WriteReport
from rasm.records.faults import accumulated, Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------


class Snapshot(msgspec.Struct, frozen=True, kw_only=True):
    """Values of one struct type by data path, a collection's path holding how many items it has."""

    struct: str
    values: Mapping[str, Value]

    # --- [CAPTURE]

    @classmethod
    def of(cls, struct: type[BpyStruct], values: Mapping[str, Value]) -> Self:
        """Returns the snapshot of stated values by data path from the struct type."""
        return cls(struct=rna_definition(struct).identifier, values=dict(values))

    @classmethod
    def capture(cls, owner: RnaOwner, selection: tuple[Descriptor, ...] | None = None, *, owned: Callable[[str], bool] = lambda _: False, inactive: bool = False) -> Outcome[Self]:
        """Reads what an owner holds that a write can put back, the selected members alone when given, `inactive` adding those its settings disable."""

        def captured() -> Self:
            values = contents(owner, selection, owned=owned, inactive=inactive)
            return cls(struct=rna_definition(owner).identifier, values={path: snapshot_value(value) for path, value in values.items()})

        return bpy_call(owner, captured)

    # --- [APPLICATION]

    def apply(self, owner: RnaOwner, /, *, scope: ExitStack | None = None) -> WriteReport:
        """Writes the values to an owner of the same type. A scope puts every value back when it closes, together with what a setting among them reset."""
        return self.fits(owner).map(lambda _: scoped(owner, self.values, scope)).default_with(lambda faults: WriteReport(outcome=Error(faults)))

    def matches(self, owner: RnaOwner, locked: frozenset[str] = frozenset()) -> Outcome[bool]:
        """Whether an owner holds every value, those beneath locked paths left out."""
        return self.fits(owner).map(lambda _: not differing(owner, self._free(locked)))

    def projected(self, owner: RnaOwner, current: "Snapshot", locked: frozenset[str] = frozenset()) -> Outcome[tuple["Snapshot", "Snapshot"]]:
        """Returns the values outside locked paths, and what an owner that holds `current` holds once they are written. A collection among them replaces the one there."""

        def split() -> tuple[Snapshot, Snapshot]:
            free = self._free(locked)
            replaced = tuple(path for path in free if Descriptor.resolve(owner, path, bpy.types.CollectionProperty).is_ok())
            left = {path: value for path, value in current.values.items() if not any(beneath(path, root) for root in replaced)}
            return Snapshot(struct=self.struct, values=free), Snapshot(struct=self.struct, values=left | free)

        return accumulated(held.fits(owner) for held in (self, current)).map(lambda _: split())

    def fits(self, owner: RnaOwner, /) -> Outcome[None]:
        """Whether an owner is of the struct type the values are from, a fault naming both otherwise."""
        identifier = rna_definition(owner).identifier
        return Ok(None) if self.struct == identifier else Error(Fault.of(Reason.OUTSIDE, owner, self.struct, member=identifier))

    def _free(self, locked: frozenset[str], /) -> dict[str, Value]:
        return {path: value for path, value in self.values.items() if not any(beneath(path, root) for root in locked)}

    # --- [TEXT]

    @staticmethod
    def parsed(subject: object, text: str) -> Outcome["Snapshot"]:
        """Returns the snapshot JSON text holds, unreadable fault over subject for text no snapshot wrote."""
        return catch(_DECODER.decode, exception=msgspec.DecodeError)(text).map_error(partial(Fault.of, Reason.UNREADABLE, subject))

    @property
    def text(self) -> str:
        """JSON text of the snapshot in deterministic key order, the form a clipboard or text block holds."""
        return msgspec.json.encode(self, order="deterministic").decode()

    def copied(self, manager: bpy.types.WindowManager) -> None:
        """Copies snapshot to the system clipboard as JSON."""
        manager.clipboard = self.text

    @staticmethod
    def pasted(manager: bpy.types.WindowManager, owners: tuple[BpyStruct, ...]) -> Outcome[tuple[WriteReport, ...]]:
        """Applies the clipboard snapshot to each owner of its struct, to the members that owner holds now."""
        subject = f"{manager!r}.clipboard"

        def paste(clip: Snapshot) -> Outcome[tuple[WriteReport, ...]]:
            def apply(owner: BpyStruct) -> Outcome[WriteReport]:
                shared = Snapshot.capture(owner).map(lambda held: Snapshot(struct=clip.struct, values={path: value for path, value in clip.values.items() if path in held.values}))
                return shared.map(lambda values: values.apply(owner)).bind(lambda report: report.outcome.map(lambda _: report))

            kinds = {owner: rna_definition(owner).identifier for owner in owners}
            if clip.struct not in kinds.values():
                return Error(Fault.of(Reason.OUTSIDE, subject, clip.struct, member=", ".join(dict.fromkeys(kinds.values()))))
            return accumulated(apply(owner) for owner, kind in kinds.items() if kind == clip.struct)

        return Snapshot.parsed(subject, manager.clipboard).bind(paste)


# --- [VALUES] ---------------------------------------------------------------------------

_DECODER: Final = msgspec.json.Decoder(Snapshot)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Snapshot"]
