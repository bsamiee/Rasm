"""The native library that draws visual effects on this machine."""

from collections.abc import Iterable, Mapping
import ctypes
from functools import cached_property, partial
from itertools import chain
from pathlib import Path
from typing import ClassVar, Self

from expression import Error, Ok
import msgspec
import numpy

from rasm.bindings.library import Handle, NativeLibrary, Progress
from rasm.bindings.metal import Buffer, Queue, Texture
from rasm.records.faults import accumulated, Fault, keyed, named, Outcome, present, Reason
from rasm.records.iterables import grouped, reachable
from rasm.visual_effects.operations import Catalog, Operation, OperationPlan, Result, Stream, StreamResource

# --- [TYPES] ----------------------------------------------------------------------------


class EffectLibrary(NativeLibrary[Queue], frozen=True, kw_only=True, eq=False, dict=True):
    """An opened library of visual effects. Any thread draws with it, one at a time with the same stream.

    `others` are the libraries it draws for as well, and `shaders` holds those of each of their operations.
    """

    shipped: ClassVar[Path] = Path(__file__).with_name("rasm-graphics")

    others: tuple[NativeLibrary[Queue], ...] = ()
    shaders: Mapping[str, Handle] = {}

    @cached_property
    def catalog(self) -> Catalog:
        """Operations it draws. `Records.read(EffectLibrary.shipped).map(Catalog)` gives them on a machine that can draw none."""
        return Catalog(self.records).joined(*(library.records for library in self.others))

    def joined(self, library: NativeLibrary[Queue], /) -> Outcome[Self]:
        """Returns the library drawing the operations of another on its queue as well, as those of a `SolverLibrary` that make sprites of its particles."""
        source, planned = library.files[-1], Catalog(library.records).operations

        def drawing(shaders: Handle, /) -> Self:
            functions = {**library.functions, **self.functions}
            return msgspec.structs.replace(self, others=(*self.others, library), functions=functions, shaders={**self.shaders, **dict.fromkeys(planned, shaders)})

        return self.create("graphics_shaders_create", source.name, self.handle, source={"path": bytes(source)}).map(drawing)

    def draw(self, *operations: Operation, pace: Mapping[str, float] | None = None, progress: Progress | None = None) -> Outcome[tuple[Mapping[str, Texture], ...]]:
        """Draws operations in order, with every operation whose results they read before them, and returns once the GPU has finished.

        Args:
            *operations: Operations to draw, which share their scratch memory.
            pace: Share of the GPU and longest command, by the members of `scheduling_pace`.
            progress: Reads how far the call has come and stops it.

        Returns:
            Textures of each operation by the roles of its outputs, or a fault for each unknown name and refused value, before anything runs.
        """
        ordered = reachable(operations, lambda operation: (source.operation for source in operation.sources), postorder=True)
        requested = dict.fromkeys(operations)
        results = dict.fromkeys(source for operation in ordered for source in operation.sources if source.role not in source.operation.targets)
        references = grouped((result.operation, (result.role, number)) for number, result in enumerate(results, 1))
        passed = {operation: dict(entries) for operation, entries in references.items()}
        clashes = (
            Error(Fault.of(Reason.INVALID, f"{result.role} of {result.operation.name}", "It is both read by a later operation and handed back, so give it a target"))
            for result in results
            if result.operation in requested and result.role in result.operation.outputs
        )
        unknown = (named(result.operation.name, result.role, self.catalog.roles(result.operation.name)) for result in results)

        def planned(index: int, operation: Operation, /) -> Outcome[OperationPlan]:
            place = f"{operation.name}[{index}]" if len(ordered) > 1 else operation.name
            return self.catalog.planned(operation, place).bind(partial(self._lowered, operation))

        def drawn(plans: Mapping[Operation, OperationPlan], stated: tuple[ctypes.Structure, ...], /) -> Outcome[tuple[Mapping[str, Texture], ...]]:
            calls = (self.records.structure("graphics_operation") * len(stated))(*stated)
            subject, submission = ", ".join(operation.name for operation in ordered), {"pace": pace or {}, **(progress or Progress()).members}
            ran = self.call("graphics_session_run", subject, self.handle, calls, len(calls), submission=submission)
            resources = {operation: call.resources for operation, call in zip(ordered, calls, strict=True)}
            pictures = ((operation, self._pictures(operation, plans[operation], resources[operation])) for operation in requested)
            return ran.bind(lambda _: keyed(pictures)).map(lambda held: tuple(map(held.__getitem__, operations)))

        def run(plans: Mapping[Operation, OperationPlan], /) -> Outcome[tuple[Mapping[str, Texture], ...]]:
            stated = (self._stated(operation, plan, frozenset(plan.outputs.values() if operation in requested else ()), passed) for operation, plan in plans.items())
            return accumulated(stated).bind(partial(drawn, plans))

        return accumulated(chain(clashes, unknown)).bind(lambda _: keyed((operation, planned(index, operation)) for index, operation in enumerate(ordered))).bind(run)

    # --- [STREAMS]

    def create_stream(self, resources: Iterable[StreamResource] = (), /) -> Outcome[Stream]:
        """Creates an empty stream or restores the resources returned by `stream_resources`."""

        def created(objects: tuple[tuple[StreamResource, Texture | Buffer], ...], /) -> Outcome[Stream]:
            handle, row = self.take("graphics_stream_create"), self.records.structure("graphics_kept")
            if handle is None:
                return Error(Fault.of(Reason.FAILED, "stream", "Memory ran out"))
            rows = (row(object=held.native, bytes=part.values.nbytes if isinstance(held, Buffer) else 0, identity=part.identity, pair=part.pair, role=part.role) for part, held in objects)
            with self.pool():
                self.functions["graphics_stream_kept_write"](handle, (row * len(objects))(*rows), len(objects))
            return Ok(Stream(native=handle))

        def uploaded(part: StreamResource, /) -> Outcome[tuple[StreamResource, Texture | Buffer]]:
            held: Outcome[Texture | Buffer] = self.queue.upload_rows(part.values) if part.values.ndim == 1 else self.queue.upload(part.values, layered=part.layered)
            return held.map(lambda held: (part, held))

        return accumulated(map(uploaded, resources)).bind(created)

    def stream_resources(self, stream: Stream, /) -> Outcome[tuple[StreamResource, ...]]:
        """Copies the textures and buffers retained for the next frame. A fresh stream without initial resources returns an empty tuple."""
        read = self.functions["graphics_stream_kept_read"]
        with self.pool():
            rows = (self.records.structure("graphics_kept") * msgspec.convert(read(stream.native, None, 0), int))()
            read(stream.native, rows, len(rows))

        def copied(row: ctypes.Structure, /) -> Outcome[StreamResource]:
            stated = partial(StreamResource, pair=row.pair, role=row.role, identity=row.identity)
            if row.bytes:
                return Ok(stated(values=self.queue.buffer(row.object, numpy.dtype(numpy.uint8), keeper=stream).read()[: row.bytes]))
            return self.queue.texture(row.object, keeper=stream).map(lambda held: stated(values=held.read(), layered=held.layered))

        return accumulated(map(copied, rows))

    # --- [STEPS]

    def _lowered(self, operation: Operation, plan: OperationPlan, /) -> Outcome[OperationPlan]:
        """Folds uniform controls into the effect, then binds pictures in the order the remaining fields read them."""
        graph = plan.graph
        if graph is None:
            return Ok(plan)
        canvas = plan.record.canvas
        storage = self.records.structure("field_storage")(record=ctypes.addressof(plan.record))
        graph.extent.x, graph.extent.y = canvas.whole.x or operation.size[0], canvas.whole.y or operation.size[1]
        graph.time, graph.shutter = canvas.time, canvas.shutter

        def lowered(room: ctypes.Structure, /) -> Outcome[ctypes.Structure]:
            result = self.read("field_graph_lower", ctypes.byref(graph), ctypes.byref(room))
            if not result.refusal:
                return Ok(result)
            reasons = self.records.listing.interface.cases["field_refusal"]
            reason = next(name for name, value in reasons.items() if value == result.refusal)
            return Error(Fault.of(Reason.INVALID, f"{operation.name}.fields[{result.field}]", (reason, result.reason, result.entry, result.part)))

        def placed(size: ctypes.Structure, /) -> Outcome[OperationPlan]:
            canvas.reach = size.reach
            if not size.bytes:
                return Ok(plan)
            pictures = (self.records.structure("field_picture_slot") * size.pictures)()
            canvas.fields = ctypes.cast((ctypes.c_ubyte * size.bytes)(), ctypes.c_void_p)
            storage.bytes, storage.capacity = canvas.fields, size.bytes
            storage.pictures, storage.picture_capacity = pictures, len(pictures)

            def bound(_: ctypes.Structure, /) -> Outcome[OperationPlan]:
                if not pictures:
                    return Ok(plan)
                first = self.catalog.roles(operation.name)["followed"]
                kept = {role: value for role, value in plan.inputs.items() if role < first}
                supplied = {role - first + 1: value for role, value in plan.inputs.items() if role >= first}
                sources = ((role, present(operation.name, f"followed picture {slot.texture}", supplied.get(slot.texture))) for role, slot in enumerate(pictures, first))
                return keyed(sources).map(lambda inputs: msgspec.structs.replace(plan, inputs=kept | inputs))

            return lowered(storage).bind(bound)

        return lowered(storage).bind(placed)

    def _stated(self, operation: Operation, planned: OperationPlan, outputs: frozenset[int], passed: Mapping[Operation, Mapping[str, int]], /) -> Outcome[ctypes.Structure]:
        """States one operation with a resource for each role, the ones nothing fills left empty and a number for each picture passed on."""
        roles, (columns, rows) = self.catalog.roles(operation.name), operation.size
        handed = {roles[role]: number for role, number in passed.get(operation, {}).items()}
        wanted = outputs | planned.targets.keys() | handed.keys()

        def resource(role: int, /) -> Mapping[str, object]:
            match planned.inputs.get(role):
                case Texture() as texture:
                    return {"object": texture, "version": texture.version}
                case Buffer() as rows:
                    return {"object": rows}
                case Result(operation=producer, role=output):
                    target = producer.targets.get(output)
                    return {"object": target} if target is not None else {"passed": passed[producer][output], "format": producer.format}
                case None if role in handed:
                    return {"passed": handed[role], "format": operation.format}
                case None if role in planned.targets:
                    return {"object": planned.targets[role]}
                case None:
                    return {"format": operation.format} if role in outputs else {}

        values = {
            "planner": self.functions[f"{operation.name}_plan"],
            "record": planned.record,
            "shaders": self.shaders.get(operation.name),
            "request": {"width": columns, "height": rows, "held": _bits(planned.inputs), "wanted": _bits(wanted)},
            "resources": tuple(map(resource, range(max(chain(planned.inputs, wanted), default=-1) + 1))),
            "stream": operation.stream,
        }
        return self.records.record("graphics_operation", values, operation.name)

    def _pictures(self, operation: Operation, planned: OperationPlan, resources: "ctypes._Pointer[ctypes.Structure]", /) -> Outcome[Mapping[str, Texture]]:
        """Reads the textures one operation handed back, those the library made now the caller's."""

        def picture(role: str, number: int, /) -> Outcome[Texture]:
            target = operation.targets.get(role)
            return present(operation.name, role, resources[number].object).bind(self.queue.texture) if target is None else Ok(target)

        return keyed((role, picture(role, number)) for role, number in planned.outputs.items())


# --- [OPERATIONS] -----------------------------------------------------------------------


def _bits(roles: Iterable[int], /) -> int:
    return sum(1 << role for role in roles)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["EffectLibrary"]
