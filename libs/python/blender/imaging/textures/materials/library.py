"""A native shader library, the materials it forms from stages or reads from designs, and their bakes."""

from abc import abstractmethod
from collections.abc import Callable, Iterable, Mapping
from contextlib import AbstractContextManager
import ctypes
from functools import cache, cached_property
from importlib import import_module
from itertools import starmap
from pathlib import Path
from types import ModuleType
from typing import Final, override, Self, TypedDict, Unpack
from weakref import finalize

from expression import Error, Ok, Some
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.rasters.color.processors import space_processor
from rasm.rasters.files.images import ImageFile, read_file
from rasm.records.faults import completed, Fault, Outcome, Reason
from rasm.textures.errors import TextureReason
from rasm.textures.materials.listing import Control, Field, found, Image, Interface, Listing, packaged_listing, Plane, Role, SHIPPED, Stage, Varying
from rasm.textures.materials.maps import COVERAGE, MaterialMaps

# --- [VALUES] ---------------------------------------------------------------------------

TILE_TEXELS: Final = 2048

# --- [TYPES] ----------------------------------------------------------------------------


class _Raster(msgspec.Struct, frozen=True):
    """A shared texture that lives as long as this record."""

    address: int
    read: Callable[[], Plane]
    write: Callable[[NDArray[numpy.float32 | numpy.uint32]], None]


class Surface(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True, weakref=True):
    """What a bake evaluates, formed in code or read from a design."""

    library: "MaterialLibrary"

    @property
    @abstractmethod
    def stages(self) -> tuple[Stage, ...]:
        """Stages in the order they form the surface."""

    @property
    def substance(self) -> Stage:
        """The last stage that forms a substance."""
        return next((stage for stage in reversed(self.stages) if stage.role is Role.SUBSTANCE), self.stages[-1])


class Material(Surface, frozen=True, kw_only=True, eq=False):
    """One stage with its controls, over the material it changes and, for a stage of two surfaces, the one it adds.

    Any control may hold a `Varying`. A material that several others stand on forms once.
    """

    stage: Stage
    controls: msgspec.Struct
    base: str | None = None
    before: Self | None = None
    second: Self | None = None

    def then(self, stage: str, preset: str | None = None, /, *, second: Self | None = None, **changes: object) -> Self:
        """Returns the material after one more stage, `second` the surface a joining stage adds and `changes` those of `Part.preset`."""
        listed = found(self.library.listing.stages, stage, "listing")
        return type(self)(library=self.library, stage=listed, controls=listed.preset(preset, **changes), base=preset or next(iter(listed.bases), None), before=self, second=second)

    @cached_property
    def order(self) -> tuple[Self, ...]:
        """Every material this one is formed from, each once and after those it stands on, itself last."""
        return tuple(dict.fromkeys((*(held for below in (self.before, self.second) if below is not None for held in below.order), self)))

    @property
    @override
    def stages(self) -> tuple[Stage, ...]:
        return tuple(held.stage for held in self.order)

    @property
    def formed(self) -> Self:
        """The material without the wear on top of it."""
        return self.before.formed if self.before is not None and self.stage.role is Role.WEAR else self


class Step(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """One stage of a design at its `place` in the text, with its values by control path, those a field drives in `varying`."""

    place: str
    stage: Stage
    base: str | None
    values: Mapping[str, tuple[float, ...]]
    varying: frozenset[str]

    @property
    def changed(self) -> frozenset[str]:
        """Controls that differ from the preset the stage stands on."""
        stated = self.stage.bases[self.base].values if self.base is not None else {}
        return self.varying | {control.path for control in self.stage.controls if self.values[control.path] != tuple(stated.get(control.path, (0,) * control.lanes))}


class Design(Surface, frozen=True, kw_only=True, eq=False):
    """A material as a document that states every value, so tuning a preset leaves it as it is.

    The library alone reads and changes `text`. Images are paths relative to `folder`, and `handle`
    is the native design.
    """

    text: str
    folder: Path
    steps: tuple[Step, ...]
    handle: ctypes.c_void_p

    @property
    @override
    def stages(self) -> tuple[Stage, ...]:
        return tuple(step.stage for step in self.steps)

    def edited(self, place: str, value: object = None, /) -> Outcome["Design"]:
        """Returns the design with a place such as `formed[0].pointing.joint.depth` stating `value` as the document would, or its base again for `None`."""
        return self.library.edited(self, place, value)

    def written(self, path: Path, /) -> Outcome[Path]:
        """Writes the document to a file."""
        return catch(Path.write_text, exception=OSError)(path, self.text).map(lambda _: path).map_error(lambda error: Fault.of(Reason.UNWRITABLE, path, error))


class GivenPlanes(TypedDict, total=False):
    """Pictures a bake takes in place of finding them from the relief.

    - `relief`: Heights in meters the first stage starts from
    - `normals`: Normal map, y up, to find those heights from
    - `sky`, `curvature`: Bent normal with visibility, and largest and smallest convexity in 1/m
    - `ground`, `runoff`: Bed, loose matter and water in meters, and direction and amount of water leaving a texel
    - `regions`: Region numbers
    - `hardness`, `supply`: Shares from 0 to 1 that slow or feed the erosion
    """

    relief: Plane
    normals: Plane
    sky: Plane
    curvature: Plane
    ground: Plane
    runoff: Plane
    regions: NDArray[numpy.uint32]
    hardness: Plane
    supply: Plane


class ReliefPasses(TypedDict, total=False):
    """What a bake finds from the relief below the wear, each the members of its native record, 0 leaving a length or count to the bake and `None` the pass out.

    - `relaxation`: Passes over heights found from normals
    - `exposure`: Search for the sky, by default within a sixteenth of the domain
    - `weathering`: Erosion and deposition
    - `wash`: Matter water carries down the relief, `property` naming it
    - `grouping`: Connected areas of a `property` that become regions
    - `outline`: Drawn units every stage finds as its own
    - `finest`: Meters of the smallest features wear tells apart, with three sizes of 4 times the last each
    """

    relaxation: Mapping[str, object] | None
    exposure: Mapping[str, object] | None
    weathering: Mapping[str, object] | None
    wash: Mapping[str, object] | None
    grouping: Mapping[str, object] | None
    outline: Mapping[str, object] | None
    finest: float


class MaterialBake(GivenPlanes, ReliefPasses, total=False):
    """Choices of a bake, planes of its shape and lengths in meters. Text names a case of the listing.

    - `width`: What the columns span, by default the width at which the substance shows
    - `origin`, `turn`: Place in the material, the turn a quaternion x, y, z, w
    - `across`, `down`: What lies past the left and right and past the top and bottom edges
    - `overlap`, `feather`: Where a tile may be cut for stages that do not repeat, and the blend along that cut
    - `padding`: Texels every plane but coverage carries the edge of a chart past `positions`
    - `formed`: Material whose relief is measured and eroded, by default the one below all wear. A design states its own
    - `channels`: Properties to return beside the coverage, by default all a texel stores
    - `pace`: Seconds per command, share of the GPU and patience
    """

    width: float
    origin: tuple[float, float, float]
    turn: tuple[float, float, float, float]
    across: str
    down: str
    overlap: float
    feather: float
    padding: int
    formed: Material
    channels: Iterable[str]
    pace: Mapping[str, float]


class MaterialLibrary(msgspec.Struct, frozen=True, kw_only=True, eq=False, weakref=True, dict=True):
    """An opened shader library with pipelines compiled on first use."""

    listing: Listing
    _pool: Callable[[], AbstractContextManager[object]]
    _raster: Callable[[tuple[int, int], str, int], _Raster]
    _native: ctypes.CDLL
    _handle: ctypes.c_void_p
    _records: Mapping[str, type[ctypes.Structure]]

    @classmethod
    def open(cls, library: Path | None = None, shaders: Iterable[Path] = (), /, *, archives: Path | None = None) -> Outcome[Self]:
        """Opens the native library and shaders this package holds, or others with their listings beside them, keeping compiled pipelines in the folder `archives` between launches.

        Returns:
            Library, or a fault for an unreadable file, shaders built from another interface or a host they refuse.
        """
        native_path, paths = library or SHIPPED.with_name(f"lib{SHIPPED.stem}.dylib"), tuple(shaders) or (SHIPPED,)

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
            answer = held._called(native.material_library_open, native_path, digest, address, sources, ctypes.c_size_t(len(paths)), stored, ctypes.byref(handle))
            finalize(held, native.material_library_destroy, handle)
            return answer.map(lambda _: held)

        def loaded(listing: Listing, /) -> Outcome[Self]:
            try:
                native, metal, objc = ctypes.CDLL(str(native_path)), import_module("Metal"), import_module("objc")
            except (ImportError, OSError) as error:
                return Error(Fault.of(Reason.UNREADABLE, native_path, error))
            records = _structures(listing.interface)
            for name, kind in {
                "error_message_read": ctypes.c_char_p,
                "error_place_read": ctypes.c_char_p,
                "design_text_read": ctypes.c_char_p,
                "design_place_read": ctypes.c_char_p,
                "design_images_read": ctypes.c_size_t,
                "design_graph_read": ctypes.POINTER(records["material_graph"]),
            }.items():
                getattr(native, f"material_{name}").restype = kind
            return opened(listing, native, metal, objc, records)

        return (packaged_listing() if paths == (SHIPPED,) else Listing.read(path.with_suffix(".json") for path in paths)).bind(loaded)

    def material(self, stage: str, preset: str | None = None, /, **changes: object) -> Material:
        """Forms a material by one stage, `changes` those of `Part.preset`."""
        listed = found(self.listing.stages, stage, "listing")
        return Material(library=self, stage=listed, controls=listed.preset(preset, **changes), base=preset or next(iter(listed.bases), None))

    def design(self, source: Path | str | Material, /, *, folder: Path = Path()) -> Outcome[Design]:
        """Reads a design from its file or its text, or states a material formed in code as one, `folder` holding its images.

        Returns:
            Design, or a fault naming the place refused and what it accepts.
        """
        match source:
            case Path():
                read = catch(Path.read_text, exception=OSError)(source).map_error(lambda error: Fault.of(Reason.UNREADABLE, source, error))
                return read.bind(lambda text: self.design(text, folder=source.parent))
            case str():
                return self._designed(folder, "read", self._handle, stated := source.encode(), ctypes.c_size_t(len(stated)))
            case Material():
                rasters = dict[int, _Raster]()
                pictures = tuple(
                    {"path": value.field.path.encode(), "node": node, "varying": varying}
                    for node, held in enumerate(source.order)
                    for varying, value in enumerate(_varied(held))
                    if isinstance(value.field, Image)
                )
                images = (self._records["material_image"] * len(pictures))(*(self._record("material_image", picture, rasters) for picture in pictures))
                with self._pool():
                    return self._designed(folder, "create", self._handle, ctypes.byref(self._graph(source, source.formed, rasters)), images, ctypes.c_size_t(len(pictures)))

    def edited(self, design: Design, place: str, value: object = None, /) -> Outcome[Design]:
        """Returns a design with one place changed, as `Design.edited` states."""
        return self._designed(design.folder, "edit", design.handle, place.encode(), None if value is None else msgspec.json.encode(value))

    def part(self, name: str, preset: str | None = None, /, **changes: object) -> msgspec.Struct:
        """Returns a record to put in a control of a stage, `changes` those of `Part.preset`."""
        return found(self.listing.parts, name, "listing").preset(preset, **changes)

    def bake(
        self,
        material: Material | Design,
        /,
        *,
        texels: int | tuple[int, int] = TILE_TEXELS,
        positions: Plane | None = None,
        charts: NDArray[numpy.uint32] | None = None,
        **options: Unpack[MaterialBake],
    ) -> Outcome[MaterialMaps]:
        """Evaluates a material or design on a top-first raster in short commands that leave the screen responsive.

        Bakes a tile of `texels`, or rows and columns of them, that repeats on all sides. With
        `positions` in meters and coverage in a fourth lane it bakes those texels instead, `charts`
        numbering the chart of each. Wear reads the sky and curvature measured on the relief below it.

        Returns:
            Planes of the properties, or a fault naming the control, texture or limit refused. A
            command that never ends gives `TextureReason.STALLED`, as does every later call.
        """
        rows, columns = positions.shape[:2] if positions is not None else (texels, texels) if isinstance(texels, int) else texels
        texel = options.get("width", material.substance.width) / columns if positions is None else texel_pitch(positions, charts)
        span = texel * columns
        properties = {name: found(self.listing.channels, name, "listing") for name in (*options.get("channels", self.listing.stored), COVERAGE)}
        wraps, edge = self.listing.interface.cases["metal_wrap_mode_code"], "periodic" if positions is None else "clamp"

        def baked(program: ctypes.c_void_p, graph: ctypes.Structure, rasters: dict[int, _Raster], /) -> Outcome[MaterialMaps]:
            searched: ReliefPasses = {"exposure": {}, "finest": span / 1024.0} if 0 < graph.formed < graph.count else {}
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
                        "padding": options.get("padding", 0),
                    },
                    "environment": {
                        "given": {name: plane for name, plane in options.items() if name in GivenPlanes.__annotations__},
                        "passes": {**searched, **{name: choice for name, choice in options.items() if name in ReliefPasses.__annotations__}},
                    },
                    "planes": tuple({"texture": address, "property": properties[name].property} for name, address in outputs.items()),
                    "plane_count": len(outputs),
                    "pace": options.get("pace", {}),
                },
                rasters,
            )
            return self._called(self._native.material_program_bake, material.substance.name, program, ctypes.byref(record)).map(
                lambda _: MaterialMaps.of(self.listing, ((name, rasters.pop(address).read()) for name, address in outputs.items()))
            )

        return self._formed(material, options.get("formed"), baked)

    def sample(self, material: Material | Design, points: Plane, channel: str, /, *, footprint: float) -> Outcome[Plane]:
        """Evaluates the property `channel` of a material or design at `(count, 3)` points in meters, each covering `footprint` meters.

        Returns:
            `(count, lanes)` values, or a fault naming what was refused.
        """
        listed = found(self.listing.channels, channel, "listing")
        places = numpy.ascontiguousarray(points, numpy.float32).reshape(len(points), 3)

        def sampled(program: ctypes.c_void_p, _graph: ctypes.Structure, _rasters: dict[int, _Raster], /) -> Outcome[Plane]:
            values = numpy.empty((len(places), 4), numpy.float32)
            arguments = (places.ctypes, ctypes.c_size_t(len(places)), ctypes.c_float(footprint), ctypes.c_uint32(listed.property), values.ctypes)
            return self._called(self._native.material_program_sample, material.substance.name, program, *arguments).map(lambda _: values[:, : listed.lanes])

        return self._formed(material, None, sampled)

    # --- [GRAPHS]

    def _formed[T](self, material: Material | Design, relief: Material | None, use: Callable[[ctypes.c_void_p, ctypes.Structure, dict[int, _Raster]], Outcome[T]], /) -> Outcome[T]:
        """Lends a compiled program, and after a command that never ended keeps every texture it may still write."""
        program, rasters = ctypes.c_void_p(), dict[int, _Raster]()
        with self._pool():
            graph = self._native.material_design_graph_read(material.handle).contents if isinstance(material, Design) else self._graph(material, relief or material.formed, rasters)
            made = self._called(self._native.material_program_create, material.substance.name, self._handle, ctypes.byref(graph), ctypes.byref(program))
            try:
                outcome = made.bind(lambda _: use(program, graph, rasters))
            finally:
                self._native.material_program_destroy(program)
        if isinstance(outcome, Error) and any(fault.reason is TextureReason.STALLED for fault in outcome.error):
            finalize(self, rasters.clear)
        return outcome

    def _graph(self, material: Material, relief: Material, rasters: dict[int, _Raster], /) -> ctypes.Structure:
        place = {held: index for index, held in enumerate(material.order, 1)}
        if relief not in place:
            raise LookupError(f"{material.stage.name} stands on no such {relief.stage.name}")
        nodes = tuple(self._node(held, place, rasters) for held in place)
        return self._record("material_graph", {"nodes": nodes, "count": len(nodes), "formed": place[relief]}, rasters)

    def _node(self, material: Material, place: Mapping[Material | None, int], rasters: dict[int, _Raster], /) -> Mapping[str, object]:
        cases, stage = self.listing.interface.cases, material.stage
        held = tuple((control, control.held(material.controls)) for control in stage.controls)
        record = numpy.zeros((), stage.layout)
        record[()] = tuple(_spread(control, value.least if isinstance(value, Varying) else value) for control, value in held)
        varying = tuple(
            {
                "least": _spread(control, value.least),
                "most": _spread(control, value.most),
                "offset": control.offset,
                "lanes": control.lanes,
                "scalar": cases["material_scalar"][control.scalar],
                "field": {
                    "kind": cases["material_field_kind"][type(value.field).__name__.lower()],
                    "curve": {"knots": tuple({"share": share, "taken": taken} for share, taken in value.curve), "count": len(value.curve)},
                    **self._stated(value.field, rasters),
                },
            }
            for control, value in held
            if isinstance(value, Varying)
        )
        return {
            "stage": stage.name.encode(),
            "record": record.tobytes(),
            "size": stage.size,
            "varying": varying,
            "varying_count": len(varying),
            "before": place.get(material.before, 0),
            "second": place.get(material.second, 0),
            **({"base": material.base.encode()} if material.base is not None else {}),
        }

    # --- [DESIGNS]

    def _designed(self, folder: Path, act: str, /, *arguments: object) -> Outcome[Design]:
        """Opens the design a native call makes, with every image its text names loaded into it."""
        native, handle = self._native, ctypes.c_void_p()

        def step(index: int, node: ctypes.Structure, /) -> Step:
            stage = next(stage for stage in self.listing.formations if stage.name == node.stage.decode())
            record = numpy.frombuffer(ctypes.string_at(self._address(node, "record"), stage.size), stage.layout)[0]
            driven = tuple(range(varied.offset, varied.offset + 4 * varied.lanes) for varied in node.varying[: node.varying_count])
            return Step(
                place=native.material_design_place_read(handle, ctypes.c_size_t(index)).decode(),
                stage=stage,
                base=node.base.decode() if node.base else None,
                values={control.path: tuple(numpy.atleast_1d(record[control.path]).tolist()) for control in stage.controls},
                varying=frozenset(control.path for control in stage.controls if any(control.offset in span for span in driven)),
            )

        def opened(_: None, /) -> Outcome[Design]:
            graph = native.material_design_graph_read(handle).contents
            text = native.material_design_text_read(handle).decode()
            design = Design(library=self, text=text, folder=folder, steps=tuple(starmap(step, enumerate(graph.nodes[: graph.count]))), handle=handle)
            finalize(design, native.material_design_destroy, handle)
            return self._pictured(design, graph).map(lambda _: design)

        return self._called(getattr(native, f"material_design_{act}"), "design", *arguments, ctypes.byref(handle)).bind(opened)

    def _pictured(self, design: Design, graph: ctypes.Structure, /) -> Outcome[tuple[None, ...]]:
        """Hands a design the images it lacks, converted to linear Rec.709 where a color control follows them."""
        images = ctypes.POINTER(self._records["material_image"])()
        count = self._native.material_design_images_read(design.handle, ctypes.byref(images))

        def loaded(index: int, image: ctypes.Structure, /) -> Outcome[None]:
            varied = graph.nodes[image.node].varying[image.varying]
            color = any(control.color and control.offset <= varied.offset < control.offset + 4 * control.lanes for control in design.steps[image.node].stage.controls)

            def given(plane: Plane, /) -> None:
                self._native.material_design_image_set(design.handle, ctypes.c_size_t(index), ctypes.c_void_p(self._uploaded(plane, {})))

            return picture(design.folder / image.path.decode(), color=color).map(given)

        with self._pool():
            return completed(loaded(index, image) for index, image in enumerate(images[:count]) if self._address(graph.nodes[image.node].varying[image.varying].field, "image") == 0)

    # --- [NATIVE]

    def _members(self, name: str, /) -> Mapping[str, Field]:
        return {field.name: field for field in self.listing.interface.records[name].fields}

    def _stated(self, field: msgspec.Struct, rasters: dict[int, _Raster], /) -> Mapping[str, object]:
        match field:
            case Image():
                return {name: value for name, value in {**msgspec.structs.asdict(field), "image": self._uploaded(field.image, rasters)}.items() if name != "path"}
            case _:
                return msgspec.structs.asdict(field)

    def _address(self, record: ctypes.Structure, member: str, /) -> int:
        """Reads where a pointer of a native record leads, 0 for nowhere."""
        return ctypes.c_void_p.from_buffer(record, self._members(type(record).__name__)[member].offset).value or 0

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
                case str() if member.name == "property":
                    return found(self.listing.channels, value, "listing").property
                case tuple() if member.type in self._records:
                    return (self._records[member.type] * (len(value) if member.pointer else member.count))(
                        *(self._record(member.type, {str(name): held for name, held in item.items()}, rasters) for item in value if isinstance(item, Mapping))
                    )
                case _:
                    return value

        return self._records[kind](**{name: stored(found(members, name, kind), value) for name, value in values.items()})

    def _called(self, function: Callable[[*tuple[object, ...]], int], subject: object, /, *arguments: object) -> Outcome[None]:
        failure = ctypes.c_void_p()
        statuses = self.listing.interface.cases["material_status"]
        status = function(*arguments, ctypes.byref(failure))
        message, place = (read(failure).decode() for read in (self._native.material_error_message_read, self._native.material_error_place_read))
        self._native.material_error_destroy(failure)
        reason = TextureReason.STALLED if status == statuses["stalled"] else Reason.FAILED
        return Ok(None) if status == statuses["done"] else Error(Fault.of(reason, subject, message, member=place or None))

    def _held(self, rasters: dict[int, _Raster], shape: tuple[int, int], scalar: str, lanes: int, /) -> _Raster:
        raster = self._raster(shape, scalar, lanes)
        return rasters.setdefault(raster.address, raster)

    def _uploaded(self, values: "NDArray[numpy.generic[object]]", rasters: dict[int, _Raster], /) -> int:
        """Returns the address of a texture holding a plane, integers as 32 bits unsigned, all else as single floats, and a missing fourth lane as 1."""
        rows, columns = values.shape[:2]
        lanes = values.size // (rows * columns)
        whole = numpy.pad(values, ((0, 0), (0, 0), (0, 1)), constant_values=1) if lanes == 3 else values
        source = numpy.ascontiguousarray(whole, numpy.uint32 if numpy.issubdtype(values.dtype, numpy.integer) else numpy.float32)
        raster = self._held(rasters, (rows, columns), source.dtype.kind, lanes)
        raster.write(source)
        return raster.address


# --- [OPERATIONS] -----------------------------------------------------------------------


def picture(path: Path, /, *, color: bool) -> Outcome[Plane]:
    """Reads an image as a plane, converted to linear Rec.709 where it holds a color and as stored where it holds data."""
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("cg-config-latest")

    def converted(image: ImageFile, /) -> Outcome[Plane]:
        return space_processor(config, image.colorspace, "lin_rec709").map(lambda cpu: image.transformed(cpu, "lin_rec709").pixels)

    return read_file(path, config).bind(converted) if color else read_file(path, config, colorspace=Some(PyOpenColorIO.ROLE_DATA)).map(lambda image: image.pixels)


def _varied(material: Material, /) -> tuple[Varying, ...]:
    return tuple(value for control in material.stage.controls if isinstance(value := control.held(material.controls), Varying))


def _spread(control: Control, value: object, /) -> tuple[float, ...]:
    return tuple(numpy.broadcast_to(numpy.asarray(value), (control.lanes,)).tolist())


def texel_pitch(positions: Plane, charts: NDArray[numpy.uint32] | None, /) -> float:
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

__all__ = ["TILE_TEXELS", "Design", "Material", "MaterialBake", "MaterialLibrary", "Step", "Surface", "picture", "texel_pitch"]
