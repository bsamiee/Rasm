"""A native library opened from its files: its functions by name, the handles it gives and the faults it answers with."""

from collections.abc import Buffer, Callable, Iterable, Mapping
from contextlib import AbstractContextManager, nullcontext
import ctypes
from enum import StrEnum
from functools import cached_property
from pathlib import Path
import sys
from types import MappingProxyType
from typing import ClassVar, Protocol, Self
from weakref import finalize

from expression import Error, Ok
import msgspec

from rasm.bindings.errors import NativeFailure, NativeReason
from rasm.bindings.listing import installed, NativeType, Signature
from rasm.bindings.metal import Queue, Texture
from rasm.bindings.values import Records
from rasm.records.faults import accumulated, Fault, named, Outcome, Reason
from rasm.records.hashes import content_hash, ContentHash, file_hash

# --- [TYPES] ----------------------------------------------------------------------------


class Handle(Buffer, Protocol):
    """Pointer to an object of a library, which the library ends once nothing refers to the pointer."""

    @property
    def contents(self) -> ctypes.Structure:
        """Object behind the pointer, opaque where its record states no members."""


class Progress(msgspec.Struct, frozen=True, eq=False):
    """How far one long call came, read as `done.value` from 0 to 1 once it has returned, and the request that stops it."""

    done: ctypes.c_double = msgspec.field(default_factory=ctypes.c_double)
    stopped: ctypes.c_uint32 = msgspec.field(default_factory=ctypes.c_uint32)

    @property
    def members(self) -> Mapping[str, object]:
        """Where a library reads and writes both, by the names its calls give them."""
        return {"cancelled": ctypes.pointer(self.stopped), "share": ctypes.pointer(self.done)}

    def cancel(self) -> None:
        """Leaves out the rest of the work. The call answers a `CANCELLED` fault once the GPU has let go."""
        self.stopped.value = 1


class NativeLibrary[Shared: Queue | None](msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """An opened library, which stays loaded while this or a handle it gave lives. Its functions are called by their names in its headers.

    A package that ships one derives a class from this, states where its files lie as `shipped` and adds the operations a caller asks for.

    - `files`: Code it computes with, the library first
    - `functions`: Functions it exports
    - `queue`: Queue it runs on with every other library opened there, `None` for one that runs on none
    - `handle`: What its `_open` function gave, which its other functions take first, `None` for a library without one
    """

    shipped: ClassVar[Path]

    files: tuple[Path, ...]
    records: Records
    functions: "Mapping[str, ctypes._CFunctionType]"
    queue: Shared
    handle: Handle | None = None

    @classmethod
    def open(cls, queue: Shared, /, *, path: Path | None = None, records: Records | None = None, shaders: Iterable[Path] | None = None, archives: Path | None = None, kept: int = 0) -> Outcome[Self]:
        """Opens a library built from the headers its listing measured, with what lies beside it under its name.

        Args:
            queue: Queue it shares, which also says how much memory all of them may take together.
            path: Folder and name its files share, the `shipped` ones of a package if left out. `tools/denoiser` stands for the library `libdenoiser.dylib`, its listing `denoiser.json`, its shaders `denoiser.metallib` and pipelines compiled ahead, `denoiser.mtl4archive`.
            records: Records of a listing read already.
            shaders: Compiled shaders in place of those beside it, where its `_open` function takes any.
            archives: Folder for pipelines missing from the shipped archive. Without one, the library compiles those pipelines on each start.
            kept: Bytes of prepared resources and scratch memory held between calls, those used longest ago given up first. 0 for what it usually keeps.

        Returns:
            Library, or a fault for a missing or unreadable file, a function it lacks, a listing of another build or a device it cannot run on.
        """
        base = installed(cls.shipped.with_suffix(".json")).with_suffix("") if path is None else path

        def opened(records: Records, /) -> Outcome[Self]:
            interface = records.listing.interface
            openers = (name for name, signature in interface.functions.items() if name.endswith("_open") and signature.output.type == name.removesuffix("_open"))
            entry = max(openers, key=lambda name: any(parameter.name == "queue" for parameter in interface.functions[name].parameters), default=None)
            taken = {} if entry is None else {argument.name: argument.type for argument in interface.functions[entry].parameters}
            sources = (base.with_name(f"{base.name}.metallib"),) * ("shaders" in taken) if shaders is None else tuple(shaders)
            files = (library_file(base), *sources)
            opening = {"archives": None if archives is None else bytes(archives), "kept": kept, "memory": {"room": queue.room if isinstance(queue, Queue) else None}}
            paired = "shaders" in taken and "shaders" in interface.records[taken["shaders"]].members
            libraries = ({"path": bytes(file)} for file in sources)
            stated = {"queue": queue, "shaders": [{"shaders": library} if paired else library for library in libraries], "count": len(sources), "opening": opening}
            absent = (Fault.of(Reason.ABSENT, file.parent, "This installation reads the listing and computes nothing", member=file.name) for file in files if not file.is_file())
            library = accumulated(map(Error, absent)).bind(lambda _: _functions(files[0], records)).map(lambda held: cls(files=files, records=records, functions=held, queue=queue))
            if entry is None:
                return library
            given = {name: value for name, value in stated.items() if name in taken}
            return library.bind(lambda library: library.create(entry, base.name, **given).map(lambda handle: msgspec.structs.replace(library, handle=handle)))

        return (Records.read(base) if records is None else Ok(records)).bind(opened)

    @property
    def base(self) -> Path:
        """Folder and shared name of the library's files."""
        return library_base(self.files[0])

    @cached_property
    def identity(self) -> Outcome[ContentHash]:
        """Hash of the code the library computes with."""
        return accumulated(map(file_hash, self.files)).map(lambda files: content_hash(NativeLibrary, *files))

    @property
    def pool(self) -> Callable[[], AbstractContextManager[object]]:
        """Scope of each call, which drains what it leaves to the object runtime of its host."""
        return self.queue.pool if isinstance(self.queue, Queue) else nullcontext

    # --- [CALLS]

    def failure(self, error: object, /) -> Mapping[str, object]:
        """Reads the error a call left into members of a `NativeFailure`, an `NSError` unless a library with an error of its own reads that here."""
        return self.queue.failure(error) if isinstance(self.queue, Queue) else {}

    def texture(self: "NativeLibrary[Queue]", address: int, /, *, keeper: object | None = None) -> Outcome[Texture]:
        """Reads a texture offered by the library together with its sparse backing, if any."""
        placement = self.functions.get("scheduling_placement_heap")
        return self.queue.texture(address, keeper=keeper, pages=None if placement is None else msgspec.convert(placement(address), int | None))

    def call(self, name: str, subject: object, /, *arguments: object, **given: object) -> Outcome[None]:
        """Calls a function that answers with a status, whose last argument is added here where it is an error.

        Args:
            name: Function by its name in the headers.
            subject: What a fault speaks of.
            *arguments: First arguments in their order, as the object it acts on.
            **given: The others by name from plain values, as `Records.arguments` takes them. An instance of `Records.structure(name)` is filled in place.

        Returns:
            Nothing, or a fault for each value it does not take, before it is called, and for what it answers.
        """

        def called(values: tuple[object, ...], /) -> Outcome[None]:
            signature = self.records.listing.interface.functions[name]
            last, described = signature.parameters[-1], self.functions.get(f"{signature.result.type}_describe")
            cases = self.records.listing.interface.cases[signature.result.type]
            error = self.records.ctype(NativeType(type=last.type, pointer=last.pointer - 1))() if last.name == "error" else None
            with self.pool():
                answer = self.functions[name](*arguments, *values, *(() if error is None else (ctypes.byref(error),)))
                if answer == cases["done"]:
                    return Ok(None)
                status = next((case for case, code in cases.items() if code == answer), str(answer))
                present = bool(error)
                try:
                    details = self.failure(error) if present else {}
                finally:
                    if present and last.type != "void" and (release := self.functions.get(f"{last.type}_destroy")) is not None:
                        release(error)
                message = f"It answered {status.replace('_', ' ')}" if described is None else msgspec.convert(described(answer), bytes).decode()
                stated = {"function": name, "status": status, "message": message, **details}
            failure = msgspec.convert(stated, NativeFailure, strict=False)
            reasons: Mapping[str, StrEnum] = {**Reason.__members__, **NativeReason.__members__}
            reason = Reason.INVALID if failure.refusal is not None else reasons.get(failure.status.upper(), Reason.FAILED)
            return Error(Fault.of(reason, subject, failure, member=failure.control))

        return self.records.arguments(name, given, first=len(arguments)).bind(called)

    def create(self, name: str, subject: object, /, *arguments: object, **given: object) -> Outcome[Handle]:
        """Calls a function as `call` does that ends in a new object, before its error, released once nothing refers to the handle."""

        def created(signature: Signature, /) -> Outcome[Handle]:
            output = signature.output
            handle: Handle = ctypes.POINTER(self.records.structure(output.type))()
            return self.call(name, subject, *arguments, **{**given, output.name: handle}).map(lambda _: self.own(output.type, handle))

        return named(subject, name, self.records.listing.interface.functions).bind(created)

    def take(self, name: str, /, *arguments: object) -> Handle | None:
        """Calls a function that returns an object the caller owns, released as those of `create`, or `None` where it has none to give."""
        kind = self.records.listing.interface.functions[name].result.type
        with self.pool():
            answer = self.functions[name](*arguments)
        return self.own(kind, answer) if isinstance(answer, ctypes.POINTER(self.records.structure(kind))) and ctypes.c_void_p.from_buffer(answer).value is not None else None

    def read(self, name: str, /, *arguments: object) -> ctypes.Structure:
        """Calls a function that answers with a record, or with where one lies for as long as the object it belongs to lives."""
        result = self.records.listing.interface.functions[name].result
        kind = self.records.structure(result.type)
        with self.pool():
            answer = self.functions[name](*arguments)
        if isinstance(answer, kind):
            return answer
        if isinstance(answer, ctypes.POINTER(kind)):
            return answer.contents
        raise TypeError(name)

    # --- [CLEANUP]

    def own(self, kind: str, handle: Handle, /) -> Handle:
        """Releases an object a function gave once nothing refers to its handle, as `create` and `take` do."""
        if (release := self.functions.get(f"{kind}_destroy")) is not None:
            finalize(handle, self._released, release, ctypes.POINTER(self.records.structure(kind)).from_buffer_copy(handle))
        return handle

    def _released(self, release: Callable[[Buffer], object], handle: Handle, /) -> None:
        with self.pool():
            release(handle)


# --- [OPERATIONS] -----------------------------------------------------------------------


def library_file(base: Path, /, *, system: str = sys.platform) -> Path:
    """Returns the shared library file beside a base path for the platform."""
    return base.with_name({"darwin": "lib{}.dylib", "win32": "{}.dll"}.get(system, "lib{}.so").format(base.name))


def library_base(path: Path, /) -> Path:
    """Returns the shared base path a library, listing or shader file stands for."""
    if path.suffix in {".so", ".dylib"}:
        return path.with_name(path.stem.removeprefix("lib"))
    return path.with_suffix("") if path.suffix in {".dll", ".json", ".metallib"} else path


def _functions(file: Path, records: Records, /) -> "Outcome[Mapping[str, ctypes._CFunctionType]]":
    """Loads a library and finds its functions by name, once it answers that it was built from the declarations of its listing."""
    interface = records.listing.interface
    signatures = interface.functions
    verify = next((name for name in signatures if name.endswith("_interface_verify")), None)
    try:
        image = ctypes.CDLL(str(file.resolve()))
        if verify is None or records.function(signatures[verify])((verify, image))(int(interface.digest or "0", 16)) != interface.cases[signatures[verify].result.type]["done"]:
            return Error(Fault.of(Reason.INVALID, file, "It was built from other declarations than the listing it is opened with"))
        return Ok(MappingProxyType({name: records.function(signature)((name, image)) for name, signature in signatures.items()}))
    except (OSError, AttributeError) as error:
        return Error(Fault.of(Reason.UNREADABLE, file, error))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Handle", "NativeLibrary", "Progress", "library_base", "library_file"]
