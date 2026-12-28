"""The native library that draws visual effects on this machine."""

from collections.abc import Iterable, Iterator, Mapping
import ctypes
from itertools import chain, starmap
from pathlib import Path
from typing import Self, Unpack

from expression import Error, Ok
import msgspec

from rasm.bindings.library import NativeLibrary, Opening, Progress
from rasm.bindings.listing import named
from rasm.bindings.metal import Queue, Texture
from rasm.records.faults import accumulated, Fault, keyed, Outcome, Reason
from rasm.visual_effects.operations import Catalog, Operation, Planned, Result, SHIPPED, Stream

# --- [TYPES] ----------------------------------------------------------------------------


class _Call(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Operations of one call in the order they run, with the native array that states them."""

    planned: Mapping[Operation, Planned]
    native: ctypes.Array[ctypes.Structure]

    @property
    def subject(self) -> str:
        """Names of the operations, as a fault gives them."""
        return ", ".join(operation.name for operation in self.planned)


class EffectLibrary(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """An opened library of visual effects. Any thread draws with it, one at a time with the same stream."""

    native: NativeLibrary[Queue]
    catalog: Catalog

    @classmethod
    def open(cls, queue: Queue, /, *, path: Path = SHIPPED, **options: Unpack[Opening]) -> Outcome[Self]:
        """Opens the library of this package, or that of another path, as `NativeLibrary.open` does."""
        return NativeLibrary[Queue].open(path, queue, **options).map(lambda native: cls(native=native, catalog=Catalog(native.records)))

    def draw(self, *operations: Operation, pace: Mapping[str, float] | None = None, progress: Progress | None = None) -> Outcome[tuple[Mapping[str, Texture], ...]]:
        """Draws operations in order, with every operation whose results they read before them, and returns once the GPU has finished.

        Args:
            *operations: Operations to draw, which share their scratch memory.
            pace: Share of the GPU and longest command, by the members of `scheduling_pace`.
            progress: Reads how far the call has come and stops it.

        Returns:
            Textures of each operation by the roles of its outputs, or a fault for each unknown name and refused value, before anything runs.
        """
        held = progress or Progress()
        submission = {"pace": pace or {}, "cancelled": ctypes.pointer(held.stopped), "share": ctypes.pointer(held.done)}

        def drawn(call: _Call, /) -> Outcome[tuple[Mapping[str, Texture], ...]]:
            ran = self.native.call("graphics_session_run", call.subject, self.native.handle, call.native, len(call.native), submission=submission)
            return ran.bind(lambda _: accumulated(self._pictures(call, operation) for operation in operations))

        return self._stated(operations).bind(drawn)

    def create_stream(self) -> Outcome[Stream]:
        """Creates an empty stream, whose first frame starts anew."""
        handle = self.native.take("graphics_stream_create")
        return Error(Fault.of(Reason.FAILED, "stream", "Memory ran out")) if handle is None else Ok(Stream(native=handle))

    # --- [STEPS]

    def _stated(self, operations: tuple[Operation, ...], /) -> Outcome[_Call]:
        """States each operation once, those that supply others first, with a number for each picture passed on."""
        ordered = tuple(dict.fromkeys(chain.from_iterable(map(_supplied, operations))))
        passed = {result: number for number, result in enumerate(dict.fromkeys(source for operation in ordered for source in operation.sources if source.role not in source.operation.targets), 1)}
        clashes = (
            Fault.of(Reason.INVALID, f"{result.role} of {result.operation.name}", "It is both read by a later operation and handed back, so give it a target")
            for result in passed
            if result.operation in operations and result.role in result.operation.outputs
        )

        def planned(index: int, operation: Operation, /) -> Outcome[Planned]:
            return self.catalog.planned(operation, f"{operation.name}[{index}]" if len(ordered) > 1 else "")

        def stated(rows: tuple[Planned, ...], /) -> Outcome[_Call]:
            held = dict(zip(ordered, rows, strict=True))
            entries = accumulated(self._operation(operation, plan, frozenset(plan.outputs.values() if operation in operations else ()), passed) for operation, plan in held.items())
            return entries.map(lambda entries: _Call(planned=held, native=(self.native.records.types.structure("graphics_operation") * len(entries))(*entries)))

        unknown = (named(self.catalog.roles(result.operation.name), result.role, result.operation.name) for result in passed)
        refused = accumulated(chain(map(Error, clashes), unknown))
        return refused.bind(lambda _: accumulated(starmap(planned, enumerate(ordered)))).bind(stated)

    def _operation(self, operation: Operation, planned: Planned, outputs: frozenset[int], passed: Mapping[Result, int], /) -> Outcome[ctypes.Structure]:
        """States one operation with a resource for each role, the ones nothing fills left empty."""
        roles = self.catalog.roles(operation.name)
        handed = {roles[result.role]: number for result, number in passed.items() if result.operation is operation}
        wanted = outputs | planned.targets.keys() | handed.keys()

        def resource(role: int, /) -> Mapping[str, object]:
            match planned.inputs.get(role):
                case Texture() as texture:
                    return {"object": texture.native, "version": texture.version}
                case Result() as source if (number := passed.get(source)) is not None:
                    return {"passed": number, "format": source.operation.format}
                case Result() as source:
                    return {"object": source.operation.targets[source.role].native}
                case None if role in handed:
                    return {"passed": handed[role], "format": operation.format}
                case None if role in planned.targets:
                    return {"object": planned.targets[role].native}
                case None:
                    return {"format": operation.format} if role in outputs else {}

        columns, rows = operation.size
        values = {
            "planner": self.native.functions[f"{operation.name}_plan"],
            "record": ctypes.addressof(planned.record),
            "request": {"width": columns, "height": rows, "held": _bits(planned.inputs), "wanted": _bits(wanted)},
            "resources": tuple(map(resource, range(max(chain(planned.inputs, wanted), default=-1) + 1))),
            "stream": operation.stream,
        }
        return self.native.records.record("graphics_operation", values, operation.name)

    def _pictures(self, call: _Call, operation: Operation, /) -> Outcome[Mapping[str, Texture]]:
        """Reads the textures one operation handed back, those the library made now the caller's."""
        resources = call.native[tuple(call.planned).index(operation)].resources

        def picture(role: str, number: int, /) -> Outcome[Texture]:
            target = operation.targets.get(role)
            address = resources[number].object
            if target is not None:
                return Ok(target)
            return self.native.queue.texture(address) if address is not None else Error(Fault.of(Reason.ABSENT, operation.name, member=role))

        return keyed((role, picture(role, number)) for role, number in call.planned[operation].outputs.items())


# --- [OPERATIONS] -----------------------------------------------------------------------


def _supplied(operation: Operation, /) -> Iterator[Operation]:
    """Lists the operations one needs, each after those it reads, and the operation last."""
    yield from chain.from_iterable(_supplied(source.operation) for source in operation.sources)
    yield operation


def _bits(roles: Iterable[int], /) -> int:
    return sum(1 << role for role in roles)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["EffectLibrary"]
