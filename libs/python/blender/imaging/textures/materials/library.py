"""A native shader library that bakes and samples material graphs."""

from collections.abc import Callable, Iterable, Mapping
import ctypes
from functools import cache, partial, reduce
from os import _exit, EX_SOFTWARE
from pathlib import Path
import sys
from types import MappingProxyType
from typing import Final, Self
from weakref import finalize

from expression import Error, Ok
import Metal
import msgspec
import numpy
from numpy.typing import NDArray
import objc

from rasm.records.faults import Fault, Outcome, Reason
from rasm.textures.materials.graphs import Domain, Environment, Material
from rasm.textures.materials.listing import Channel, Field, Interface, Listing, Plane, Varying
from rasm.textures.materials.maps import MaterialMaps

# --- [VALUES] ---------------------------------------------------------------------------

_FORMATS: Final[Mapping[tuple[str, int], int]] = MappingProxyType({
    ("f", 1): Metal.MTLPixelFormatR32Float,
    ("f", 2): Metal.MTLPixelFormatRG32Float,
    ("f", 4): Metal.MTLPixelFormatRGBA32Float,
    ("u", 1): Metal.MTLPixelFormatR32Uint,
})

# --- [TYPES] ----------------------------------------------------------------------------


class MaterialLibrary(msgspec.Struct, frozen=True, kw_only=True, eq=False, weakref=True):
    """An opened shader library with pipelines compiled on first use."""

    listing: Listing
    _device: objc.objc_object
    _native: ctypes.CDLL
    _handle: ctypes.c_void_p
    _records: Mapping[str, type[ctypes.Structure]]

    @classmethod
    def open(cls, library: Path, shaders: Iterable[Path], /, *, archive: Path | None = None) -> Outcome[Self]:
        """Opens a native library over compiled shaders with their listings beside them, keeping compiled pipelines in `archive` between launches.

        Returns:
            Library, or a fault for an unreadable file, a listing built from another interface or a host the shaders refuse.
        """
        paths = tuple(shaders)

        def opened(listing: Listing, native: ctypes.CDLL, records: Mapping[str, type[ctypes.Structure]], /) -> Outcome[Self]:
            device, handle = Metal.MTLCreateSystemDefaultDevice(), ctypes.c_void_p()
            held = cls(listing=listing, _device=device, _native=native, _handle=handle, _records=records)
            sources = (records["material_shaders"] * len(paths))(*(held._record("material_shaders", {"path": bytes(path)}) for path in paths))
            digest = ctypes.c_uint64(int(listing.interface.digest, 16))
            stored = None if archive is None else bytes(archive)
            address = ctypes.c_void_p(objc.pyobjc_id(device))
            answer = held._called("material_library_open", library, digest, address, sources, ctypes.c_size_t(len(paths)), stored, ctypes.byref(handle))
            finalize(held, native.material_library_destroy, handle)
            return answer.map(lambda _: held)

        def loaded(listing: Listing, /) -> Outcome[Self]:
            try:
                native = ctypes.CDLL(str(library))
            except OSError as error:
                return Error(Fault.of(Reason.UNREADABLE, library, error))
            native.material_error_message_read.restype = ctypes.c_char_p
            native.material_library_stages_read.restype = ctypes.c_size_t
            return _structures(listing.interface).bind(partial(opened, listing, native))

        return Listing.read(path.with_suffix(".json") for path in paths).bind(loaded)

    def bake(
        self, material: Material, domain: Domain, /, *, environment: Environment | None = None, channels: Iterable[str] = (), formed: Material | None = None, pace: Mapping[str, float] = MappingProxyType({})
    ) -> Outcome[MaterialMaps]:
        """Evaluates a material on a top-first raster in short commands that leave the screen responsive.

        `channels` selects listed properties by exchange name, all of them when empty. Relief is measured
        and eroded on `formed`, so materials over it weather it. `pace` states the native seconds per
        command, share of the GPU and patience. A command that outlives its patience ends the process,
        as nothing else frees the GPU.

        Returns:
            Planes of the selected properties, or a fault naming the control, texture or limit refused.
        """
        listed, around = self.listing.channels, environment or Environment()
        rows, columns = domain.shape
        wraps = self.listing.interface.cases["metal_wrap_mode_code"]

        def baked(selected: Mapping[str, Channel], program: ctypes.c_void_p, /) -> Outcome[MaterialMaps]:
            outputs = {name: self._texture(domain.shape, "f", 4 if channel.lanes == 3 else channel.lanes) for name, channel in selected.items()}
            record = self._record("material_bake", {
                "domain": {
                    "placement": {"origin": domain.origin, "texel": domain.texel, "turn": domain.turn},
                    "positions": domain.positions,
                    "charts": domain.charts,
                    "width": columns,
                    "height": rows,
                    "across": wraps[domain.across],
                    "down": wraps[domain.down],
                    "overlap": domain.overlap,
                    "feather": domain.feather,
                },
                "environment": msgspec.structs.asdict(around),
                "planes": tuple({"texture": texture, "property": selected[name].property} for name, texture in outputs.items()),
                "plane_count": len(outputs),
                "pace": pace,
            })
            return self._called("material_program_bake", material.stage.name, program, ctypes.byref(record)).map(
                lambda _: MaterialMaps.of(self.listing, {name: _pixels(texture, selected[name].lanes) for name, texture in outputs.items()})
            )

        unknown = tuple(name for name in channels if name not in listed)
        chosen = {name: listed[name] for name in channels} or listed
        return Error(Fault.of(Reason.ABSENT, "listing", member=unknown)) if unknown else self._formed(material, formed, partial(baked, chosen))

    def sample(self, material: Material, points: Plane, channel: Channel, /, *, footprint: float) -> Outcome[Plane]:
        """Evaluates one property at `(count, 3)` points in meters, each covering `footprint` meters.

        Returns:
            `(count, channel.lanes)` values, or a fault naming what was refused.
        """
        places = numpy.ascontiguousarray(points, numpy.float32)
        values = numpy.empty((len(places), 4), numpy.float32)
        arguments = (ctypes.c_void_p(places.ctypes.data), ctypes.c_size_t(len(places)), ctypes.c_float(footprint), ctypes.c_uint32(channel.property), ctypes.c_void_p(values.ctypes.data))
        return self._formed(material, None, lambda program: self._called("material_program_sample", material.stage.name, program, *arguments)).map(lambda _: values[:, : channel.lanes])

    # --- [PROGRAMS]

    def _formed[T](self, material: Material, formed: Material | None, use: Callable[[ctypes.c_void_p], Outcome[T]], /) -> Outcome[T]:
        order = material.order
        place = {held: index for index, held in enumerate(order, 1)}
        program = ctypes.c_void_p()
        layouts = self._layouts()
        with objc.autorelease_pool():
            nodes = tuple(self._node(held, layouts[held.stage.name], place) for held in order)
            graph = self._record("material_graph", {"nodes": nodes, "count": len(nodes), "formed": place.get(formed, 0)})
            made = self._called("material_program_create", material.stage.name, self._handle, ctypes.byref(graph), ctypes.byref(program))
            try:
                return made.bind(lambda _: use(program))
            finally:
                self._native.material_program_destroy(program)

    def _layouts(self) -> dict[str, tuple[int, dict[str, ctypes.Structure]]]:
        """Reads the place of every control as the compiled shaders hold it."""
        stages = ctypes.POINTER(self._records["material_stage"])()
        count = self._native.material_library_stages_read(self._handle, ctypes.byref(stages))
        return {stage.name.decode(): (stage.size, {control.path.decode(): control for control in stage.parameters[: stage.parameter_count]}) for stage in stages[:count]}

    def _node(self, material: Material, layout: tuple[int, Mapping[str, ctypes.Structure]], place: Mapping[Material | None, int], /) -> Mapping[str, object]:
        size, places = layout
        kinds = self.listing.interface.cases["material_field_kind"]
        controls = material.stage.controls
        stated = {control.path: reduce(_stepped, control.steps, material.controls) for control in controls}
        dtype = numpy.dtype({
            "names": list(stated),
            "formats": [(control.scalar, (control.lanes,)) for control in controls],
            "offsets": [places[path].offset for path in stated],
            "itemsize": size,
        })
        record = numpy.zeros((), dtype)
        record[()] = tuple(numpy.broadcast_to(value.least if isinstance(value, Varying) else value, (control.lanes,)) for control, value in zip(controls, stated.values(), strict=True))
        varying = tuple(
            {
                "least": tuple(numpy.broadcast_to(value.least, (control.lanes,)).tolist()),
                "most": tuple(numpy.broadcast_to(value.most, (control.lanes,)).tolist()),
                "offset": places[control.path].offset,
                "lanes": control.lanes,
                "scalar": places[control.path].scalar,
                "field": {"kind": kinds[type(value.field).__name__.lower()], **msgspec.structs.asdict(value.field)},
            }
            for control, value in zip(controls, stated.values(), strict=True)
            if isinstance(value, Varying)
        )
        return {
            "stage": material.stage.name.encode(),
            "record": record.tobytes(),
            "size": size,
            "varying": varying,
            "varying_count": len(varying),
            "before": place.get(material.before, 0),
            "second": place.get(material.second, 0),
        }

    # --- [NATIVE]

    def _record(self, name: str, values: Mapping[str, object], /) -> ctypes.Structure:
        """Builds a native record that keeps everything its pointers reach alive."""
        fields = {field.name: field for field in self.listing.interface.records[name].fields}

        def stored(kind: str, value: object, /, *, pointer: bool) -> object:
            match value:
                case Mapping():
                    record = self._record(kind, value)
                    return ctypes.pointer(record) if pointer else record
                case tuple() if pointer:
                    return (self._records[kind] * len(value))(*(self._record(kind, item) for item in value))
                case numpy.ndarray():
                    return stored(kind, self._uploaded(value), pointer=pointer)
                case objc.objc_object():
                    return objc.pyobjc_id(value)
                case _:
                    return value

        return self._records[name](**{member: stored(fields[member].type, value, pointer=fields[member].pointer) for member, value in values.items()})

    def _called(self, function: str, subject: object, /, *arguments: object) -> Outcome[None]:
        failure = ctypes.c_void_p()
        statuses = self.listing.interface.cases["material_status"]
        status = self._native[function](*arguments, ctypes.byref(failure))
        message = self._native.material_error_message_read(failure).decode()
        self._native.material_error_destroy(failure)
        if status == statuses["stalled"]:
            sys.stderr.write(f"{subject}: {message}\n")
            _exit(EX_SOFTWARE)
        return Ok(None) if status == statuses["done"] else Error(Fault.of(Reason.FAILED, subject, message))

    def _texture(self, shape: tuple[int, int], scalar: str, lanes: int, /) -> objc.objc_object:
        rows, columns = shape
        descriptor = Metal.MTLTextureDescriptor.texture2DDescriptorWithPixelFormat_width_height_mipmapped_(_FORMATS[scalar, lanes], columns, rows, objc.NO)
        descriptor.setStorageMode_(Metal.MTLStorageModeShared)
        descriptor.setUsage_(Metal.MTLTextureUsageShaderRead | Metal.MTLTextureUsageShaderWrite)
        return self._device.newTextureWithDescriptor_(descriptor)

    def _uploaded(self, values: NDArray[numpy.float32 | numpy.uint32], /) -> objc.objc_object:
        rows, columns = values.shape[:2]
        source = numpy.ascontiguousarray(values)
        texture = self._texture((rows, columns), values.dtype.kind, values.size // (rows * columns))
        texture.replaceRegion_mipmapLevel_withBytes_bytesPerRow_(Metal.MTLRegionMake2D(0, 0, columns, rows), 0, source, source.strides[0])
        return texture


# --- [OPERATIONS] -----------------------------------------------------------------------


def _pixels(texture: objc.objc_object, lanes: int, /) -> Plane:
    rows, columns = texture.height(), texture.width()
    values = numpy.empty((rows, columns, 4 if lanes == 3 else lanes), numpy.float32)
    texture.getBytes_bytesPerRow_fromRegion_mipmapLevel_(values, values.strides[0], Metal.MTLRegionMake2D(0, 0, columns, rows), 0)
    return numpy.ascontiguousarray(values[..., :lanes])


def _stepped(held: object, step: str | int, /) -> object:
    return held[step] if isinstance(held, tuple) and isinstance(step, int) else getattr(held, str(step))


def _structures(interface: Interface, /) -> Outcome[Mapping[str, type[ctypes.Structure]]]:
    """Declares every native record and refuses the interface where this host lays one out differently."""
    def member(field: Field, /) -> object:
        match field.type:
            case "char" | "void":
                return ctypes.c_char_p
            case "size":
                kind = ctypes.c_size_t
            case name:
                kind = structure(name) if name in interface.records else numpy.ctypeslib.as_ctypes_type(name)
        return ctypes.POINTER(kind) if field.pointer else kind * field.count if field.count > 1 else kind

    @cache
    def structure(name: str, /) -> type[ctypes.Structure]:
        return type(name, (ctypes.Structure,), {"_fields_": [(field.name, member(field)) for field in interface.records[name].fields]})

    records = {name: structure(name) for name in interface.records}
    strangers = tuple(name for name, held in interface.records.items() if ctypes.sizeof(records[name]) != held.size or any(getattr(records[name], field.name).offset != field.offset for field in held.fields))
    return Error(Fault.of(Reason.INVALID, strangers, "this host lays the records out differently")) if strangers else Ok(records)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MaterialLibrary"]
