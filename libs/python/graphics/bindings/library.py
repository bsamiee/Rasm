"""A loaded native library: its functions by name, the handles it gives and the faults it answers with."""

from collections.abc import Buffer, Callable, Iterable, Mapping
from contextlib import AbstractContextManager, nullcontext
import ctypes
from enum import StrEnum
from functools import cached_property
from pathlib import Path
import sys
from types import MappingProxyType
from typing import Protocol, Self
from weakref import finalize

from expression import Error, Ok
import msgspec

from rasm.bindings.errors import NativeFailure, NativeReason
from rasm.bindings.listing import NativeType, Signature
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

    def cancel(self) -> None:
        """Leaves out the rest of the work. The call answers a `CANCELLED` fault once the GPU has let go."""
        self.stopped.value = 1


class NativeLibrary(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Functions of a loaded library, which stays loaded while this or a handle it gave lives.

    - `files`: Code it computes with, the library first
    - `failure`: Reads the error a call left, from the function, the name of its status and the pointer it filled. The status it gives decides the reason of the fault
    - `pool`: Drains what a call leaves to the object runtime of its host
    """

    files: tuple[Path, ...]
    records: Records
    signatures: Mapping[str, Signature]
    functions: Mapping[str, Callable[..., object]]
    failure: Callable[[str, str, object], NativeFailure]
    pool: Callable[[], AbstractContextManager[object]] = nullcontext

    @classmethod
    def load(
        cls, path: Path, records: Records, failure: Callable[[str, str, object], NativeFailure], /, *, files: Iterable[Path] = (), pool: Callable[[], AbstractContextManager[object]] = nullcontext
    ) -> Outcome[Self]:
        """Loads a library built from the headers its listing measured, whether it exports its functions or hands out a table of them.

        Args:
            path: Library file.
            records: Records of its listing.
            failure: Reader of the errors its calls leave.
            files: Other files it computes with, as a shader library.
            pool: Scope of each call.

        Returns:
            Library, or a fault for a missing or unreadable file, a function it lacks or a listing of another build.
        """
        interface, types = records.listing.interface, records.types
        digest = int(interface.digest, 16)

        def present(file: Path, /) -> Outcome[Path]:
            return Ok(file) if file.is_file() else Error(Fault.of(Reason.ABSENT, file.parent, "This installation reads the listing and computes nothing", member=file.name))

        def exported(image: ctypes.CDLL, name: str, signature: Signature, /) -> Callable[..., object]:
            function = image[name]
            function.argtypes = tuple(map(types.native, signature.parameters))
            function.restype = None if signature.result == NativeType(type="void", pointer=0) else types.native(signature.result)
            return function

        def bound(image: ctypes.CDLL, /) -> tuple[Mapping[str, Signature], Mapping[str, Callable[..., object]]]:
            if interface.functions:
                functions = {name: exported(image, name, signature) for name, signature in interface.functions.items()}
                verify = next(name for name in functions if name.endswith("_interface_verify"))
                return interface.functions, functions if functions[verify](digest) == 0 else {}
            table, signatures = next((name, record.functions) for name, record in interface.records.items() if record.functions)
            resolved = ctypes.CFUNCTYPE(ctypes.POINTER(types.structure(table)), ctypes.c_uint64)((f"{table}_resolve", image))(digest)
            return signatures, {name: getattr(resolved.contents, name) for name in signatures} if resolved else {}

        def opened(files: tuple[Path, ...], /) -> Outcome[Self]:
            try:
                signatures, functions = bound(ctypes.CDLL(str(path.resolve())))
            except OSError as error:
                return Error(Fault.of(Reason.UNREADABLE, path, error))
            except (AttributeError, KeyError, ValueError) as error:
                return Error(Fault.of(Reason.FAILED, path, error))
            return Ok(cls(files=files, records=records, signatures=signatures, functions=MappingProxyType(functions), failure=failure, pool=pool))

        refused = "It was built from other declarations than the listing it is opened with"
        return accumulated(map(present, (path, *files))).bind(opened).filter_with(lambda library: bool(library.functions), lambda _: Fault.of(Reason.INVALID, path, refused))

    @cached_property
    def identity(self) -> Outcome[ContentHash]:
        """Hash of the code the library computes with."""
        return accumulated(map(file_hash, self.files)).map(lambda files: content_hash(NativeLibrary, *files))

    def call(self, name: str, subject: object, /, *arguments: object) -> Outcome[None]:
        """Calls a function that answers with a status, whose last argument, the error, is added here."""
        signature = self.signatures[name]
        *_, last = signature.parameters
        error = self.records.types.native(NativeType(type=last.type, pointer=last.pointer - 1))()
        cases = self.records.listing.interface.cases[signature.result.type]
        with self.pool():
            answer = self.functions[name](*arguments, ctypes.byref(error))
            if answer == cases["done"]:
                return Ok(None)
            status = next((case for case, code in cases.items() if code == answer), str(answer))
            failure = self.failure(name, status, error)
            if error and (release := self._release(last.type)) is not None:
                release(error)
        reasons: Mapping[str, StrEnum] = {**Reason.__members__, **NativeReason.__members__}
        return Error(Fault.of(reasons.get(failure.status.upper(), Reason.FAILED), subject, failure, member=failure.control))

    def create(self, name: str, subject: object, /, *arguments: object) -> Outcome[Handle]:
        """Calls a function that gives a new object before its error, released once nothing refers to the handle."""
        kind = self.signatures[name].parameters[-2].type
        handle: Handle = ctypes.POINTER(self.records.types.structure(kind))()
        return self.call(name, subject, *arguments, ctypes.byref(handle)).map(lambda _: self._owned(kind, handle))

    def take(self, name: str, /, *arguments: object) -> Handle | None:
        """Calls a function that returns an object the caller owns, released as those of `create`, or `None` where it has none to give."""
        kind = self.signatures[name].result.type
        with self.pool():
            answer = self.functions[name](*arguments)
        handle = ctypes.POINTER(self.records.types.structure(kind)).from_buffer_copy(answer) if isinstance(answer, Buffer) else None
        return self._owned(kind, handle) if handle else None

    def read(self, name: str, /, *arguments: object) -> ctypes.Structure:
        """Calls a function that answers with a record, or with where one lies for as long as the object it belongs to lives."""
        result = self.signatures[name].result
        kind = self.records.types.structure(result.type)
        with self.pool():
            answer = self.functions[name](*arguments)
        if not isinstance(answer, Buffer):
            raise TypeError(name)
        return ctypes.POINTER(kind).from_buffer_copy(answer).contents if result.pointer else kind.from_buffer_copy(answer)

    def address(self, name: str, /) -> int | None:
        """Returns where a function lies, for a library that calls it."""
        function = self.functions[name]
        return ctypes.c_void_p.from_buffer_copy(function).value if isinstance(function, Buffer) else None

    def _owned(self, kind: str, handle: Handle, /) -> Handle:
        finalize(handle, _released, self.pool, self._release(kind), ctypes.POINTER(self.records.types.structure(kind)).from_buffer_copy(handle))
        return handle

    def _release(self, kind: str, /) -> Callable[..., object] | None:
        """Finds the function that ends an object, as `simulation_fluid_destroy` a `simulation_fluid` and `library_destroy` of a table a `material_library`."""
        names = (name for name in self.functions if name.endswith(("_destroy", "_close")) and kind.endswith(name.rpartition("_")[0]))
        return next(map(self.functions.__getitem__, sorted(names, key=len, reverse=True)), None)


# --- [OPERATIONS] -----------------------------------------------------------------------


def library_file(folder: Path, name: str, /) -> Path:
    """Returns where a library of this name lies in a folder, as the platform spells its file."""
    return folder / {"darwin": "lib{}.dylib", "win32": "{}.dll"}.get(sys.platform, "lib{}.so").format(name)


def _released(pool: Callable[[], AbstractContextManager[object]], release: Callable[..., object] | None, handle: Handle, /) -> None:
    if release is not None:
        with pool():
            release(handle)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Handle", "NativeLibrary", "Progress", "library_file"]
