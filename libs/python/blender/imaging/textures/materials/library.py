"""A native shader library that bakes and samples material graphs."""

from collections.abc import Callable, Container, Iterable, Mapping
import ctypes
from functools import cache, cached_property, partial
import os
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

from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.textures.materials.graphs import Domain, Environment, Material
from rasm.textures.materials.listing import Control, Field, Interface, Listing, Plane, Varying
from rasm.textures.materials.maps import COVERAGE, MaterialMaps

# --- [VALUES] ---------------------------------------------------------------------------

_FORMATS: Final[Mapping[tuple[str, int], int]] = MappingProxyType({
    ("f", 1): Metal.MTLPixelFormatR32Float,
    ("f", 2): Metal.MTLPixelFormatRG32Float,
    ("f", 3): Metal.MTLPixelFormatRGBA32Float,
    ("f", 4): Metal.MTLPixelFormatRGBA32Float,
    ("u", 1): Metal.MTLPixelFormatR32Uint,
})

# --- [TYPES] ----------------------------------------------------------------------------


class MaterialLibrary(msgspec.Struct, frozen=True, kw_only=True, eq=False, weakref=True, dict=True):
    """An opened shader library with pipelines compiled on first use."""

    listing: Listing
    _device: objc.objc_object
    _native: ctypes.CDLL
    _handle: ctypes.c_void_p
    _records: Mapping[str, type[ctypes.Structure]]

    @classmethod
    def open(cls, library: Path, shaders: Iterable[Path], /, *, archives: Path | None = None) -> Outcome[Self]:
        """Opens a native library over compiled shaders with their listings beside them, keeping compiled pipelines in the folder `archives` between launches.

        Returns:
            Library, or a fault for an unreadable file, a listing built from another interface or a host the shaders refuse.
        """
        paths = tuple(shaders)

        def opened(listing: Listing, native: ctypes.CDLL, records: Mapping[str, type[ctypes.Structure]], /) -> Outcome[Self]:
            device, handle = Metal.MTLCreateSystemDefaultDevice(), ctypes.c_void_p()
            if device is None:
                return Error(Fault.of(Reason.ABSENT, "host", member="Metal device"))
            held = cls(listing=listing, _device=device, _native=native, _handle=handle, _records=records)
            sources = held._stored("material_shaders", tuple({"path": bytes(path)} for path in paths), pointer=True)
            digest, address = ctypes.c_uint64(int(listing.interface.digest, 16)), ctypes.c_void_p(objc.pyobjc_id(device))
            stored = None if archives is None else bytes(archives)
            answer = held._called(native.material_library_open, library, digest, address, sources, ctypes.c_size_t(len(paths)), stored, ctypes.byref(handle))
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
        self,
        material: Material,
        domain: Domain,
        /,
        *,
        environment: Environment | None = None,
        channels: Iterable[str] | None = None,
        formed: Material | None = None,
        pace: Mapping[str, float] = MappingProxyType({}),
    ) -> Outcome[MaterialMaps]:
        """Evaluates a material on a top-first raster in short commands that leave the screen responsive.

        `channels` names the listed properties to return beside the coverage, all of them where left
        out. Relief is measured and eroded on `formed`, one of the materials below, so those over it
        weather it. `pace` states the listing's `scheduling_pace` by name and takes the shared one
        without a `command`. A command that outlives its patience ends the process
        and may hold the GPU even then.

        Returns:
            Planes of the selected properties, or a fault naming the control, texture or limit refused.
        """
        listed, around = self.listing.channels, environment or Environment()
        wraps = self.listing.interface.cases["metal_wrap_mode_code"]
        chosen = tuple(listed if channels is None else dict.fromkeys((*channels, COVERAGE)))
        rows, columns = domain.shape

        def baked(program: ctypes.c_void_p, /) -> Outcome[MaterialMaps]:
            outputs = {name: self._texture(domain.shape, "f", listed[name].lanes) for name in chosen}
            record = self._stored(
                "material_bake",
                {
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
                    "planes": tuple({"texture": texture, "property": listed[name].property} for name, texture in outputs.items()),
                    "plane_count": len(outputs),
                    "pace": pace,
                },
                pointer=True,
            )
            return self._called(self._native.material_program_bake, material.stage.name, program, record).map(
                lambda _: MaterialMaps.of(self.listing, ((name, _pixels(outputs.pop(name), listed[name].lanes)) for name in chosen))
            )

        return _named(
            ("listing", listed, chosen),
            ("domain", wraps, (domain.across, domain.down)),
            ("pace", self._members("scheduling_pace"), pace),
            ("weathering", self._members("Relief_weathering"), around.weathering or ()),
            (material.stage.name, (), () if formed is None or formed in material.order else (formed.stage.name,)),
        ).bind(lambda _: self._formed(material, formed, baked))

    def sample(self, material: Material, points: Plane, channel: str, /, *, footprint: float) -> Outcome[Plane]:
        """Evaluates the property `channel` at `(count, 3)` points in meters, each covering `footprint` meters.

        Returns:
            `(count, lanes)` values, or a fault naming what was refused.
        """
        listed = self.listing.channels
        places = numpy.ascontiguousarray(points, numpy.float32).reshape(len(points), 3)

        def sampled(program: ctypes.c_void_p, /) -> Outcome[Plane]:
            values = numpy.empty((len(places), 4), numpy.float32)
            arguments = (places.ctypes, ctypes.c_size_t(len(places)), ctypes.c_float(footprint), ctypes.c_uint32(listed[channel].property), values.ctypes)
            return self._called(self._native.material_program_sample, material.stage.name, program, *arguments).map(lambda _: values[:, : listed[channel].lanes])

        return _named(("listing", listed, (channel,))).bind(lambda _: self._formed(material, None, sampled))

    # --- [PROGRAMS]

    def _formed[T](self, material: Material, formed: Material | None, use: Callable[[ctypes.c_void_p], Outcome[T]], /) -> Outcome[T]:
        place = {held: index for index, held in enumerate(material.order, 1)}
        program = ctypes.c_void_p()
        with objc.autorelease_pool():
            nodes = tuple(self._node(held, place) for held in place)
            graph = self._stored("material_graph", {"nodes": nodes, "count": len(nodes), "formed": place.get(formed, 0)}, pointer=True)
            made = self._called(self._native.material_program_create, material.stage.name, self._handle, graph, ctypes.byref(program))
            try:
                return made.bind(lambda _: use(program))
            finally:
                self._native.material_program_destroy(program)

    @cached_property
    def _layouts(self) -> Mapping[str, tuple[int, Mapping[str, ctypes.Structure]]]:
        """Size of each stage's record and place of every control in it, as the compiled shaders hold them."""
        stages = ctypes.POINTER(self._records["material_stage"])()
        count = self._native.material_library_stages_read(self._handle, ctypes.byref(stages))
        return {stage.name.decode(): (stage.size, {control.path.decode(): control for control in stage.parameters[: stage.parameter_count]}) for stage in stages[:count]}

    def _node(self, material: Material, place: Mapping[Material | None, int], /) -> Mapping[str, object]:
        size, places = self._layouts[material.stage.name]
        kinds = self.listing.interface.cases["material_field_kind"]
        held = tuple((control, places[control.path], control.held(material.controls)) for control in material.stage.controls)
        record = numpy.zeros(
            (),
            numpy.dtype({
                "names": [control.path for control, _, _ in held],
                "formats": [(control.scalar, (control.lanes,)) for control, _, _ in held],
                "offsets": [at.offset for _, at, _ in held],
                "itemsize": size,
            }),
        )
        record[()] = tuple(_spread(control, value.least if isinstance(value, Varying) else value) for control, _, value in held)
        varying = tuple(
            {
                "least": _spread(control, value.least),
                "most": _spread(control, value.most),
                "offset": at.offset,
                "lanes": control.lanes,
                "scalar": at.scalar,
                "field": {"kind": kinds[type(value.field).__name__.lower()], **msgspec.structs.asdict(value.field)},
            }
            for control, at, value in held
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

    def _members(self, name: str, /) -> Mapping[str, Field]:
        return {field.name: field for field in self.listing.interface.records[name].fields}

    def _stored(self, kind: str, value: object, /, *, pointer: bool = False) -> object:
        """Converts a value to its native form, textures living until the surrounding autorelease pool closes.

        Returns:
            Record of a mapping's members keeping what their pointers reach, array of a tuple's records, address of a texture, or the value itself.
        """
        match value:
            case Mapping():
                members = self._members(kind)
                record = self._records[kind](**{name: self._stored(members[name].type, item, pointer=members[name].pointer) for name, item in value.items()})
                return ctypes.pointer(record) if pointer else record
            case tuple() if pointer:
                return (self._records[kind] * len(value))(*(self._stored(kind, item) for item in value))
            case numpy.ndarray():
                return objc.pyobjc_id(self._uploaded(value))
            case objc.objc_object():
                return objc.pyobjc_id(value)
            case _:
                return value

    def _called(self, function: Callable[..., int], subject: object, /, *arguments: object) -> Outcome[None]:
        failure = ctypes.c_void_p()
        statuses = self.listing.interface.cases["material_status"]
        status = function(*arguments, ctypes.byref(failure))
        message = self._native.material_error_message_read(failure).decode()
        self._native.material_error_destroy(failure)
        if status == statuses["stalled"]:
            try:
                os.write(sys.__stderr__.fileno(), f"{subject}: {message}\n".encode())
            finally:
                os._exit(os.EX_SOFTWARE)
        return Ok(None) if status == statuses["done"] else Error(Fault.of(Reason.FAILED, subject, message))

    def _texture(self, shape: tuple[int, int], scalar: str, lanes: int, /) -> objc.objc_object:
        rows, columns = shape
        descriptor = Metal.MTLTextureDescriptor.texture2DDescriptorWithPixelFormat_width_height_mipmapped_(_FORMATS[scalar, lanes], columns, rows, objc.NO)
        descriptor.setStorageMode_(Metal.MTLStorageModeShared)
        descriptor.setUsage_(Metal.MTLTextureUsageShaderRead | Metal.MTLTextureUsageShaderWrite)
        return self._device.newTextureWithDescriptor_(descriptor)

    def _uploaded(self, values: NDArray[numpy.generic], /) -> objc.objc_object:
        """Copies a plane to a texture the autorelease pool holds, integers as 32 bits unsigned, all else as single floats, and a missing fourth lane as 1."""
        rows, columns = values.shape[:2]
        lanes = values.size // (rows * columns)
        whole = numpy.pad(values, ((0, 0), (0, 0), (0, 1)), constant_values=1) if lanes == 3 else values
        source = numpy.ascontiguousarray(whole, numpy.uint32 if numpy.issubdtype(values.dtype, numpy.integer) else numpy.float32)
        texture = self._texture((rows, columns), source.dtype.kind, lanes)
        texture.replaceRegion_mipmapLevel_withBytes_bytesPerRow_(Metal.MTLRegionMake2D(0, 0, columns, rows), 0, source, source.strides[0])
        return texture.retain().autorelease()


# --- [OPERATIONS] -----------------------------------------------------------------------


def _pixels(texture: objc.objc_object, lanes: int, /) -> Plane:
    rows, columns = texture.height(), texture.width()
    values = numpy.empty((rows, columns, 4 if lanes == 3 else lanes), numpy.float32)
    texture.getBytes_bytesPerRow_fromRegion_mipmapLevel_(values, values.strides[0], Metal.MTLRegionMake2D(0, 0, columns, rows), 0)
    return numpy.ascontiguousarray(values[..., :lanes])


def _spread(control: Control, value: object, /) -> tuple[float, ...]:
    return tuple(numpy.broadcast_to(value, (control.lanes,)).tolist())


def _named(*stated: tuple[str, Container[str], Iterable[str]]) -> Outcome[tuple[None, ...]]:
    """Refuses every name its subject does not hold."""
    strangers = ((subject, tuple(name for name in names if name not in held)) for subject, held, names in stated)
    return accumulated(Error(Fault.of(Reason.ABSENT, subject, member=missing)) if missing else Ok(None) for subject, missing in strangers)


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
    strangers = tuple(
        name for name, held in interface.records.items() if ctypes.sizeof(records[name]) != held.size or any(getattr(records[name], field.name).offset != field.offset for field in held.fields)
    )
    return Error(Fault.of(Reason.INVALID, strangers, "this host lays the records out differently")) if strangers else Ok(records)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MaterialLibrary"]
