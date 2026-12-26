"""A native shader library, the materials it forms from stages or reads from designs, and their bakes."""

from abc import abstractmethod
from collections.abc import Callable, Iterable, Mapping
from contextlib import AbstractContextManager
import ctypes
from functools import cache, cached_property, reduce
from importlib import import_module
from itertools import starmap
from os.path import relpath
from pathlib import Path
import re
from types import MappingProxyType, ModuleType
from typing import Final, NotRequired, override, Protocol, Self, TypedDict, TypeIs, Unpack
from weakref import finalize

from expression import Error, Ok, Some
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.rasters.color.processors import space_processor
from rasm.rasters.files.formats import Storage
from rasm.rasters.files.images import ImageFile, read_file
from rasm.records.faults import completed, Fault, Outcome, Reason
from rasm.records.stores import committed, content_hash
from rasm.textures.errors import TextureReason
from rasm.textures.materials.listing import Control, Field, FieldSpace, found, Image, Interface, Listing, Plane, Role, SHIPPED, Stage, Varying
from rasm.textures.materials.maps import COVERAGE, MaterialMaps, PITCH

# --- [VALUES] ---------------------------------------------------------------------------

TILE_TEXELS: Final = 2048

# --- [TYPES] ----------------------------------------------------------------------------


class _Raster(msgspec.Struct, frozen=True):
    """A shared texture that lives as long as this record."""

    address: int
    read: Callable[[], Plane]
    write: Callable[[NDArray[numpy.float32 | numpy.uint32]], None]


class _Operation(Protocol):
    """A named library symbol returning a material status."""

    @property
    def __name__(self) -> str: ...
    def __call__(self, *arguments: object) -> int: ...


class MaterialFailure(msgspec.Struct, frozen=True):
    """Native operation, status code and its name in the listing, retained as the cause of a fault."""

    operation: str
    status: int
    category: str
    message: str

    @override
    def __str__(self) -> str:
        return f"{self.operation} ({self.category}) {self.message}"


class Surface(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True, weakref=True):
    """What a bake evaluates, formed in code or read from a design."""

    library: "MaterialLibrary"

    @property
    @abstractmethod
    def stages(self) -> tuple[Stage, ...]:
        """Stages in the order they form the surface."""

    @cached_property
    def substance(self) -> Stage:
        """The last stage that forms a substance."""
        stages = self.stages
        return next((stage for stage in reversed(stages) if stage.role is Role.SUBSTANCE), stages[-1])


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

    @property
    def order(self) -> tuple[Self, ...]:
        """Every material this one is formed from, each once and after those it stands on, itself last."""
        pending, ordered = [self], dict[Self, None]()
        while pending:
            node = pending[-1]
            match next((base for base in (node.before, node.second) if base is not None and base not in ordered), None):
                case None:
                    ordered[pending.pop()] = None
                case base:
                    pending.append(base)
        return tuple(ordered)

    @cached_property
    def _values(self) -> tuple[tuple[Control, object], ...]:
        return tuple((control, control.held(self.controls)) for control in self.stage.controls)

    @cached_property
    def record(self) -> NDArray[numpy.void]:
        """Control bytes in shader layout, starting each varying control at its lower end."""
        record = numpy.zeros((), self.stage.layout)
        record[()] = tuple(value.least if _is_varying(value) else value for _, value in self._values)
        record.flags.writeable = False
        return record

    @cached_property
    def varying(self) -> tuple[tuple[Control, Varying], ...]:
        """Controls driven by fields, in the order used by the native graph."""
        return tuple((control, value) for control, value in self._values if _is_varying(value))

    @cached_property
    def images(self) -> Mapping[tuple[int, int], tuple[Plane | str, bool]]:
        """Image sources and their color interpretation by node and varying control, in graph order."""
        return {(node, varying): (value.field.image, control.color) for node, held in enumerate(self.order) for varying, (control, value) in enumerate(held.varying) if isinstance(value.field, Image)}

    @property
    @override
    def stages(self) -> tuple[Stage, ...]:
        return tuple(held.stage for held in self.order)

    @property
    def formed(self) -> Self:
        """The material without the wear on top of it."""
        surface = self
        while surface.before is not None and surface.stage.role is Role.WEAR:
            surface = surface.before
        return surface


# --- [DESIGNS]


class _Document(TypedDict):
    """Canonical design text, with stage and field members supplied by the shader listing."""

    formed: list[dict[str, object]]
    weathered: NotRequired[list[dict[str, object]]]
    fields: NotRequired[dict[str, dict[str, object]]]
    source: NotRequired[str]


class Step(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """One stage of a design at its `place` in the text, with its values by control path, those a field drives in `varying`."""

    place: str
    stage: Stage
    base: str | None
    values: Mapping[str, tuple[float, ...]]
    varying: frozenset[str]
    name: str | None = None
    before: int | None = None
    second: int | None = None

    @cached_property
    def position(self) -> tuple[str, int]:
        """Enclosing chain and index within it, independent of the native graph order."""
        chain, _, index = self.place.rpartition("[")
        return chain, int(index.removesuffix("]"))

    @property
    def top_level(self) -> bool:
        """Whether this stage belongs to the final surface and can end the relief pass."""
        return "." not in self.place

    @cached_property
    def changed(self) -> frozenset[str]:
        """Controls that differ from the preset the stage stands on."""
        stated = self.stage.bases[self.base].values if self.base is not None else {}
        return self.varying | {control.path for control in self.stage.controls if self.values[control.path] != tuple(map(control.number, stated.get(control.path, (0,) * control.lanes)))}


class Design(Surface, frozen=True, kw_only=True, eq=False):
    """A material as a document that states every value, so tuning a preset leaves it as it is.

    The library alone reads and changes `text`. Images are paths relative to `folder`, and `handle`
    is the native design.
    """

    text: str
    folder: Path
    steps: tuple[Step, ...]
    handle: ctypes.c_void_p
    formation: int
    images: tuple[tuple[str, bool], ...]
    embedded: Mapping[str, Plane] = MappingProxyType({})

    @cached_property
    def _document(self) -> _Document:
        return msgspec.json.decode(self.text, type=_Document)

    @property
    def fields(self) -> Mapping[str, Mapping[str, object]]:
        """Shared fields by their names in the design."""
        return self._document.get("fields", {})

    @property
    @override
    def stages(self) -> tuple[Stage, ...]:
        return tuple(step.stage for step in self.steps)

    def value(self, place: str, /) -> object:
        """Reads a document value by its edit path, including named and indexed members."""

        def descend(parent: object, key: str, /) -> object:
            match parent:
                case dict():
                    return parent.get(key)
                case list() if key.startswith("["):
                    index = int(key[1:-1])
                    return parent[index] if index < len(parent) else None
                case list():
                    return next((item for item in parent if isinstance(item, dict) and item.get("name") == key), None)
                case _:
                    return None

        return reduce(descend, re.findall(r"[^.\[\]]+|\[\d+\]", place), self._document)

    def names_before(self, place: str, /) -> tuple[str, ...]:
        """Named results available before a stage or when appending to its chain."""
        stop = next((index for index, step in enumerate(self.steps) if step.place == place), None)
        if stop is None:
            stop = max((index + 1 for index, step in enumerate(self.steps) if step.position[0] == place), default=self.formation)
        return tuple(step.name for step in self.steps[:stop] if step.name is not None)

    def edited(self, changes: Mapping[str, object], /) -> Outcome["Design"]:
        """Applies document paths in order, using the native editor for references, presets and resets.

        For example, `{"formed[0].pointing.joint.depth": 0.002}` sets a depth in meters.
        A value of `None` removes the entry or restores its preset value.

        Returns:
            The edited design or a fault at the first refused change.
        """
        return self.library.revised(self, changes)

    def moved(self, place: str, offset: int, /) -> Outcome["Design"]:
        """Moves a stage within its chain, preserving the relative order of its siblings."""
        step = next((step for step in self.steps if step.place == place), None)
        if step is None:
            return Error(Fault.of(Reason.ABSENT, place, member="stage"))
        chain, index = step.position
        siblings = self.value(chain)
        if not isinstance(siblings, list):
            return Error(Fault.of(Reason.ABSENT, place, member="stage chain"))
        others = siblings[:index] + siblings[index + 1 :]
        target = min(max(index + offset, 0), len(others))
        return self.edited({chain: (*others[:target], siblings[index], *others[target:])})

    def measured_after(self, place: str, /) -> Outcome["Design"]:
        """Measures relief after a stage on the final surface, retaining nested chains and image bindings."""
        order = tuple(step.place for step in self.steps if step.top_level)
        if place not in order:
            return Error(Fault.of(Reason.OUTSIDE, place, member="a stage on the final surface"))
        boundary = order.index(place) + 1
        stages = self._document["formed"] + self._document.get("weathered", [])
        text = msgspec.json.encode({**self._document, "formed": stages[:boundary], "weathered": stages[boundary:]})
        return self.library.revised(self, text)

    def written(self, path: Path, /) -> Outcome[Path]:
        """Writes the design, rebasing file references and saving supplied image planes beside it."""
        if not self.embedded and (self.folder.resolve() == path.parent.resolve() or (not self.images and not self.fields)):
            return committed(path, self.text.encode())
        colors = frozenset(image for image, color in self.images if color)

        def externalized(image: str, /) -> Outcome[tuple[str, str]]:
            pixels = self.embedded[image]
            rows, columns = pixels.shape[:2]
            lanes = pixels.size // (rows * columns)
            encoding = "lin_rec709" if image in colors else PyOpenColorIO.ROLE_DATA
            target = Path(f"{path.stem}.textures", f"{content_hash(Design, encoding, arrays=(pixels,)).hex()}.exr")
            header = OpenImageIO.ImageSpec(columns, rows, lanes, OpenImageIO.FLOAT)
            payload = ImageFile(pixels=pixels.reshape(rows, columns, lanes), colorspace=encoding, header=header)
            return payload.written(path.parent / target, Storage(), {}, _color_config(), straight=True).map(lambda _: (image, target.as_posix()))

        def written(pairs: tuple[tuple[str, str], ...], /) -> Outcome[Path]:
            relocated = dict(pairs)

            def rebase(value: object, /) -> object:
                match value:
                    case {"kind": "image", "image": str(image)} if image in relocated:
                        return {**value, "image": relocated[image]}
                    case {"kind": "image", "image": str(image)} if not Path(image).is_absolute():
                        return {**value, "image": relpath(self.folder / image, path.parent)}
                    case dict():
                        return {key: rebase(held) for key, held in value.items()}
                    case list():
                        return [rebase(held) for held in value]
                    case _:
                        return value

            body = msgspec.json.encode(rebase(self._document))
            return committed(path, msgspec.json.format(body, indent=2) + b"\n")

        return completed(map(externalized, self.embedded)).bind(written)


# --- [BAKES]


class GivenPlanes(TypedDict, total=False):
    """Geometry, weather inputs and replacements for individual relief passes.

    - `relief`: Heights in meters the first stage starts from
    - `normals`: Normal map, y up, to find those heights from
    - `sky`, `curvature`: Bent normal with visibility, and largest and smallest convexity in 1/m
    - `ground`, `runoff`: Bed, loose matter and water in meters, and direction and amount of water leaving a texel
    - `regions`: Region numbers
    - `hardness`, `supply`: Shares from 0 to 1 that slow or feed the erosion
    - `mesh`: Largest and smallest mesh convexity in 1/m, open fraction of sky, and an unused lane. These combine with the relief.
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
    mesh: Plane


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
    - `pitch`: Meters per texel, overriding the inferred metric spacing on an atlas
    - `window`: Left, top, width and height in source texels, keeping the full relief for weathering
    - `reduction`: Side of each complete square of source texels integrated into one output texel
    - `origin`, `turn`: Place in the material, the turn a quaternion x, y, z, w
    - `across`, `down`: What lies past the left and right and past the top and bottom edges
    - `overlap`, `feather`: Where a tile may be cut for stages that do not repeat, and the blend along that cut
    - `padding`: Texels every plane but coverage carries the edge of a chart past `positions`
    - `formed`: Material whose relief is measured and eroded, by default the one below all wear. A design states its own
    - `channels`: Properties to return beside the coverage, by default all a texel stores
    - `pace`: Seconds per command, share of the GPU and patience
    """

    width: float
    pitch: float
    window: tuple[int, int, int, int]
    reduction: int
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
    _structure: Callable[[str], type[ctypes.Structure]]

    @classmethod
    def open(cls, library: Path | None = None, shaders: Iterable[Path] = (), /, *, archives: Path | None = None) -> Outcome[Self]:
        """Opens the native library and shaders this package holds, or others with their listings beside them, keeping compiled pipelines in the folder `archives` between launches.

        Returns:
            Library, or a fault for an unreadable file, shaders built from another interface or a host they refuse.
        """
        native_path, paths = library or SHIPPED.with_name(f"lib{SHIPPED.stem}.dylib"), tuple(shaders) or (SHIPPED,)

        def loaded(listing: Listing, /) -> Outcome[Self]:
            try:
                native, metal, objc = ctypes.CDLL(str(native_path)), import_module("Metal"), import_module("objc")
            except (ImportError, OSError) as error:
                return Error(Fault.of(Reason.UNREADABLE, native_path, error))
            return opened(listing, native, metal, objc)

        def opened(listing: Listing, native: ctypes.CDLL, metal: ModuleType, objc: ModuleType, /) -> Outcome[Self]:
            structure = _structures(listing.interface)
            native.material_error_message_read.restype = native.material_error_place_read.restype = ctypes.c_char_p
            native.material_design_text_read.restype = native.material_design_place_read.restype = ctypes.c_char_p
            native.material_design_images_read.restype = ctypes.c_size_t
            native.material_design_graph_read.restype = native.material_program_graph_read.restype = ctypes.POINTER(structure("material_graph"))
            native.material_error_destroy.restype = native.material_design_destroy.restype = native.material_program_destroy.restype = native.material_library_destroy.restype = None
            device, handle = metal.MTLCreateSystemDefaultDevice(), ctypes.c_void_p()
            if device is None:
                return Error(Fault.of(Reason.ABSENT, "host", member="Metal device"))

            pixels = {
                ("f", 1): metal.MTLPixelFormatR32Float,
                ("f", 2): metal.MTLPixelFormatRG32Float,
                ("f", 3): metal.MTLPixelFormatRGBA32Float,
                ("f", 4): metal.MTLPixelFormatRGBA32Float,
                ("u", 1): metal.MTLPixelFormatR32Uint,
            }

            def raster(shape: tuple[int, int], scalar: str, lanes: int, /) -> _Raster:
                rows, columns = shape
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

            held = cls(listing=listing, _pool=objc.autorelease_pool, _raster=raster, _native=native, _handle=handle, _structure=structure)
            shaders = structure("material_shaders")
            sources = (shaders * len(paths))(*(shaders(path=bytes(path)) for path in paths))
            digest, address = ctypes.c_uint64(int(listing.interface.digest, 16)), ctypes.c_void_p(objc.pyobjc_id(device))
            stored = None if archives is None else bytes(archives)
            with held._pool():
                answer = held._called(native.material_library_open, native_path, digest, address, sources, ctypes.c_size_t(len(paths)), stored, ctypes.byref(handle))
            finalize(held, native.material_library_destroy, handle)
            return answer.map(lambda _: held)

        return Listing.read(path.with_suffix(".json") for path in paths).bind(loaded)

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
                read = catch(Path.read_bytes, exception=OSError)(source).map_error(lambda error: Fault.of(Reason.UNREADABLE, source, error))
                return read.bind(lambda text: self._read(text, source.parent))
            case str():
                return self._read(source.encode(), folder)
            case Material():
                image = self._structure("material_image")
                paths = {key: value if isinstance(value, str) else f"embedded/{key[0]}/{key[1]}" for key, (value, _) in source.images.items()}
                embedded = {paths[key]: value for key, (value, _) in source.images.items() if not isinstance(value, str)}
                images = (image * len(paths))(*(image(path=path.encode(), node=node, varying=varying) for (node, varying), path in paths.items()))
                graph = self._graph(source, source.formed)
                return self._designed(folder, self._native.material_design_create, self._handle, ctypes.byref(graph), images, ctypes.c_size_t(len(images)), embedded=embedded)

    def revised(self, source: Design, changes: Mapping[str, object] | bytes, /) -> Outcome[Design]:
        """Applies ordered path edits or a complete JSON document, retaining the source folder and embedded images."""
        if isinstance(changes, bytes):
            return self._read(changes, source.folder, source.embedded)

        def edit(design: Design, place: str, /) -> Outcome[Design]:
            value = changes[place]
            stated = None if value is None else msgspec.json.encode(value)
            return self._designed(source.folder, self._native.material_design_edit, design.handle, place.encode(), stated, embedded=source.embedded)

        return reduce(lambda current, place: current.bind(lambda design: edit(design, place)), changes, Ok(source))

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
        if positions is None:
            rows, columns = (texels, texels) if isinstance(texels, int) else texels
            texel = options.get("pitch", options.get("width", material.substance.width) / columns)
            edge = "periodic"
        else:
            rows, columns = positions.shape[:2]
            texel = options["pitch"] if "pitch" in options else texel_pitch(positions, charts)
            edge = "clamp"
        span = texel * min(rows, columns)
        left, top, width, height = options.get("window", (0, 0, columns, rows))
        reduction = options.get("reduction", 1) or 1
        shape = height // reduction, width // reduction
        properties = {name: found(self.listing.channels, name, "listing") for name in (*options.get("channels", self.listing.stored), COVERAGE)}
        wraps = self.listing.interface.cases["metal_wrap_mode_code"]

        def baked(program: ctypes.c_void_p, rasters: dict[int, _Raster], /) -> Outcome[MaterialMaps]:
            graph = self._native.material_program_graph_read(program).contents
            searched: ReliefPasses = {"exposure": {}, "finest": span / 1024.0} if 0 < graph.formed < graph.count else {}
            outputs = {name: self._held(rasters, shape, "f", channel.lanes).address for name, channel in properties.items()}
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
                        "overlap": options.get("overlap", span / 8.0 if positions is None else 0.0),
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
                    "first": {"x": left, "y": top},
                    "reduction": reduction,
                },
                rasters,
            )
            return self._called(self._native.material_program_bake, material.substance.name, program, ctypes.byref(record)).map(
                lambda _: MaterialMaps.of(self.listing, ((name, rasters.pop(address).read()) for name, address in outputs.items()), metadata={PITCH: str(texel * reduction)})
            )

        return self._formed(material, options.get("formed"), baked)

    def sample(self, material: Material | Design, points: Plane, channel: str, /, *, footprint: float) -> Outcome[Plane]:
        """Evaluates the property `channel` of a material or design at `(count, 3)` points in meters, each covering `footprint` meters.

        Returns:
            `(count, lanes)` values, or a fault naming what was refused.
        """
        listed = found(self.listing.channels, channel, "listing")
        places = numpy.ascontiguousarray(points, numpy.float32).reshape(len(points), 3)

        def sampled(program: ctypes.c_void_p, _rasters: dict[int, _Raster], /) -> Outcome[Plane]:
            values = numpy.empty((len(places), 4), numpy.float32)
            arguments = (places.ctypes, ctypes.c_size_t(len(places)), ctypes.c_float(footprint), ctypes.c_uint32(listed.property), values.ctypes)
            return self._called(self._native.material_program_sample, material.substance.name, program, *arguments).map(lambda _: values[:, : listed.lanes])

        return self._formed(material, None, sampled)

    # --- [GRAPHS]

    def _formed[T](self, material: Material | Design, relief: Material | None, use: Callable[[ctypes.c_void_p, dict[int, _Raster]], Outcome[T]], /) -> Outcome[T]:
        """Lends a compiled program, and after a command that never ended keeps every texture it may still write."""
        program, rasters = ctypes.c_void_p(), dict[int, _Raster]()

        @cache
        def loaded(path: Path, /, *, color: bool) -> Outcome[int]:
            return picture(path, color=color).map(lambda plane: self._uploaded(plane, rasters))

        def texture(binding: tuple[str | Plane, bool], /) -> Outcome[int]:
            source, color = binding
            if isinstance(material, Design) and isinstance(source, str):
                source = material.embedded.get(source, str(material.folder / source))
            return loaded(Path(source), color=color) if isinstance(source, str) else Ok(self._uploaded(source, rasters))

        def compiled(addresses: tuple[int, ...], /) -> Outcome[None]:
            subject = material.substance.name
            match material:
                case Design():
                    textures = (ctypes.c_void_p * len(addresses))(*addresses)
                    return self._called(self._native.material_program_create_design, subject, self._handle, material.handle, textures, ctypes.c_size_t(len(textures)), ctypes.byref(program))
                case Material():
                    graph = self._graph(material, relief or material.formed, dict(zip(material.images, addresses, strict=True)))
                    return self._called(self._native.material_program_create, subject, self._handle, ctypes.byref(graph), ctypes.byref(program))

        with self._pool():
            images = material.images if isinstance(material, Design) else material.images.values()
            try:
                outcome = completed(map(texture, images)).bind(compiled).bind(lambda _: use(program, rasters))
            finally:
                self._native.material_program_destroy(program)
        if isinstance(outcome, Error) and any(fault.reason is TextureReason.STALLED for fault in outcome.error):
            finalize(self, rasters.clear)
        return outcome

    def _graph(self, material: Material, relief: Material, textures: Mapping[tuple[int, int], int] = MappingProxyType({}), /) -> ctypes.Structure:
        order = material.order
        place = {held: index for index, held in enumerate((None, *order))}
        if relief not in place:
            raise LookupError(f"{material.stage.name} stands on no such {relief.stage.name}")
        nodes = tuple(self._node(held, place, textures) for held in order)
        return self._record("material_graph", {"nodes": nodes, "count": len(nodes), "formed": place[relief]}, {})

    def _node(self, material: Material, place: Mapping[Material | None, int], textures: Mapping[tuple[int, int], int], /) -> Mapping[str, object]:
        cases, stage = self.listing.interface.cases, material.stage
        varying = tuple(
            {
                "least": _spread(control, value.least),
                "most": _spread(control, value.most),
                "offset": control.offset,
                "lanes": control.lanes,
                "scalar": cases["material_scalar"][control.scalar],
                "field": {
                    "kind": cases["material_field_kind"][value.kind],
                    "image": textures.get((place[material] - 1, index)),
                    "curve": {"knots": tuple({"share": share, "taken": taken} for share, taken in value.curve), "count": len(value.curve)},
                    **{name: held for name, held in msgspec.structs.asdict(value.field).items() if name != "image"},
                },
            }
            for index, (control, value) in enumerate(material.varying)
        )
        return {
            "stage": stage.name.encode(),
            "record": material.record.ctypes.data,
            "size": stage.size,
            "varying": varying,
            "varying_count": len(varying),
            "before": place[material.before],
            "second": place[material.second],
            "base": material.base.encode() if material.base is not None else None,
        }

    # --- [DESIGNS]

    def _read(self, text: bytes, folder: Path, embedded: Mapping[str, Plane] = MappingProxyType({}), /) -> Outcome[Design]:
        return self._designed(folder, self._native.material_design_read, self._handle, text, ctypes.c_size_t(len(text)), embedded=embedded)

    def _designed(self, folder: Path, act: _Operation, /, *arguments: object, embedded: Mapping[str, Plane] = MappingProxyType({})) -> Outcome[Design]:
        """Opens the immutable design a native call makes without reading its image files."""
        native, handle = self._native, ctypes.c_void_p()
        widths = {code: numpy.dtype(name).itemsize for name, code in self.listing.interface.cases["material_scalar"].items()}

        def span(field: ctypes.Structure, /) -> tuple[int, int]:
            return field.offset, field.offset + field.lanes * widths[field.scalar]

        def step(index: int, node: ctypes.Structure, /) -> Step:
            stage = self.listing.stages[node.stage.decode().removeprefix("material_")]
            record = numpy.frombuffer(ctypes.string_at(node.record, stage.size), stage.layout)[0]
            driven = tuple(map(span, node.varying[: node.varying_count])) if node.varying_count else ()
            return Step(
                place=native.material_design_place_read(handle, ctypes.c_size_t(index)).decode(),
                stage=stage,
                base=node.base.decode() if node.base else None,
                values={control.path: tuple(map(control.number, record[control.path])) for control in stage.controls},
                varying=frozenset(control.path for control in stage.controls if any(starmap(control.overlaps, driven))),
                name=node.name.decode() if node.name else None,
                before=node.before - 1 if node.before else None,
                second=node.second - 1 if node.second else None,
            )

        def opened(_: None, /) -> Design:
            finalize(handle, native.material_design_destroy, ctypes.c_void_p(handle.value))
            graph = native.material_design_graph_read(handle).contents
            text = native.material_design_text_read(handle).decode()
            steps = tuple(starmap(step, enumerate(graph.nodes[: graph.count])))
            images = ctypes.POINTER(self._structure("material_image"))()
            count = native.material_design_images_read(handle, ctypes.byref(images))
            bindings = tuple(
                (image.path.decode(), any(control.color and control.overlaps(*bounds) for control in steps[image.node].stage.controls))
                for image in (images[index] for index in range(count))
                for bounds in (span(graph.nodes[image.node].varying[image.varying]),)
            )
            kept = {path: embedded[path] for path, _ in bindings if path in embedded}
            return Design(library=self, text=text, folder=folder, steps=steps, handle=handle, formation=graph.formed, images=bindings, embedded=MappingProxyType(kept))

        with self._pool():
            return self._called(act, "design", *arguments, ctypes.byref(handle)).map(opened)

    # --- [NATIVE]

    def _record(self, kind: str, values: Mapping[str, object], rasters: dict[int, _Raster], /) -> ctypes.Structure:
        """Builds a native record by member, which keeps the memory its pointers reach, its textures held in `rasters`."""
        members = self.listing.interface.records[kind].members

        def stored(member: Field, value: object, /) -> object:
            match value:
                case numpy.ndarray():
                    return self._uploaded(value, rasters)
                case FieldSpace():
                    return self.listing.interface.cases["material_field_space"][value]
                case Mapping():
                    record = self._record(member.type, {str(name): held for name, held in value.items()}, rasters)
                    return ctypes.pointer(record) if member.pointer else record
                case str() if member.name == "property":
                    return found(self.listing.channels, value, "listing").property
                case tuple() if member.type in self.listing.interface.records:
                    return (self._structure(member.type) * (len(value) if member.pointer else member.count))(
                        *(self._record(member.type, {str(name): held for name, held in item.items()}, rasters) for item in value if isinstance(item, Mapping))
                    )
                case _:
                    return value

        return self._structure(kind)(**{name: stored(found(members, name, kind), value) for name, value in values.items()})

    def _called(self, function: _Operation, subject: object, /, *arguments: object) -> Outcome[None]:
        failure = ctypes.c_void_p()
        statuses = self.listing.interface.cases["material_status"]
        status = function(*arguments, ctypes.byref(failure))
        if status == statuses["done"]:
            return Ok(None)
        try:
            message, place = (read(failure).decode() for read in (self._native.material_error_message_read, self._native.material_error_place_read))
        finally:
            self._native.material_error_destroy(failure)
        reason = TextureReason.STALLED if status == statuses["stalled"] else Reason.FAILED
        category = next(name for name, code in statuses.items() if code == status)
        return Error(Fault.of(reason, subject, MaterialFailure(function.__name__, status, category, message), member=place or None))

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


@cache
def _color_config() -> PyOpenColorIO.Config:
    return PyOpenColorIO.Config.CreateFromBuiltinConfig("cg-config-latest")


def picture(path: Path, /, *, color: bool) -> Outcome[Plane]:
    """Reads an image as a plane, converted to linear Rec.709 where it holds a color and as stored where it holds data."""
    config = _color_config()

    def converted(image: ImageFile, /) -> Outcome[Plane]:
        return space_processor(config, image.colorspace, "lin_rec709").map(lambda cpu: image.transformed(cpu, "lin_rec709", straight=True).pixels)

    if not color:
        return read_file(path, config, colorspace=Some(PyOpenColorIO.ROLE_DATA)).map(lambda image: image.pixels)
    options = OpenImageIO.ImageSpec()
    options.attribute("oiio:UnassociatedAlpha", 1)
    return read_file(path, config, options=Some(options)).bind(converted)


def _is_varying(value: object, /) -> TypeIs[Varying]:
    return isinstance(value, Varying)


def _spread(control: Control, value: object, /) -> tuple[float, ...]:
    return tuple(numpy.broadcast_to(numpy.asarray(value), (control.lanes,)).tolist())


def texel_pitch(positions: Plane, charts: NDArray[numpy.uint32] | None, /) -> float:
    """Measures the usual distance in meters between neighboring texels of one chart."""
    coverage = positions[..., 3] > 0.0
    numbers = coverage if charts is None else numpy.where(coverage, charts.reshape(coverage.shape), 0)
    steps = numpy.concatenate(
        tuple(
            numpy.linalg.vector_norm(numpy.diff(points, axis=0), axis=-1)[(chart[1:] == chart[:-1]) & (chart[1:] > 0)]
            for points, chart in ((positions[..., :3], numbers), (positions[..., :3].swapaxes(0, 1), numbers.T))
        )
    )
    usable = steps[numpy.isfinite(steps) & (steps > 0.0)]
    return float(numpy.median(usable)) if usable.size else 0.0


def _structures(interface: Interface, /) -> Callable[[str], type[ctypes.Structure]]:

    def member(field: Field, /) -> object:
        match field.type:
            case "char":
                return ctypes.c_char_p
            case "void":
                return ctypes.c_void_p
            case "size":
                kind = ctypes.c_size_t
            case name:
                kind = structure(name) if name in interface.records else numpy.ctypeslib.as_ctypes_type(name)
        return ctypes.POINTER(kind) if field.pointer else kind * field.count if field.count > 1 else kind

    @cache
    def structure(name: str, /) -> type[ctypes.Structure]:
        return type(name, (ctypes.Structure,), {"_fields_": [(field.name, member(field)) for field in interface.records[name].fields]})

    return structure


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["TILE_TEXELS", "Design", "GivenPlanes", "Material", "MaterialBake", "MaterialFailure", "MaterialLibrary", "ReliefPasses", "Step", "Surface", "picture", "texel_pitch"]
