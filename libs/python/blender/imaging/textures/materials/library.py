"""A native shader library, the materials it forms from stages, and their bakes."""

from collections.abc import Callable, Iterable, Mapping
from contextlib import AbstractContextManager
import ctypes
from functools import cache, cached_property
from importlib import import_module
from pathlib import Path
from types import ModuleType
from typing import Final, Self, TypedDict, Unpack
from weakref import finalize

from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.records.faults import Fault, Outcome, Reason
from rasm.textures.errors import TextureReason
from rasm.textures.materials.listing import Control, Field, found, Interface, Listing, Plane, Property, Role, Stage, Varying
from rasm.textures.materials.maps import COVERAGE, MaterialMaps

# --- [VALUES] ---------------------------------------------------------------------------

TILE_TEXELS: Final = 2048

# --- [TYPES] ----------------------------------------------------------------------------


class _Raster(msgspec.Struct, frozen=True):
    """A shared texture that lives as long as this record."""

    address: int
    read: Callable[[], Plane]
    write: Callable[[NDArray[numpy.float32 | numpy.uint32]], None]


class Material(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """One stage with its controls, over the material it changes and, for a stage of two surfaces, the one it adds.

    Any control may hold a `Varying`. A material that several others stand on forms once.
    """

    library: "MaterialLibrary"
    stage: Stage
    controls: msgspec.Struct
    before: Self | None = None
    second: Self | None = None

    def then(self, stage: str, preset: str | None = None, /, *, second: Self | None = None, **changes: object) -> Self:
        """Returns the material after one more stage, `second` the surface a joining stage adds and `changes` those of `Part.preset`."""
        listed = found(self.library.listing.stages, stage, "listing")
        return type(self)(library=self.library, stage=listed, controls=listed.preset(preset, **changes), before=self, second=second)

    @cached_property
    def order(self) -> tuple[Self, ...]:
        """Every material this one is formed from, each once and after those it stands on, itself last."""
        return tuple(dict.fromkeys((*(held for below in (self.before, self.second) if below is not None for held in below.order), self)))

    @property
    def substance(self) -> Self:
        """The last material below that forms a substance."""
        return next((held for held in reversed(self.order) if held.stage.role is Role.SUBSTANCE), self)

    @property
    def formed(self) -> Self:
        """The material without the wear on top of it."""
        return self.before.formed if self.before is not None and self.stage.role is Role.WEAR else self


class MaterialBake(TypedDict, total=False):
    """Choices of a bake, planes of its shape and lengths in meters. Text names a case of the listing.

    - `width`: What the columns span, by default the width at which the substance shows
    - `origin`, `turn`: Place in the material, the turn a quaternion x, y, z, w
    - `across`, `down`: What lies past the left and right and past the top and bottom edges
    - `overlap`, `feather`: Where a tile may be cut for stages that do not repeat, and the blend along that cut
    - `formed`: Material whose relief is measured and eroded, by default the one below all wear
    - `channels`: Properties to return beside the coverage, by default all a texel stores
    - `pace`: Seconds per command, share of the GPU and patience
    - `sky`, `curvature`: Bent normal with visibility, and largest and smallest convexity in 1/m
    - `sky_radius`, `curvature_radius`: Reach within which a missing plane is measured, in `sky_slices` directions of `sky_steps` distances
    - `ground`, `runoff`, `regions`: Bed, loose matter and water, direction and amount of water leaving a texel, and region numbers
    - `weathering`, `weathering_steps`: Erosion rates and the texels water travels at each scale, for missing ground
    - `hardness`, `supply`: Shares from 0 to 1 that slow or feed the erosion
    """

    width: float
    origin: tuple[float, float, float]
    turn: tuple[float, float, float, float]
    across: str
    down: str
    overlap: float
    feather: float
    formed: Material
    channels: Iterable[str]
    pace: Mapping[str, float]
    sky: Plane
    curvature: Plane
    ground: Plane
    runoff: Plane
    regions: NDArray[numpy.uint32]
    hardness: Plane
    supply: Plane
    weathering: Mapping[str, float | tuple[float, ...]]
    weathering_steps: int
    sky_radius: float
    curvature_radius: float
    sky_slices: int
    sky_steps: int


class MaterialLibrary(msgspec.Struct, frozen=True, kw_only=True, eq=False, weakref=True, dict=True):
    """An opened shader library with pipelines compiled on first use."""

    listing: Listing
    _pool: Callable[[], AbstractContextManager[object]]
    _raster: Callable[[tuple[int, int], str, int], _Raster]
    _native: ctypes.CDLL
    _handle: ctypes.c_void_p
    _records: Mapping[str, type[ctypes.Structure]]

    @classmethod
    def open(cls, library: Path, shaders: Iterable[Path], /, *, archives: Path | None = None) -> Outcome[Self]:
        """Opens a native library over compiled shaders with their listings beside them, keeping compiled pipelines in the folder `archives` between launches.

        Returns:
            Library, or a fault for an unreadable file, shaders built from another interface or a host they refuse.
        """
        paths = tuple(shaders)

        def opened(listing: Listing, native: ctypes.CDLL, metal: ModuleType, objc: ModuleType, records: Mapping[str, type[ctypes.Structure]], /) -> Outcome[Self]:
            device, handle = metal.MTLCreateSystemDefaultDevice(), ctypes.c_void_p()
            if device is None:
                return Error(Fault.of(Reason.ABSENT, "host", member="Metal device"))

            def raster(shape: tuple[int, int], scalar: str, lanes: int, /) -> _Raster:
                rows, columns = shape
                pixels = {
                    ("f", 1): metal.MTLPixelFormatR32Float,
                    ("f", 2): metal.MTLPixelFormatRG32Float,
                    ("f", 3): metal.MTLPixelFormatRGBA32Float,
                    ("f", 4): metal.MTLPixelFormatRGBA32Float,
                    ("u", 1): metal.MTLPixelFormatR32Uint,
                }
                whole = metal.MTLRegionMake2D(0, 0, columns, rows)
                descriptor = metal.MTLTextureDescriptor.texture2DDescriptorWithPixelFormat_width_height_mipmapped_(pixels[scalar, lanes], columns, rows, objc.NO)
                descriptor.setStorageMode_(metal.MTLStorageModeShared)
                descriptor.setUsage_(metal.MTLTextureUsageShaderRead | metal.MTLTextureUsageShaderWrite)
                texture = device.newTextureWithDescriptor_(descriptor)

                def read() -> Plane:
                    values = numpy.empty((rows, columns, 4 if lanes == 3 else lanes), numpy.float32)
                    texture.getBytes_bytesPerRow_fromRegion_mipmapLevel_(values, values.strides[0], whole, 0)
                    return numpy.ascontiguousarray(values[..., :lanes])

                def write(values: NDArray[numpy.float32 | numpy.uint32], /) -> None:
                    texture.replaceRegion_mipmapLevel_withBytes_bytesPerRow_(whole, 0, values, values.strides[0])

                return _Raster(objc.pyobjc_id(texture), read, write)

            held = cls(listing=listing, _pool=objc.autorelease_pool, _raster=raster, _native=native, _handle=handle, _records=records)
            sources = (records["material_shaders"] * len(paths))(*(held._record("material_shaders", {"path": bytes(path)}, {}) for path in paths))
            digest, address = ctypes.c_uint64(int(listing.interface.digest, 16)), ctypes.c_void_p(objc.pyobjc_id(device))
            stored = None if archives is None else bytes(archives)
            answer = held._called(native.material_library_open, library, digest, address, sources, ctypes.c_size_t(len(paths)), stored, ctypes.byref(handle))
            finalize(held, native.material_library_destroy, handle)
            return answer.map(lambda _: held)

        def loaded(listing: Listing, /) -> Outcome[Self]:
            try:
                native, metal, objc = ctypes.CDLL(str(library)), import_module("Metal"), import_module("objc")
            except (ImportError, OSError) as error:
                return Error(Fault.of(Reason.UNREADABLE, library, error))
            native.material_error_message_read.restype = ctypes.c_char_p
            native.material_library_stages_read.restype = ctypes.c_size_t
            return opened(listing, native, metal, objc, _structures(listing.interface))

        return Listing.read(path.with_suffix(".json") for path in paths).bind(loaded)

    def material(self, stage: str, preset: str | None = None, /, **changes: object) -> Material:
        """Forms a material by one stage, `changes` those of `Part.preset`."""
        listed = found(self.listing.stages, stage, "listing")
        return Material(library=self, stage=listed, controls=listed.preset(preset, **changes))

    def part(self, name: str, preset: str | None = None, /, **changes: object) -> msgspec.Struct:
        """Returns a record to put in a control of a stage, `changes` those of `Part.preset`."""
        return found(self.listing.parts, name, "listing").preset(preset, **changes)

    def bake(
        self, material: Material, /, *, texels: int | tuple[int, int] = TILE_TEXELS, positions: Plane | None = None, charts: NDArray[numpy.uint32] | None = None, **options: Unpack[MaterialBake]
    ) -> Outcome[MaterialMaps]:
        """Evaluates a material on a top-first raster in short commands that leave the screen responsive.

        Bakes a tile of `texels`, or rows and columns of them, that repeats on all sides. With
        `positions` in meters and coverage in a fourth lane it bakes those texels instead, `charts`
        numbering the chart of each. Wear reads the sky and curvature measured on the relief below it.

        Returns:
            Planes of the properties, or a fault naming the control, texture or limit refused. A
            command that never ends gives `TextureReason.STALLED`, as does every later call.
        """
        relief = options.get("formed", material.formed)
        rows, columns = positions.shape[:2] if positions is not None else (texels, texels) if isinstance(texels, int) else texels
        texel = options.get("width", material.substance.stage.width) / columns if positions is None else _pitch(positions, charts)
        span = texel * columns
        reach = 0.0 if relief is material else span / 16.0
        properties = {name: found(self.listing.channels, name, "listing") for name in (*options.get("channels", self.listing.stored), COVERAGE)}
        wraps, edge = self.listing.interface.cases["metal_wrap_mode_code"], "periodic" if positions is None else "clamp"
        around = self._members("material_environment")

        def baked(program: ctypes.c_void_p, rasters: dict[int, _Raster], /) -> Outcome[MaterialMaps]:
            outputs = {name: self._held(rasters, (rows, columns), "f", channel.lanes).address for name, channel in properties.items()}
            record = self._record(
                "material_bake",
                {
                    "domain": {
                        "placement": {"origin": options.get("origin", (0.0, 0.0, 0.0)), "texel": texel, "turn": options.get("turn", (0.0, 0.0, 0.0, 1.0))},
                        "positions": positions,
                        "charts": charts,
                        "width": columns,
                        "height": rows,
                        "across": found(wraps, options.get("across", edge), "listing"),
                        "down": found(wraps, options.get("down", edge), "listing"),
                        "overlap": options.get("overlap", span / 8.0),
                        "feather": options.get("feather", 0.0),
                    },
                    "environment": {"sky_radius": reach, "curvature_radius": reach / 4.0, "sky_slices": 8, "sky_steps": 8, **{name: value for name, value in options.items() if name in around}},
                    "planes": tuple({"texture": address, "property": properties[name].property} for name, address in outputs.items()),
                    "plane_count": len(outputs),
                    "pace": options.get("pace", {}),
                },
                rasters,
            )
            return self._called(self._native.material_program_bake, material.stage.name, program, ctypes.byref(record)).map(
                lambda _: MaterialMaps.of(self.listing, ((name, rasters.pop(address).read()) for name, address in outputs.items()))
            )

        return self._formed(material, relief, baked)

    def sample(self, material: Material, points: Plane, channel: str, /, *, footprint: float) -> Outcome[Plane]:
        """Evaluates the property `channel` at `(count, 3)` points in meters, each covering `footprint` meters.

        Returns:
            `(count, lanes)` values, or a fault naming what was refused.
        """
        listed = found(self.listing.channels, channel, "listing")
        places = numpy.ascontiguousarray(points, numpy.float32).reshape(len(points), 3)

        def sampled(program: ctypes.c_void_p, _: dict[int, _Raster], /) -> Outcome[Plane]:
            values = numpy.empty((len(places), 4), numpy.float32)
            arguments = (places.ctypes, ctypes.c_size_t(len(places)), ctypes.c_float(footprint), ctypes.c_uint32(listed.property), values.ctypes)
            return self._called(self._native.material_program_sample, material.stage.name, program, *arguments).map(lambda _: values[:, : listed.lanes])

        return self._formed(material, material.formed, sampled)

    # --- [PROGRAMS]

    def _formed[T](self, material: Material, relief: Material, use: Callable[[ctypes.c_void_p, dict[int, _Raster]], Outcome[T]], /) -> Outcome[T]:
        """Lends a compiled program, and after a command that never ended keeps every texture it may still write."""
        place = {held: index for index, held in enumerate(material.order, 1)}
        if relief not in place:
            raise LookupError(f"{material.stage.name} stands on no such {relief.stage.name}")
        program, rasters = ctypes.c_void_p(), dict[int, _Raster]()
        with self._pool():
            nodes = tuple(self._node(held, place, rasters) for held in place)
            graph = self._record("material_graph", {"nodes": nodes, "count": len(nodes), "formed": place[relief]}, rasters)
            made = self._called(self._native.material_program_create, material.stage.name, self._handle, ctypes.byref(graph), ctypes.byref(program))
            try:
                outcome = made.bind(lambda _: use(program, rasters))
            finally:
                self._native.material_program_destroy(program)
        if isinstance(outcome, Error) and any(fault.reason is TextureReason.STALLED for fault in outcome.error):
            finalize(self, rasters.clear)
        return outcome

    @cached_property
    def _layouts(self) -> Mapping[str, tuple[int, Mapping[str, ctypes.Structure]]]:
        """Size of each stage's record and place of every control in it, as the compiled shaders hold them."""
        stages = ctypes.POINTER(self._records["material_stage"])()
        count = self._native.material_library_stages_read(self._handle, ctypes.byref(stages))
        return {stage.name.decode(): (stage.size, {control.path.decode(): control for control in stage.parameters[: stage.parameter_count]}) for stage in stages[:count]}

    def _node(self, material: Material, place: Mapping[Material | None, int], rasters: dict[int, _Raster], /) -> Mapping[str, object]:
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
                "field": {"kind": kinds[type(value.field).__name__.lower()], **self._stated(value.field, rasters)},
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

    def _stated(self, field: msgspec.Struct, rasters: dict[int, _Raster], /) -> Mapping[str, object]:
        match field:
            case Property(property=name):
                return {**msgspec.structs.asdict(field), "property": found(self.listing.channels, name, "listing").property}
            case _:
                return {name: self._uploaded(value, rasters) if isinstance(value, numpy.ndarray) else value for name, value in msgspec.structs.asdict(field).items()}

    def _record(self, kind: str, values: Mapping[str, object], rasters: dict[int, _Raster], /) -> ctypes.Structure:
        """Builds a native record by member, which keeps the memory its pointers reach, its textures held in `rasters`."""
        members = self._members(kind)

        def stored(member: Field, value: object, /) -> object:
            match value:
                case numpy.ndarray():
                    return self._uploaded(value, rasters)
                case Mapping():
                    record = self._record(member.type, {str(name): held for name, held in value.items()}, rasters)
                    return ctypes.pointer(record) if member.pointer else record
                case tuple() if member.pointer:
                    return (self._records[member.type] * len(value))(
                        *(self._record(member.type, {str(name): held for name, held in item.items()}, rasters) for item in value if isinstance(item, Mapping))
                    )
                case _:
                    return value

        return self._records[kind](**{name: stored(found(members, name, kind), value) for name, value in values.items()})

    def _called(self, function: Callable[[*tuple[object, ...]], int], subject: object, /, *arguments: object) -> Outcome[None]:
        failure = ctypes.c_void_p()
        statuses = self.listing.interface.cases["material_status"]
        status = function(*arguments, ctypes.byref(failure))
        message = self._native.material_error_message_read(failure).decode()
        self._native.material_error_destroy(failure)
        reason = TextureReason.STALLED if status == statuses["stalled"] else Reason.FAILED
        return Ok(None) if status == statuses["done"] else Error(Fault.of(reason, subject, message))

    def _held(self, rasters: dict[int, _Raster], shape: tuple[int, int], scalar: str, lanes: int, /) -> _Raster:
        raster = self._raster(shape, scalar, lanes)
        return rasters.setdefault(raster.address, raster)

    def _uploaded(self, values: NDArray[numpy.float32 | numpy.uint32], rasters: dict[int, _Raster], /) -> int:
        """Returns the address of a texture holding a plane, integers as 32 bits unsigned, all else as single floats, and a missing fourth lane as 1."""
        rows, columns = values.shape[:2]
        lanes = values.size // (rows * columns)
        whole = numpy.pad(values, ((0, 0), (0, 0), (0, 1)), constant_values=1) if lanes == 3 else values
        source = numpy.ascontiguousarray(whole, numpy.uint32 if numpy.issubdtype(values.dtype, numpy.integer) else numpy.float32)
        raster = self._held(rasters, (rows, columns), source.dtype.kind, lanes)
        raster.write(source)
        return raster.address


# --- [OPERATIONS] -----------------------------------------------------------------------


def _spread(control: Control, value: object, /) -> tuple[float, ...]:
    return tuple(numpy.broadcast_to(numpy.asarray(value), (control.lanes,)).tolist())


def _pitch(positions: Plane, charts: NDArray[numpy.uint32] | None, /) -> float:
    """Measures the usual distance in meters between neighboring texels of one chart."""
    numbers = numpy.where(positions[..., 3] > 0.0, numpy.uint32(1) if charts is None else charts, 0)
    steps = numpy.linalg.norm(numpy.diff(positions[..., :3], axis=1), axis=-1)[(numbers[:, 1:] == numbers[:, :-1]) & (numbers[:, 1:] > 0)]
    return float(numpy.median(steps)) if steps.size else 0.0


def _structures(interface: Interface, /) -> Mapping[str, type[ctypes.Structure]]:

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

    return {name: structure(name) for name in interface.records}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["TILE_TEXELS", "Material", "MaterialBake", "MaterialLibrary"]
