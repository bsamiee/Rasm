"""Materials baked over an object in memory or in files, and baked maps shown on one."""

from collections.abc import Callable, Collection, Generator, Iterable, Mapping
from contextlib import ExitStack
from fnmatch import fnmatchcase
from functools import partial
from itertools import chain, starmap
import math
from pathlib import Path
from typing import Literal, Self, Unpack

import bpy
from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray
from scipy.ndimage import gaussian_filter
from typing_extensions import TypedDict

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.evaluation.geometry import evaluated_mesh
from rasm.datablocks.ids.blocks import build_id, copy_id
from rasm.datablocks.rna.values import length_scale
from rasm.datablocks.rna.writes import write
from rasm.image_data.pixels import write_pixels
from rasm.image_data.settings import ImageSettings
from rasm.materials.baking.positions import SurfaceDomain, SurfaceSpace, UnwrappedObject
from rasm.materials.slots import assign_material
from rasm.materials.surfaces.fields import REFERENCE_WHITE, SurfaceFields
from rasm.materials.surfaces.outputs import install_surface
from rasm.materials.surfaces.subdivision import subdivided
from rasm.materials.texture_maps.sampling import ImagePlane
from rasm.nodes.trees.editing import emptied
from rasm.records.faults import accumulated, combined, completed, Fault, Outcome, Reason
from rasm.records.hashes import content_hash, ContentHash
from rasm.records.progress import chained, portion, run_steps
from rasm.records.transactions import commit, unwrap
from rasm.textures.materials.designs import Design
from rasm.textures.materials.listing import Channel, Plane
from rasm.textures.materials.maps import COVERAGE, MaterialFile, MaterialMaps, Window
from rasm.textures.materials.programs import Raster, RasterOptions, Tile

# --- [TYPES] ----------------------------------------------------------------------------


class PlacedDesign(msgspec.Struct, frozen=True, eq=False):
    """A design and how it lies on the object that wears it."""

    design: Design
    options: RasterOptions = msgspec.field(default_factory=RasterOptions)


type Surface = PlacedDesign | MaterialMaps | Callable[[SurfaceDomain], Outcome[PlacedDesign | MaterialMaps]]
"""What one material slot forms: a placed design, maps of the texels, or either made for a tile, as a design whose controls follow what is painted there."""


type _Formed = tuple[tuple[frozenset[int], PlacedDesign | MaterialMaps], ...]


class BakeSettings(msgspec.Struct, frozen=True, kw_only=True):
    """How materials are sampled over an object.

    - `uv_map`: UV layer of the evaluated mesh, the active one where blank
    - `space`: Axes the material is patterned in
    - `texels`: Side of the image of a tile, or its rows and columns
    - `pitch`: Meters between texels, measured on the mesh where unstated
    - `padding`: Texels within which the gutter takes the value of the nearest chart. Past them it takes that of any chart nearby
    - `surroundings`: Meters within which the object and the scene shelter a texel, `None` for a bare object
    - `subdivided`: Whether the object divides to two texels when it renders, so relief shows in its outline
    """

    uv_map: str = ""
    space: SurfaceSpace = SurfaceSpace.OBJECT
    texels: int | tuple[int, int] = Tile().shape
    pitch: float | None = None
    padding: int = 8
    surroundings: float | None = None
    subdivided: bool = False

    @property
    def shape(self) -> tuple[int, int]:
        """Rows and columns of one UDIM tile."""
        return (self.texels, self.texels) if isinstance(self.texels, int) else self.texels

    @property
    def draft(self) -> Self:
        """Reduces the working resolution while keeping the physical width fixed."""
        rows, columns = self.shape
        width = max(1, columns // 4)
        pitch = self.pitch * columns / width if self.pitch is not None else None
        return msgspec.structs.replace(self, texels=(max(1, round(rows * width / columns)), width), pitch=pitch, padding=math.ceil(self.padding / 4))

    def unwrapped(self, context: bpy.types.Context, receiver: bpy.types.Object, /, *, attributes: Iterable[str] = (), excluded: Iterable[bpy.types.Object] = ()) -> Outcome[UnwrappedObject]:
        """Reads an object as it renders with the attributes painted on it, to bake any of its tiles at any size until its mesh changes."""
        return UnwrappedObject.read(context, receiver, uv_map=self.uv_map, space=self.space, reach=self.surroundings, attributes=attributes, excluded=excluded)

    # --- [TILES]

    def raster(self, domain: SurfaceDomain, surfaces: Mapping[int, Surface], /) -> Outcome[Raster]:
        """Lays the surface of each material slot, by its index, over the texels of one tile. Slots without one stay uncovered.

        Returns:
            One surface that reads every slot where it lies alone, or a fault naming what a slot refused.
        """
        return _formed(domain, surfaces).bind(partial(self._laid, domain))

    def _laid(self, domain: SurfaceDomain, formed: _Formed, /) -> Outcome[Raster]:
        pitch = domain.pitch if self.pitch is None else self.pitch

        def laid(slots: frozenset[int], surface: PlacedDesign | MaterialMaps, /) -> Outcome[tuple[frozenset[int], Raster]]:
            match surface:
                case PlacedDesign(design, options):
                    raster = design.program().bind(lambda program: program.raster(domain.atlas(slots, self.pitch), **options))
                case MaterialMaps():
                    raster = _held(surface, domain, pitch)
            return raster.map(lambda held: (slots, held))

        def joined(parts: tuple[tuple[frozenset[int], Raster], ...], /) -> Outcome[Raster]:
            if not parts:
                return Error(Fault.of(Reason.ABSENT, domain.receiver, member=f"a surface for the material slots of tile {domain.corner}"))
            return Ok(Raster(listing=parts[0][1].listing, shape=domain.shape, texel=pitch, uv_map=domain.uv_map, read=partial(_joined, domain, parts, self.padding)))

        return completed(starmap(laid, formed)).bind(joined)

    def bake(self, domain: SurfaceDomain, surfaces: Mapping[int, Surface], /, *, channels: Iterable[str] | None = None) -> Outcome[MaterialMaps]:
        """Forms the surfaces of one tile whole in memory without stopping."""
        return run_steps(self.forming(domain, surfaces, channels=channels))

    def forming(
        self, domain: SurfaceDomain, surfaces: Mapping[int, Surface], /, *, channels: Iterable[str] | None = None, window: Window | None = None
    ) -> Generator[float, None, Outcome[MaterialMaps]]:
        """Forms the surfaces of one tile in memory, whole or in one window.

        Returns:
            One set of maps on the UV layer of the domain, or a fault naming what a slot refused.

        Yields:
            Share done.
        """
        match self.raster(domain, surfaces):
            case Ok(raster):
                return (yield from self._read(raster, channels, window))
            case Error(faults):
                return Error(faults)

    def _read(self, raster: Raster, channels: Iterable[str] | None, window: Window | None, /) -> Generator[float, None, Outcome[MaterialMaps]]:
        maps = yield from raster.reading(channels, window=window)
        return maps.map(lambda held: msgspec.structs.replace(held, edge=2.0 * raster.texel if self.subdivided and raster.texel > 0.0 else None))

    # --- [OBJECTS]

    def baking(
        self, unwrapped: UnwrappedObject, surfaces: Mapping[int, Surface], folder: Path, /, *, name: str, tiles: Collection[int] | None = None, channels: Iterable[str] | None = None
    ) -> Generator[float, None, Outcome[Mapping[int, MaterialFile]]]:
        """Bakes the UDIM tiles of an object, all or those chosen, each to the file `<name>.<tile>.exr` in `folder`.

        A tile stays as it is where its file states the same designs, mesh, paint and settings, so one
        change forms again only the tiles it reaches, and a stopped bake goes on from the tile it was in.
        Properties are formed for about four million texels at once.

        Returns:
            Every tile of the object that has a file, or the fault of the first that failed, with the tiles before it finished.

        Yields:
            Share done.
        """
        worn = {tile: slots for tile, slots in unwrapped.tiles.items() if not slots.isdisjoint(surfaces)}
        strays = tuple(tile for tile in tiles or () if tile not in worn)
        if strays or not worn:
            return Error(
                Fault.of(Reason.OUTSIDE, unwrapped.receiver, strays or tuple(surfaces), member=f"tiles {tuple(worn)} and slots {tuple(frozenset(chain.from_iterable(unwrapped.tiles.values())))}")
            )
        names, wanted = None if channels is None else tuple(channels), tuple(tile for tile in worn if tiles is None or tile in tiles)
        files = {tile: folder / f"{name}.{tile}.exr" for tile in worn}
        for index, tile in enumerate(wanted):
            baked = yield from portion(self._baked(unwrapped, tile, surfaces, files[tile], names), start=index / len(wanted), share=1.0 / len(wanted))
            if isinstance(baked, Error):
                return baked
        found = completed(MaterialFile.read(path).map(lambda file, tile=tile: (tile, file)) for tile, path in files.items() if path.is_file())
        return found.map(dict[int, MaterialFile])

    def _baked(self, unwrapped: UnwrappedObject, tile: int, surfaces: Mapping[int, Surface], path: Path, channels: tuple[str, ...] | None, /) -> Generator[float, None, Outcome[Path]]:
        """Bakes one tile to its file, or leaves the file of the same bake."""
        prior = MaterialFile.read(path).map(lambda file: file.source).default_value("") if path.is_file() else ""
        stated = self._identity(unwrapped, tile, surfaces, channels) if prior else Ok("")
        if isinstance(stated, Error) or (prior and stated.ok == prior):
            return stated.map(lambda _: path)

        def written(domain: SurfaceDomain, /) -> Generator[float, None, Outcome[Path]]:
            formed = _formed(domain, surfaces)
            stated = formed.bind(lambda rows: Ok("") if any(isinstance(surface, MaterialMaps) for _, surface in rows) else self._identity(unwrapped, tile, surfaces, channels))
            match combined(formed.bind(partial(self._laid, domain)), stated).outcome:
                case Ok((raster, identity)):
                    return (yield from MaterialMaps.stream(path, self.shape, partial(self._read, raster, channels), identity=identity))
                case Error(faults):
                    return Error(faults)

        return (yield from chained(unwrapped.measuring(tile, self.shape), written, share=0.25))

    def _identity(self, unwrapped: UnwrappedObject, tile: int, surfaces: Mapping[int, Surface], channels: tuple[str, ...] | None, /) -> Outcome[str]:
        """Tells a bake of one tile from any other before a texel is measured, blank where a slot holds maps, which state no source."""

        def named(slots: frozenset[int], formed: PlacedDesign | MaterialMaps, /) -> Outcome[tuple[tuple[int, ...], object, ContentHash] | None]:
            match formed:
                case PlacedDesign(design, options):
                    return design.identity().map(lambda held: (tuple(sorted(slots)), _plain(options), held))
                case MaterialMaps():
                    return Ok(None)

        def whole(rows: tuple[tuple[tuple[int, ...], object, ContentHash] | None, ...], /) -> str:
            return "" if None in rows else content_hash(BakeSettings, self, channels, rows, unwrapped.identity(tile)).hex()

        return _formed(unwrapped.blank(tile), surfaces).bind(lambda formed: accumulated(starmap(named, formed))).map(whole)


class ShownMaps(msgspec.Struct, frozen=True, eq=False):
    """Materials that show a bake.

    - `materials`: Material of each slot that shows it
    - `apart`: Materials other objects keep as they were, each with the copy this object wears in its place
    """

    materials: Mapping[int, bpy.types.Material]
    apart: Mapping[bpy.types.Material, bpy.types.Material]


class ShowOptions(TypedDict, total=False, closed=True):
    """Where a bake shows on an object.

    - `slots`: Slots that show it, by default the active one
    - `into`: Material all of them wear then, or the name of a new one. Without it each slot keeps its own, and an empty one gets a new material
    - `shared`: Whether a material changes for every object that wears it. By default this object gets a copy of its own where others wear it too
    - `uv_map`: UV layer the maps follow in place of the one they were baked on
    - `white_luminance`: Emission in cd/m² that renders as 1.0
    - `namespace`: Owner of the nodes and modifiers this places
    """

    slots: Iterable[int]
    into: bpy.types.Material | str
    shared: bool
    uv_map: str
    white_luminance: float
    namespace: str


# --- [OPERATIONS] -----------------------------------------------------------------------


def install_maps(context: bpy.types.Context, maps: MaterialMaps, receiver: bpy.types.Object | None = None, /, *, name: str, packed: bool = True, **options: Unpack[ShowOptions]) -> Outcome[ShownMaps]:
    """Shows baked maps on an object through images the .blend file holds.

    Maps on a UV layer follow it, and a tile repeats over it. Relief the maps want in the outline goes
    to the mesh, which divides when it renders, and the rest to shading. With `packed` off the images live
    in this session alone, and the next maps of the same `name` go into the same images, as a preview that
    follows a control does several times a minute.

    Returns:
        The materials, or a fault with every slot, modifier and material as it was.
    """
    made = bpy_call(
        name,
        SurfaceFields.from_maps,
        maps,
        uv_map=options.get("uv_map", ""),
        name=name,
        white_luminance=options.get("white_luminance", REFERENCE_WHITE),
        padding=0,
        geometry_m=0.0 if maps.edge is None else _carried(maps),
        image=(lambda plane, _: plane) if packed else _session_image,
    )
    return made.bind(lambda fields: _shown(context, receiver, fields, maps.edge, name, options))


def install_tiles(
    context: bpy.types.Context, files: Mapping[int, MaterialFile], receiver: bpy.types.Object, /, *, name: str, folder: Path | None = None, **options: Unpack[ShowOptions]
) -> Generator[float, None, Outcome[ShownMaps]]:
    """Shows baked UDIM tiles on an object through image files, written to `folder` or beside the bake.

    An image file is written anew only where its tile changed, and images that show one already read it again.

    Returns:
        The materials, or a fault with every slot, modifier and material as it was.

    Yields:
        Share done.
    """
    edges = tuple(file.summary.edge for file in files.values() if file.summary.edge is not None)
    tiles = SurfaceFields.from_tiles(
        files,
        next(file.file.path.parent for file in files.values()) if folder is None else folder,
        name=name,
        uv_map=options.get("uv_map", ""),
        white_luminance=options.get("white_luminance", REFERENCE_WHITE),
        relief=(lambda file: file.maps(("height", "coat_height")).map(_carried)) if edges else None,
    )

    def shown(fields: SurfaceFields, written: frozenset[Path], /) -> Outcome[ShownMaps]:
        placed = _shown(context, receiver, fields, min(edges, default=None), name, options)
        return placed.bind(lambda held: bpy_call(receiver, _reread, written).map(lambda _: held))

    made = yield from tiles
    return made.bind(lambda held: shown(*held))


def _shown(context: bpy.types.Context, receiver: bpy.types.Object | None, fields: SurfaceFields, edge: float | None, name: str, options: ShowOptions, /) -> Outcome[ShownMaps]:
    """Puts one surface on the chosen slots of an object, all of them or none."""
    if (scene := context.scene) is None:
        return Error(Fault.of(Reason.ABSENT, context, member="scene"))
    unit, namespace, into = length_scale(scene.unit_settings), options.get("namespace", __name__), options.get("into")
    terms = fields.outputs(unit)

    def surfaced(scope: ExitStack, material: bpy.types.Material, /) -> Outcome[bpy.types.Material]:
        method: Literal["BUMP", "BOTH"] = "BUMP" if edge is None else "BOTH"
        installed = install_surface(material, terms["surface"], namespace, displacement=terms["displacement"], thickness=terms.get("thickness"), method=method, scope=scope)
        return installed if receiver is None else installed.bind(lambda held: subdivided(receiver, held, edge, namespace, meters_per_unit=unit, scope=scope).map(lambda _: held))

    def worn(scope: ExitStack, material: bpy.types.Material | None, slots: tuple[int, ...], /) -> Outcome[tuple[bpy.types.Material | None, bpy.types.Material, tuple[int, ...]]]:
        if material is None:
            made = build_id(bpy_call(name, bpy.data.materials.new, into if isinstance(into, str) else name), emptied, scope)
        elif material.library is not None or (receiver is not None and not options.get("shared", False) and _others(material, receiver)):
            made = build_id(copy_id(material), Ok, scope)
        else:
            made = Ok(material)
        placed = made if receiver is None else made.bind(lambda held: _assigned(scope, receiver, slots, held).map(lambda _: held))
        return placed.bind(partial(surfaced, scope)).map(lambda held: (material, held, slots))

    def answered(rows: tuple[tuple[bpy.types.Material | None, bpy.types.Material, tuple[int, ...]], ...], /) -> ShownMaps:
        return ShownMaps(materials={slot: held for _, held, slots in rows for slot in slots}, apart={prior: held for prior, held, _ in rows if prior is not None and prior != held})

    with ExitStack() as rollback:
        chosen = Ok((0,)) if receiver is None else _receiving(context, receiver, fields.uv_map, options.get("slots"))
        targets = chosen.map(lambda slots: {(into if isinstance(into, bpy.types.Material) else None): slots} if receiver is None or into is not None else _worn_materials(receiver, slots))
        return commit(targets.bind(lambda held: completed(worn(rollback, material, slots) for material, slots in held.items())).map(answered), rollback)


# --- [SLOTS]


def _receiving(context: bpy.types.Context, receiver: bpy.types.Object, uv_map: str, slots: Iterable[int] | None, /) -> Outcome[tuple[int, ...]]:
    """Finds the slots that take a bake, on an object whose evaluated mesh has the UV layer it follows."""
    count = len(receiver.material_slots)
    chosen = ((receiver.active_material_index or 0) if count else 0,) if slots is None else tuple(dict.fromkeys(slots))
    beyond = tuple(slot for slot in chosen if slot >= max(count, 1))
    if beyond:
        return Error(Fault.of(Reason.OUTSIDE, receiver, beyond, member=f"its own {count} material slots, as others come from a modifier"))
    with evaluated_mesh(receiver, context.evaluated_depsgraph_get()) as mesh:
        return mesh.bind(lambda held: Error(Fault.of(Reason.ABSENT, receiver, member=uv_map)) if uv_map and uv_map not in held.uv_layers else Ok(chosen))


def _worn_materials(receiver: bpy.types.Object, slots: tuple[int, ...], /) -> Mapping[bpy.types.Material | None, tuple[int, ...]]:
    """Slots by the material they wear."""
    worn = {slot: receiver.material_slots[slot].material if receiver.material_slots else None for slot in slots}
    return {material: tuple(slot for slot in slots if worn[slot] == material) for material in worn.values()}


def _others(material: bpy.types.Material, receiver: bpy.types.Object, /) -> frozenset[bpy.types.ID]:
    """Everything but one object that wears a material, the mesh of that object where others share it."""
    data = receiver.data
    users = bpy.data.user_map(subset=(material,) if data is None else (material, data))
    alone = data is not None and users[data] <= {receiver}
    return frozenset(users[material]) - {receiver, *((data,) if alone else ())}


def _assigned(scope: ExitStack, receiver: bpy.types.Object, slots: tuple[int, ...], material: bpy.types.Material, /) -> Outcome[None]:
    """Puts a material on slots of one object alone, or on the first slot of an object that has none."""
    if not receiver.material_slots:
        return assign_material(scope, receiver, material)
    link: Literal["OBJECT"] | None = "OBJECT" if receiver.data is not None and (receiver.data.users > 1 or receiver.data.library is not None) else None

    def put(slot: bpy.types.MaterialSlot, /) -> Outcome[None]:
        return Ok(None) if slot.material == material else write(slot, {"link": link or slot.link, "material": material}, scope=scope).map(lambda _: None)

    return completed(put(receiver.material_slots[slot]) for slot in slots).map(lambda _: None)


# --- [TEXELS]


def _formed(domain: SurfaceDomain, surfaces: Mapping[int, Surface], /) -> Outcome[_Formed]:
    """Makes the surface of each slot that lies on a tile, once where slots share it."""
    present = frozenset((numpy.flatnonzero(numpy.bincount(domain.slots.ravel())[1:])).tolist())
    held = {surface: frozenset(slot for slot in present if surfaces.get(slot) is surface) for slot, surface in surfaces.items() if slot in present}

    def made(surface: Surface, /) -> Outcome[PlacedDesign | MaterialMaps]:
        return Ok(surface) if isinstance(surface, PlacedDesign | MaterialMaps) else surface(domain)

    return completed(made(surface).map(lambda formed, slots=slots: (slots, formed)) for surface, slots in held.items())


def _joined(
    domain: SurfaceDomain, parts: tuple[tuple[frozenset[int], Raster], ...], padding: int, properties: Mapping[str, Channel], window: Window, reduction: int, /
) -> Generator[float, None, Outcome[Mapping[str, Plane]]]:
    """Takes each texel of a window from the surface of its slot, and one no chart lies under from the nearest chart, found across the edge of the window up to `padding` texels away."""
    (rows, columns), margin = domain.shape, math.ceil(padding / reduction)
    left, top = (min(margin, start // reduction) for start in (window.left, window.top))
    right, below = (min(margin, (size - start - span) // reduction) for size, start, span in ((columns, window.left, window.width), (rows, window.top, window.height)))
    height, width = window.height // reduction, window.width // reduction
    grown = Window(window.left - left * reduction, window.top - top * reduction, (left + width + right) * reduction, (top + height + below) * reduction)
    slots = domain.slots[grown.top : grown.top + grown.height, grown.left : grown.left + grown.width][reduction // 2 :: reduction, reduction // 2 :: reduction]
    lying = tuple((mask, raster) for held, raster in parts if (mask := numpy.isin(slots, [slot + 1 for slot in held])).any())
    formed: Outcome[tuple[tuple[NDArray[numpy.bool_], MaterialMaps], ...]] = Ok(())
    for index, (mask, raster) in enumerate(lying):
        planes = yield from portion(raster.read(properties, grown, reduction), start=index / len(lying), share=1.0 / len(lying))
        formed = combined(formed, planes).map(lambda held, read, mask=mask, listing=raster.listing: (*held, (mask, MaterialMaps(listing, read, slots.shape))))
        if formed.is_error():
            break

    def cut(held: tuple[tuple[NDArray[numpy.bool_], MaterialMaps], ...], /) -> Mapping[str, Plane]:
        if not held:
            return {name: numpy.array([[(0.0,) if name == COVERAGE else channel.unformed]], numpy.float32) for name, channel in properties.items()}
        whole = (held[0][1] if len(held) == 1 else MaterialMaps.composed(held)).extended()
        planes = ((name, plane if plane.shape[:2] == (1, 1) else plane[top : top + height, left : left + width]) for name, plane in whole.values.items())
        return MaterialMaps.of(whole.listing, planes).values

    return formed.map(cut)


def _held(maps: MaterialMaps, domain: SurfaceDomain, pitch: float, /) -> Outcome[Raster]:
    """Reads maps of a tile already in memory as a surface."""
    if maps.extent != domain.shape:
        return Error(Fault.of(Reason.OUTSIDE, domain.receiver, maps.extent, member=f"maps of {domain.shape} texels"))
    covered = maps if maps.sampled(COVERAGE) is not None else msgspec.structs.replace(maps, values={**maps.values, COVERAGE: (domain.charts > 0)[..., None].astype(numpy.float32)})

    def read(properties: Mapping[str, Channel], window: Window, reduction: int, /) -> Generator[float, None, Outcome[Mapping[str, Plane]]]:
        def cut(plane: Plane, /) -> Plane:
            if plane.shape[:2] == (1, 1):
                return plane
            part = plane[window.top : window.top + window.height, window.left : window.left + window.width]
            return part if reduction == 1 else part.reshape(window.height // reduction, reduction, window.width // reduction, reduction, -1).mean(axis=(1, 3))

        missing = tuple(name for name, channel in properties.items() if channel.derived and covered.sampled(name) is None)
        yield 1.0
        return Error(Fault.of(Reason.ABSENT, domain.receiver, member=missing)) if missing else Ok({name: cut(covered[name]) for name in properties})

    return Ok(Raster(listing=maps.listing, shape=domain.shape, texel=pitch, uv_map=domain.uv_map, read=read))


def _plain(value: object, /) -> object:
    """States options by what they hold, a plane by the hash of its content."""
    match value:
        case numpy.ndarray():
            return content_hash(PlacedDesign, arrays=(value.astype(numpy.float64),))
        case Mapping():
            return {name: _plain(held) for name, held in value.items()}
        case _:
            return value


def _carried(maps: MaterialMaps, /) -> Plane:
    """Height in meters of the outermost surface left to the mesh, smoothed to what edges two texels long can follow."""
    return gaussian_filter(maps.outermost, (1.0, 1.0, 0.0), mode="wrap" if maps.uv_map is None else "nearest")


def _session_image(plane: ImagePlane, settings: ImageSettings, /) -> bpy.types.Image:
    """Writes a plane into the unpacked image made for its name before, or into a new one, so nodes that show the image stay as they are."""
    pixels, key = plane.pixels(), _session_image.__name__
    size = (pixels.shape[1], pixels.shape[0])

    def named(image: bpy.types.Image, /) -> Outcome[bpy.types.Image]:
        image[key] = plane.name
        return settings.apply(image).map(lambda _: image)

    held = next((image for image in bpy.data.images if image.get(key) == plane.name and image.source == "GENERATED"), None)
    image = unwrap(build_id(Ok(bpy.data.images.new(plane.name, *size, alpha=True, float_buffer=True)), named)) if held is None else held
    if tuple(image.size) != size:
        image.scale(*size)
    unwrap(write_pixels(image, pixels))
    return image


def _reread(paths: frozenset[Path], /) -> None:
    """Has every image that shows one of some files, or a tile of it, read it again."""
    for image in bpy.data.images:
        if (
            image.source in {"FILE", "TILED"}
            and image.filepath
            and any(fnmatchcase(str(path), str(Path(bpy.path.abspath(image.filepath)).absolute()).replace("<UDIM>", "[0-9]" * 4)) for path in paths)
        ):
            image.reload()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["BakeSettings", "PlacedDesign", "ShowOptions", "ShownMaps", "Surface", "install_maps", "install_tiles"]
