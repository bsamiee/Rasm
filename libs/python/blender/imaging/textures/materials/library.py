"""The native material library of this machine, with the records and planes its operations take."""

from collections.abc import Callable, Iterable, Mapping
import ctypes
from functools import cached_property
from itertools import starmap
from pathlib import Path
from typing import Self
from weakref import WeakKeyDictionary, WeakValueDictionary

from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.hashes import content_hash, ContentHash, file_hash
from rasm.textures.materials.devices import Device, Texture
from rasm.textures.materials.interface import Field, Native
from rasm.textures.materials.listing import Listing, named, SHIPPED, shipped_library

# --- [TYPES] ----------------------------------------------------------------------------


class MaterialLibrary(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """An opened material library, `files` holding the code it forms materials with.

    Threads can form and read different surfaces of one library at a time.
    """

    listing: Listing
    native: Native
    device: Device
    files: tuple[Path, ...]
    handle: "ctypes._Pointer[ctypes.Structure]"
    pictures: "WeakValueDictionary[object, Texture]" = msgspec.field(default_factory=WeakValueDictionary)
    domains: "WeakKeyDictionary[object, Mapping[str, Texture]]" = msgspec.field(default_factory=WeakKeyDictionary)

    @classmethod
    def open(cls, library: Path | None = None, shaders: Iterable[Path] = (), /, *, archives: Path | None = None) -> Outcome[Self]:
        """Opens the library this package holds for the machine, or another.

        Shaders are those beside the library under its name, or others given in their place, each with its
        listing beside it. They run on the Metal device, their compiled pipelines kept in the folder
        `archives` between launches. A library without shaders forms materials on the processor.

        Returns:
            Library, or a fault for a missing or unreadable file, a listing of another build or a machine without Metal.
        """
        path = library or shipped_library(SHIPPED.stem)
        beside = path.with_name(f"{path.stem.removeprefix('lib')}.metallib")
        stated = tuple(shaders)
        sources = stated or (beside,) * beside.is_file()

        def opened(listing: Listing, native: Native, device: Device, /) -> Outcome[Self]:
            source = native.structure("material_shaders")
            records = (source * len(sources))(*(source(path=bytes(file)) for file in sources))
            stored = None if archives is None else bytes(archives)
            made = native.made("material_library", "library_open", path, int(listing.interface.digest, 16), device.handle, records, len(sources), stored)
            return made.map(lambda handle: cls(listing=listing, native=native, device=device, files=(path, *sources), handle=handle))

        def loaded(listing: Listing, /) -> Outcome[Self]:
            if sources:
                return Device.metal().bind(lambda device: Native.load(path, listing.interface, device.pool).bind(lambda native: opened(listing, native, device)))
            return Native.load(path, listing.interface).bind(lambda native: Device.processor(native).bind(lambda device: opened(listing, native, device)))

        return Listing.read(file.with_suffix(".json") for file in stated or (beside,)).bind(loaded)

    @cached_property
    def identity(self) -> Outcome[ContentHash]:
        """Hash of the code materials are formed with."""
        return accumulated(map(file_hash, self.files)).map(lambda files: content_hash(MaterialLibrary, *files))

    # --- [PLANES]

    def picture(self, key: object, read: Callable[[], Outcome["NDArray[numpy.float32]"]], /) -> Outcome[Texture]:
        """Finds the texture of an image, read and uploaded where nothing alive holds one under `key`."""

        def uploaded(plane: "NDArray[numpy.float32]", /) -> Texture:
            return self.pictures.setdefault(key, self.device.uploaded(plane))

        held = self.pictures.get(key)
        return read().map(uploaded) if held is None else Ok(held)

    def uploaded(self, owner: object, planes: "Mapping[str, NDArray[numpy.generic[object]]]", /) -> Mapping[str, Texture]:
        """Uploads the planes of a value once, for as long as that value lives."""
        held = self.domains.get(owner)
        return self.domains.setdefault(owner, {name: self.device.uploaded(plane) for name, plane in planes.items()}) if held is None else held

    # --- [RECORDS]

    def bound(self, values: Mapping[str, object], /) -> Mapping[str, object]:
        """Returns the members of a record with a texture in place of each plane, which its caller holds while the record is in use."""

        def held(value: object, /) -> object:
            match value:
                case numpy.ndarray():
                    return self.device.uploaded(value)
                case Mapping():
                    return self.bound({str(name): member for name, member in value.items()})
                case _:
                    return value

        return {name: held(value) for name, value in values.items()}

    def record(self, kind: str, values: Mapping[str, object], subject: object, /) -> Outcome[ctypes.Structure]:
        """Builds a native record by member, which keeps the records its pointers reach. Text names a case or a property.

        Returns:
            Record, or a fault for each name the subject does not hold and each value a member does not take.
        """
        interface, structure = self.listing.interface, self.native.structure
        members, record = interface.records[kind].members, structure(kind)()

        def stored(member: Field, value: object, /) -> Outcome[object]:
            match value:
                case Texture(address=address):
                    return Ok(address)
                case Mapping() if member.type in interface.records:
                    nested = self.record(member.type, {str(name): held for name, held in value.items()}, member.name)
                    return nested.map(lambda held: ctypes.pointer(held) if member.pointer else held)
                case str() if member.type == "material_property":
                    return self.listing.channel(value).map(lambda channel: channel.property)
                case str() if member.type in interface.cases:
                    return named(interface.cases[member.type], value, member.name)
                case tuple() if (member.pointer or member.count > 1) and member.type in interface.records:
                    rows = accumulated(self.record(member.type, {str(name): held for name, held in row.items()}, member.name) for row in value if isinstance(row, Mapping))
                    return rows.map(lambda held: (structure(member.type) * (len(held) if member.pointer else member.count))(*held))
                case _:
                    return Ok(value)

        def assigned(member: Field, value: object, /) -> Outcome[None]:
            try:
                setattr(record, member.name, value)
            except (TypeError, ValueError, RuntimeError, OverflowError):
                return Error(Fault.of(Reason.OUTSIDE, f"{member.name} of {subject}", value, member=member.type))
            return Ok(None)

        def placed(name: str, value: object, /) -> Outcome[None]:
            return named(members, name, subject).bind(lambda member: stored(member, value).bind(lambda held: assigned(member, held)))

        return accumulated(starmap(placed, values.items())).map(lambda _: record)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MaterialLibrary"]
