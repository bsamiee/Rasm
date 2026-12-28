"""A native library opened from its files: its functions by name, the handles it gives and the faults it answers with."""

from collections.abc import Buffer, Callable, Iterable, Mapping
from contextlib import AbstractContextManager, nullcontext
import ctypes
from enum import StrEnum
from functools import cached_property
from pathlib import Path
import sys
from types import MappingProxyType
from typing import Protocol, Self, TypedDict, Unpack
from weakref import finalize

from expression import Error, Ok
import msgspec

from rasm.bindings.errors import NativeFailure, NativeReason
from rasm.bindings.listing import NativeType
from rasm.bindings.metal import Queue
from rasm.bindings.values import Records
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.hashes import content_hash, ContentHash, file_hash

# --- [TYPES] ----------------------------------------------------------------------------


class Handle(Buffer, Protocol):
    """Pointer to an object of a library, which the library ends once nothing refers to the pointer."""

    @property
    def contents(self) -> ctypes.Structure:
        """Object behind the pointer, opaque where its record states no members."""


class Progress(msgspec.Struct, frozen=True, eq=False):
    """How far one long call has come, read and stopped from any thread while it runs."""

    done: ctypes.c_double = msgspec.field(default_factory=ctypes.c_double)
    stopped: ctypes.c_uint32 = msgspec.field(default_factory=ctypes.c_uint32)

    @property
    def share(self) -> float:
        """Share of the work done, from 0 to 1."""
        return self.done.value

    @property
    def members(self) -> Mapping[str, object]:
        """Where a library reads and writes both, by the names its calls give them."""
        return {"cancelled": ctypes.pointer(self.stopped), "share": ctypes.pointer(self.done)}

    def cancel(self) -> None:
        """Leaves out the rest of the work. The call answers a `CANCELLED` fault once the GPU has let go."""
        self.stopped.value = 1


class Opening(TypedDict, total=False):
    """What a library keeps between calls and from one launch to the next.

    - `archives`: Folder of its own for compiled pipelines, which makes the next start quick. They are compiled each time without one
    - `kept`: Bytes of prepared resources and scratch memory, those used longest ago given up first. 0 for what it usually keeps
    """

    archives: Path | None
    kept: int


class NativeLibrary[Shared: Queue | None](msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """An opened library, which stays loaded while this or a handle it gave lives. Its functions are called by their names in its headers.

    - `files`: Code it computes with, the library first
    - `functions`: Functions it exports
    - `queue`: Queue it runs on with every other library opened there, `None` for one that runs on none
    - `failure`: Reads the error a call left into members of a `NativeFailure`
    - `handle`: What its `_open` function gave, which its other functions take first, `None` for a library without one
    """

    files: tuple[Path, ...]
    records: Records
    functions: Mapping[str, Callable[..., object]]
    queue: Shared
    failure: Callable[[object], Mapping[str, object]]
    handle: Handle | None = None

    @classmethod
    def open(
        cls,
        path: Path,
        queue: Shared,
        /,
        *,
        records: Records | None = None,
        shaders: Iterable[Path] | None = None,
        failure: Callable[[object], Mapping[str, object]] | None = None,
        **options: Unpack[Opening],
    ) -> Outcome[Self]:
        """Opens a library built from the headers its listing measured, with what lies beside it under its name.

        Args:
            path: Folder and name its files share, as `tools/denoiser` for the library `libdenoiser.dylib`, its listing `denoiser.json`, its shaders `denoiser.metallib` and pipelines compiled ahead, `denoiser.mtl4archive`.
            queue: Queue it shares, which also says how much memory all of them may take together.
            records: Records of a listing read already.
            shaders: Compiled shaders in place of those beside it, where its `_open` function takes any.
            failure: Reader of errors other than an `NSError`.
            **options: What it keeps.

        Returns:
            Library, or a fault for a missing or unreadable file, a function it lacks, a listing of another build or a device it cannot run on.
        """

        def present(file: Path, /) -> Outcome[Path]:
            return Ok(file) if file.is_file() else Error(Fault.of(Reason.ABSENT, file.parent, "This installation reads the listing and computes nothing", member=file.name))

        def loaded(records: Records, files: tuple[Path, ...], /) -> Outcome[Self]:
            try:
                functions = _bound(ctypes.CDLL(str(files[0].resolve())), records)
            except OSError as error:
                return Error(Fault.of(Reason.UNREADABLE, files[0], error))
            except (AttributeError, KeyError, ValueError) as error:
                return Error(Fault.of(Reason.FAILED, files[0], error))
            if not functions:
                return Error(Fault.of(Reason.INVALID, files[0], "It was built from other declarations than the listing it is opened with"))
            reader = failure or ((lambda _: {}) if queue is None else queue.failure)
            return Ok(cls(files=files, records=records, functions=MappingProxyType(functions), queue=queue, failure=reader))

        def opened(records: Records, /) -> Outcome[Self]:
            functions = records.listing.interface.functions
            entry = next((name for name in functions if name.endswith("_open")), None)
            taken = frozenset() if entry is None else frozenset(argument.name for argument in functions[entry].parameters)
            sources = (path.with_suffix(".metallib"),) * ("shaders" in taken) if shaders is None else tuple(shaders)
            archives, compiled = options.get("archives"), path.with_suffix(".mtl4archive")
            opening = {
                "archives": None if archives is None else bytes(archives),
                "shipped": bytes(compiled) if compiled.is_file() else None,
                "kept": options.get("kept", 0),
                "memory": {"room": None if queue is None else queue.room},
            }
            stated = {"interface_digest": int(records.listing.interface.digest, 16), "queue": queue, "shaders": [{"path": bytes(file)} for file in sources], "count": len(sources), "opening": opening}
            library = accumulated(map(present, (_file(path), *sources))).bind(lambda files: loaded(records, files))
            if entry is None:
                return library
            given = {name: value for name, value in stated.items() if name in taken}
            return library.bind(lambda library: library.create(entry, path.name, **given).map(lambda handle: msgspec.structs.replace(library, handle=handle)))

        return (Records.read(path) if records is None else Ok(records)).bind(opened)

    @cached_property
    def identity(self) -> Outcome[ContentHash]:
        """Hash of the code the library computes with."""
        return accumulated(map(file_hash, self.files)).map(lambda files: content_hash(NativeLibrary, *files))

    @property
    def pool(self) -> Callable[[], AbstractContextManager[object]]:
        """Scope of each call, which drains what it leaves to the object runtime of its host."""
        return nullcontext if self.queue is None else self.queue.pool

    def call(self, name: str, subject: object, /, *arguments: object, **given: object) -> Outcome[None]:
        """Calls a function that answers with a status, whose last argument is added here where it is an error.

        Args:
            name: Function by its name in the headers.
            subject: What a fault speaks of.
            *arguments: First arguments in their order, as the object it acts on.
            **given: The others by name from plain values, as `Records.arguments` takes them.

        Returns:
            Nothing, or a fault for each value it does not take, before it is called, and for what it answers.
        """
        return self.records.arguments(name, given, first=len(arguments)).bind(lambda values: self._called(name, subject, *arguments, *values))

    def create(self, name: str, subject: object, /, *arguments: object, **given: object) -> Outcome[Handle]:
        """Calls a function as `call` does that ends in a new object, before its error, released once nothing refers to the handle."""
        *_, kind = (argument.type for argument in self.records.listing.interface.functions[name].parameters if argument.name != "error")
        handle: Handle = ctypes.POINTER(self.records.types.structure(kind))()
        values = self.records.arguments(name, given, first=len(arguments))
        return values.bind(lambda values: self._called(name, subject, *arguments, *values, ctypes.byref(handle))).map(lambda _: self.own(kind, handle))

    def take(self, name: str, /, *arguments: object) -> Handle | None:
        """Calls a function that returns an object the caller owns, released as those of `create`, or `None` where it has none to give."""
        kind = self.records.listing.interface.functions[name].result.type
        with self.pool():
            answer = self.functions[name](*arguments)
        handle = ctypes.POINTER(self.records.types.structure(kind)).from_buffer_copy(answer) if isinstance(answer, Buffer) else None
        return self.own(kind, handle) if handle else None

    def read(self, name: str, /, *arguments: object) -> ctypes.Structure:
        """Calls a function that answers with a record, or with where one lies for as long as the object it belongs to lives."""
        result = self.records.listing.interface.functions[name].result
        kind = self.records.types.structure(result.type)
        with self.pool():
            answer = self.functions[name](*arguments)
        if not isinstance(answer, Buffer):
            raise TypeError(name)
        return ctypes.POINTER(kind).from_buffer_copy(answer).contents if result.pointer else kind.from_buffer_copy(answer)

    def own(self, kind: str, handle: Handle, /) -> Handle:
        """Releases an object a function gave once nothing refers to its handle, as `create` and `take` do."""
        finalize(handle, _released, self.pool, self._release(kind), ctypes.POINTER(self.records.types.structure(kind)).from_buffer_copy(handle))
        return handle

    def _called(self, name: str, subject: object, /, *arguments: object) -> Outcome[None]:
        signature = self.records.listing.interface.functions[name]
        last, described = signature.parameters[-1], self.functions.get(f"{signature.result.type}_describe")
        error = self.records.types.native(NativeType(type=last.type, pointer=last.pointer - 1))() if last.name == "error" else None
        cases = self.records.listing.interface.cases[signature.result.type]
        with self.pool():
            answer = self.functions[name](*arguments, *(() if error is None else (ctypes.byref(error),)))
            if answer == cases["done"]:
                return Ok(None)
            status = next((case for case, code in cases.items() if code == answer), str(answer))
            message = f"It answered {status.replace('_', ' ')}" if described is None else msgspec.convert(described(answer), bytes).decode()
            stated = {"function": name, "status": status, "message": message, **(self.failure(error) if error else {})}
            failure = msgspec.convert(stated, NativeFailure, strict=False)
            if error and (release := self._release(last.type)) is not None:
                release(error)
        reasons: Mapping[str, StrEnum] = {**Reason.__members__, **NativeReason.__members__}
        return Error(Fault.of(reasons.get(failure.status.upper(), Reason.FAILED), subject, failure, member=failure.control))

    def _release(self, kind: str, /) -> Callable[..., object] | None:
        """Finds the function that ends an object, as `simulation_fluid_destroy` a `simulation_fluid` and `graphics_session_close` a `graphics_session`."""
        names = (name for name in self.functions if name.endswith(("_destroy", "_close")) and kind.endswith(name.rpartition("_")[0]))
        return next(map(self.functions.__getitem__, sorted(names, key=len, reverse=True)), None)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _file(path: Path, /) -> Path:
    """Spells the file of a library as the platform does."""
    return path.with_name({"darwin": "lib{}.dylib", "win32": "{}.dll"}.get(sys.platform, "lib{}.so").format(path.name))


def _bound(image: ctypes.CDLL, records: Records, /) -> dict[str, Callable[..., object]]:
    """Finds the functions of a library, none where it was built from other declarations."""
    interface = records.listing.interface
    functions = {name: records.types.function(signature)((name, image)) for name, signature in interface.functions.items()}
    verify = next((functions[name] for name in functions if name.endswith("_interface_verify")), None)
    return functions if verify is not None and verify(int(interface.digest, 16)) == 0 else {}


def _released(pool: Callable[[], AbstractContextManager[object]], release: Callable[..., object] | None, handle: Handle, /) -> None:
    if release is not None:
        with pool():
            release(handle)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Handle", "NativeLibrary", "Opening", "Progress"]
