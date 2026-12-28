"""Materials baked over an object in memory or in files, and baked maps shown on one."""

from collections.abc import Callable, Collection, Generator, Iterable, Mapping
from contextlib import ExitStack
from fnmatch import fnmatchcase
from functools import partial
from itertools import chain, count, starmap
import math
from pathlib import Path
from typing import Final, Literal, Self

import bpy
from expression import Error, identity, Ok
import msgspec
import numpy
from numpy.typing import NDArray
from scipy.ndimage import distance_transform_edt, gaussian_filter

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.blocks import build_id, copy_id
from rasm.datablocks.rna.values import length_scale
from rasm.image_data.pixels import write_pixels
from rasm.image_data.settings import ImageSettings
from rasm.materials.baking.positions import rendered_materials, SurfaceDomain, unfold, UnwrappedObject, uv_density
from rasm.materials.slots import assign_material, replace_material
from rasm.materials.surfaces.fields import REFERENCE_WHITE, shared_summary, SurfaceFields
from rasm.materials.surfaces.outputs import install_surface, subdivided
from rasm.materials.texture_maps.sampling import ImagePlane
from rasm.nodes.trees.editing import emptied
from rasm.records.faults import accumulated, combined, completed, Fault, keyed, Outcome, Reason
from rasm.records.hashes import content_hash
from rasm.records.progress import continued, portion
from rasm.records.transactions import commit, unwrap
from rasm.textures.materials.designs import Design
from rasm.textures.materials.listing import Channel, Plane
from rasm.textures.materials.maps import COVERAGE, MaterialFile, MaterialMaps, Window
from rasm.textures.materials.programs import Program, Raster, RasterOptions, Tile

# --- [VALUES] ---------------------------------------------------------------------------

PACKED_TEXELS: Final = 2**24
_SESSION: Final = "session_image"
_TEXTURES: Final = "textures"

# --- [TYPES] ----------------------------------------------------------------------------


class PlacedDesign(msgspec.Struct, frozen=True, eq=False):
    """A design and how it lies on the object that wears it."""

    design: Design
    options: RasterOptions = msgspec.field(default_factory=RasterOptions)


type Formed = PlacedDesign | Raster | MaterialMaps
"""What a slot holds on one tile: a placed design, a surface read in windows, or maps of its texels."""

type Surface = Callable[[SurfaceDomain], Outcome[Formed]]
"""What one material slot forms on a tile, from nothing but that tile and what the slot wears."""

type FormedSlots = tuple[tuple[frozenset[int], Formed], ...]
"""What the slots of one tile hold, those of one surface together."""


class BakeSettings(msgspec.Struct, frozen=True, kw_only=True):
    """How materials are sampled over an object.

    - `uv_map`: UV layer of the evaluated mesh. Blank takes the active one, or one made for the bake where that has no area or its faces run across UDIM tiles
    - `space`: Axes the material is patterned in
    - `texels`: Side of the image of a tile, or its rows and columns
    - `pitch`: Meters between texels, measured on the mesh where unstated
    - `padding`: Texels past the border of a chart that show the surface where it goes on, else the nearest texel. Farther ones take that of any chart nearby
    - `surroundings`: Meters within which the object and the scene shelter a texel, `None` for a bare object
    - `subdivided`: Whether the object divides to two texels when it renders, so relief shows in its outline
    - `white_luminance`: Emission in cd/m² that renders as 1.0
    """

    uv_map: str = ""
    space: Literal["OBJECT", "WORLD"] = "OBJECT"
    texels: int | tuple[int, int] = Tile().shape
    pitch: float | None = None
    padding: int = 8
    surroundings: float | None = None
    subdivided: bool = False
    white_luminance: float = REFERENCE_WHITE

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

    def unwrapped(self, context: bpy.types.Context, receiver: bpy.types.Object, /, *, excluded: Iterable[bpy.types.Object] = (), groups: Collection[str] | None = None) -> Outcome[UnwrappedObject]:
        """Reads an object as it renders, to bake any of its tiles at any size until its mesh changes."""
        return UnwrappedObject.read(context, receiver, uv_map=self.uv_map, space=self.space, reach=self.surroundings, excluded=excluded, groups=groups)

    def raster(self, domain: SurfaceDomain, formed: FormedSlots, /) -> Generator[float, None, Outcome[Raster]]:
        """Lays what each slot holds over the texels of one tile. Slots without a surface stay uncovered.

        Returns:
            One surface that reads every slot where it lies alone, or a fault naming what a slot refused.

        Yields:
            Share done of measuring the object at the radii its designs read.
        """
        pitch, groups = domain.pitch if self.pitch is None else self.pitch, tuple(slots for slots, _ in formed)

        def placed(slots: frozenset[int], options: RasterOptions, program: Program, /) -> Outcome[Raster]:
            """Lays a design over the texels, going on from the raster of the design before an edit where it lies the same way."""
            atlas = domain.atlas(groups, self.pitch)
            chosen: RasterOptions = options if atlas.slots is None else {**options, "slot": groups.index(slots) + 1}
            lying = plain(chosen)
            match domain.formed.get(slots):
                case held, earlier, Raster(edited=edited) if held is atlas and earlier == lying and edited is not None:
                    raster = edited(program, atlas.given)
                case _:
                    raster = program.raster(atlas, **chosen)
            for made in raster.to_option().to_list():
                domain.formed[slots] = atlas, lying, made
            return raster

        def joined(parts: tuple[tuple[frozenset[int], Raster], ...], /) -> Outcome[Raster]:
            if not parts:
                return Error(Fault.of(Reason.ABSENT, domain.receiver, member=f"a surface for the material slots of tile {domain.corner}"))
            return Ok(Raster(listing=parts[0][1].listing, shape=domain.shape, texel=pitch, uv_map=domain.uv_map, read=partial(_joined, domain, parts, self.padding)))

        def measured(programs: Mapping[frozenset[int], Program], /) -> Generator[float, None, Outcome[Raster]]:
            def laid(slots: frozenset[int], surface: Formed, /) -> Outcome[tuple[frozenset[int], Raster]]:
                match surface:
                    case PlacedDesign(options=options):
                        raster = placed(slots, options, programs[slots])
                    case MaterialMaps():
                        raster = _held(surface, domain, pitch)
                    case Raster():
                        raster = Ok(surface)
                return raster.map(lambda held: (slots, held))

            curved = yield from domain.curving(tuple(sorted({radius for program in programs.values() for radius in program.radii})))
            return curved.bind(lambda _: completed(starmap(laid, formed))).bind(joined)

        return (yield from continued(keyed((slots, surface.design.program()) for slots, surface in formed if isinstance(surface, PlacedDesign)), measured))

    def reading(self, raster: Raster, channels: Iterable[str] | None, window: Window | None = None, /) -> Generator[float, None, Outcome[MaterialMaps]]:
        """Reads a surface with the mesh edge its relief asks for, whole or in one window.

        Returns:
            The maps, or the fault of what a slot refused.

        Yields:
            Share done.
        """
        maps = yield from raster.reading(channels, window=window)
        return maps.map(lambda held: msgspec.structs.replace(held, edge=2.0 * raster.texel if self.subdivided and raster.texel > 0.0 else None))


class ShownMaps(msgspec.Struct, frozen=True, eq=False):
    """Materials that show a bake.

    - `materials`: Material of each slot that shows it
    - `apart`: Materials other objects keep as they were, each with the copy this object wears in its place
    """

    materials: Mapping[int, bpy.types.Material]
    apart: Mapping[bpy.types.Material, bpy.types.Material]


# --- [OPERATIONS] -----------------------------------------------------------------------


def install_maps(
    context: bpy.types.Context,
    maps: MaterialMaps | Mapping[int, MaterialFile],
    receiver: bpy.types.Object | None = None,
    /,
    *,
    name: str,
    slots: Iterable[int] | None = None,
    into: bpy.types.Material | str | Mapping[int, bpy.types.Material | str] | None = None,
    shared: bool = False,
    packed: bool = True,
    folder: Path | None = None,
    uv_map: str = "",
    repeat: tuple[float, float] | None = None,
    white_luminance: float = REFERENCE_WHITE,
    namespace: str = __name__,
) -> Generator[float, None, Outcome[ShownMaps]]:
    """Shows baked maps on an object: maps in memory through images the .blend file holds, and files by UDIM tile through image files.

    Maps on a UV layer follow it, or the layer `uv_map` names, and a tile repeats over it. Relief the maps
    want in the outline goes to the mesh, which divides when it renders, and the rest to shading. The
    step after 1 is the one that changes the file, so a caller can give it an undo step of its own.

    - `slots`: Slots that show the maps, by default the active one. One past the slots of the object is a material that a modifier puts on it, whose faces take another through a modifier behind it
    - `into`: Material they wear then or the name of a new one, for all of them or by slot. Without it a slot keeps its own, and an empty one gets a new material
    - `shared`: Whether a material changes for every object that wears it. By default this object gets a copy of its own where others wear it too
    - `packed`: Off, images of maps in memory live in this session alone, and the next maps of the same `name` go into them, as a preview
      that follows a control does several times a minute
    - `folder`: Where image files go, beside the bake where unstated. One is written anew only where its tile changed

    Images are written again only where nothing but the materials that show these maps uses them. Another material
    that shows them, as that of a copy of the object, keeps them, and the maps go into new ones under the next number.

    - `repeat`: Times a tile, in memory or in a file, lies along one unit of the UV map, right and up. By default it lies at its real size where the maps state one

    Returns:
        The materials, or a fault with every slot, modifier and material as it was.

    Yields:
        Share done.
    """

    def title(home: Path | None = None, /) -> str:
        found = _worn(context, receiver, slots).map(lambda worn: _targets(worn, into, name)).default_value({})
        return _title(name, home, frozenset(target for target in found if not isinstance(target, str) and not _is_left(target, receiver, shared=shared)))

    def bound(maps: MaterialMaps, coarse: Plane | float, place: tuple[str, tuple[float, float]], /) -> Outcome[tuple[SurfaceFields, frozenset[Path]]]:
        image = (lambda plane, _: plane) if packed else partial(_session_image, title())
        made = bpy_call(name, SurfaceFields.from_maps, maps, uv_map=place[0], name=name, white_luminance=white_luminance, padding=0, repeat=place[1], mesh_height=coarse, image=image)
        return made.map(lambda fields: (fields, frozenset()))

    if not maps:
        return Error(Fault.of(Reason.ABSENT, name, member="tiles"))
    summary = maps if isinstance(maps, MaterialMaps) else shared_summary(maps)
    placed = _laid(context, summary, receiver, uv_map or summary.uv_map or "", repeat)
    match maps:
        case MaterialMaps(edge=edge):
            coarse = 0.0 if edge is None else _carried(maps)
            yield 1.0
            tiled = placed.bind(partial(bound, maps, coarse))
        case _:
            edge = min((file.summary.edge for file in maps.values() if file.summary.edge is not None), default=None)
            home = next(file.file.path.parent for file in maps.values()) if folder is None else folder
            coarse = 0.0 if edge is None else (lambda file: file.maps(("height", "coat_height")).map(_carried))
            tiled = yield from continued(
                placed, lambda place: SurfaceFields.from_tiles(maps, home, name=title(home), uv_map=place[0], white_luminance=white_luminance, mesh_height=coarse, repeat=place[1])
            )
            yield 1.0

    def shown(fields: SurfaceFields, written: frozenset[Path], /) -> Outcome[ShownMaps]:
        placed = _worn(context, receiver, slots).bind(
            lambda worn: _shown(context, receiver, fields, edge, worn, _targets(worn, into, name), repeats=summary.uv_map is None, shared=shared, namespace=namespace)
        )
        read = placed.bind(lambda _: bpy_call(name, _reread, written)).bind(lambda _: pack_session_images() if packed and written else Ok(None))
        return read.bind(lambda _: placed)

    return tiled.bind(lambda held: shown(*held))


def pack_session_images() -> Outcome[None]:
    """Packs every image that this session alone holds, in memory or in its folder, so that a file saved next opens with what it shows."""
    folder = Path(bpy.app.tempdir, _TEXTURES)
    images = (image for image in bpy.data.images if image.users and (image.is_dirty if _SESSION in image else not image.packed_files and folder in _file_of(image).parents))
    return accumulated(bpy_call(image, image.pack) for image in images).map(lambda _: None)


def texture_folder() -> Outcome[Path]:
    """Folder of baked images beside the open file, for a file nobody saved the one of this session, whose images `install_maps` packs into it."""
    folder = Path(bpy.path.abspath("//") if bpy.data.filepath else bpy.app.tempdir, _TEXTURES)
    return bpy_call(folder, folder.mkdir, parents=True, exist_ok=True).map(lambda _: folder)


def _shown(
    context: bpy.types.Context,
    receiver: bpy.types.Object | None,
    fields: SurfaceFields,
    edge: float | None,
    wearing: Mapping[int, bpy.types.Material | None],
    targets: Mapping[bpy.types.Material | str, tuple[int, ...]],
    /,
    *,
    repeats: bool,
    shared: bool,
    namespace: str,
) -> Outcome[ShownMaps]:
    """Puts one surface in the material of each group of slots, all of them or none."""
    unit, own = length_scale(context.scene), 0 if receiver is None else len(receiver.material_slots)
    terms = fields.outputs(unit)
    method: Literal["BUMP", "BOTH"] = "BUMP" if edge is None else "BOTH"

    def dressed(scope: ExitStack, item: bpy.types.Object, slots: tuple[int, ...], material: bpy.types.Material, /) -> Outcome[bpy.types.Material]:
        """Puts a material in slots of the object, and in place of those its modifiers put on it, each of which answers for a slot past them."""
        added = {slot: held for slot in slots if slot >= own and (held := wearing[slot]) is not None}
        chosen = tuple(slot for slot in slots if slot not in added)
        placed = assign_material(scope, item, material, slots=chosen) if chosen else Ok(None)
        replaced = placed.bind(lambda _: completed(replace_material(scope, item, held, material, namespace) for held in dict.fromkeys(added.values()) if held != material))
        return replaced.map(lambda _: material)

    def worn(scope: ExitStack, target: bpy.types.Material | str, slots: tuple[int, ...], /) -> Outcome[bpy.types.Material]:
        match target:
            case str():
                made = build_id(bpy_call(target, bpy.data.materials.new, target), emptied, scope)
            case _ if _is_left(target, receiver, shared=shared):
                made = build_id(copy_id(target), Ok, scope)
            case _:
                made = Ok(target)
        placed = made if receiver is None else made.bind(partial(dressed, scope, receiver, slots))
        surfaced = placed.bind(lambda held: install_surface(held, terms, namespace, method=method, scope=scope))
        return surfaced if receiver is None else surfaced.bind(lambda held: subdivided(receiver, held, edge, namespace, meters_per_unit=unit, scope=scope).map(lambda _: held))

    with ExitStack() as rollback:
        flat = Ok(None) if receiver is None else bpy_call(receiver, unfold, rollback, context, receiver, receiver, fields.uv_map, repeats=repeats)
        made = flat.bind(lambda _: keyed((target, worn(rollback, target, slots)) for target, slots in targets.items()))
        shown = made.map(
            lambda held: ShownMaps(
                materials={slot: held[target] for target, slots in targets.items() for slot in slots},
                apart={target: material for target, material in held.items() if not isinstance(target, str) and target != material},
            )
        )
        return commit(shown, rollback)


# --- [SLOTS]


def _worn(context: bpy.types.Context, receiver: bpy.types.Object | None, slots: Iterable[int] | None, /) -> Outcome[Mapping[int, bpy.types.Material | None]]:
    """What the slots chosen wear, the active one where none are, those a modifier fills found on the object as it renders."""
    if receiver is None:
        return Ok({0: None})
    own = tuple(slot.material for slot in receiver.material_slots)
    chosen = (receiver.active_material_index or 0 if own else 0,) if slots is None else tuple(dict.fromkeys(slots))

    def found(held: tuple[bpy.types.Material | None, ...], /) -> Outcome[Mapping[int, bpy.types.Material | None]]:
        beyond = tuple(slot for slot in chosen if slot >= max(len(held), 1))
        if beyond or not chosen:
            return Error(Fault.of(Reason.OUTSIDE, receiver, beyond, member=f"maps in its {len(held)} material slots"))
        return Ok({slot: held[slot] if held else None for slot in chosen})

    return (Ok(own) if own and max(chosen, default=0) < len(own) else rendered_materials(context, receiver)).bind(found)


def _targets(
    wearing: Mapping[int, bpy.types.Material | None], into: bpy.types.Material | str | Mapping[int, bpy.types.Material | str] | None, name: str, /
) -> Mapping[bpy.types.Material | str, tuple[int, ...]]:
    """Groups the slots that show some maps by the material each wears then, a new one under its name."""

    def shown(slot: int, held: bpy.types.Material | None, /) -> bpy.types.Material | str:
        match into:
            case bpy.types.Material() | str() as stated:
                return stated
            case Mapping() as stated if slot in stated:
                return stated[slot]
            case _:
                return name if held is None else held

    targets = {slot: shown(slot, held) for slot, held in wearing.items()}
    return {target: tuple(slot for slot, found in targets.items() if found == target) for target in dict.fromkeys(targets.values())}


def _laid(context: bpy.types.Context, maps: MaterialMaps, receiver: bpy.types.Object | None, uv_map: str, repeat: tuple[float, float] | None, /) -> Outcome[tuple[str, tuple[float, float]]]:
    """UV map that maps follow, and the times they lie along one unit of it: a chart once, and a tile as stated or at its real size. An object without one gets one."""
    (rows, columns), tiled, pitch = maps.extent, maps.uv_map is None, maps.pitch or 0.0

    def measured(item: bpy.types.Object, /) -> Outcome[tuple[str, float] | None]:
        with ExitStack() as scope:
            unfold(scope, context, item, item, uv_map, repeats=tiled)
            return uv_density(context, item, uv_map)

    def placed(found: tuple[str, float] | None, /) -> tuple[str, tuple[float, float]]:
        name, held = found or (uv_map, 0.0)
        return name, repeat or ((1.0 / (held * columns * pitch), 1.0 / (held * rows * pitch)) if tiled and pitch > 0.0 and held > 0.0 else (1.0, 1.0))

    return (Ok(None) if receiver is None else bpy_call(receiver, measured, receiver).bind(identity)).map(placed)


def _is_left(material: bpy.types.Material, receiver: bpy.types.Object | None, /, *, shared: bool) -> bool:
    """Whether an object takes a copy of a material, as another file holds that one or something else wears it too, the mesh of the object where others share it."""
    if material.library is not None or receiver is None or shared:
        return material.library is not None
    data = receiver.data
    users = bpy.data.user_map(subset=(material,) if data is None else (material, data))
    alone = data is not None and users[data] <= {receiver}
    return not users[material] <= {receiver, *((data,) if alone else ())}


def _title(name: str, place: Path | None, shown: frozenset[bpy.types.Material], /) -> str:
    """Name under which no image is used by anything but some materials, image files in a folder or images of this session."""

    def is_free(title: str, /) -> bool:
        ours = (image for image in bpy.data.images if (_session_title(image) == title if place is None else _file_of(image).parent == place / f"{title}.textures"))
        images = tuple(ours)
        users = bpy.data.user_map(subset=images, value_types={"MATERIAL", "NODETREE"}) if images else {}
        return all(held <= shown for held in users.values())

    return next(filter(is_free, chain((name,), (f"{name} {number}" for number in count(2)))))


# --- [TEXELS]


def plain(value: object, /) -> object:
    """States options by what they hold, a plane by the hash of its content."""
    match value:
        case numpy.ndarray():
            return content_hash(PlacedDesign, arrays=(value.astype(numpy.float64),))
        case Mapping():
            return {name: plain(held) for name, held in value.items()}
        case _:
            return value


def form_slots(domain: SurfaceDomain, surfaces: Mapping[int, Surface], /) -> Outcome[FormedSlots]:
    """Makes the surface of each slot that lies on a tile, once where slots share it."""
    worn = domain.worn
    held = {surface: frozenset(slot for slot in worn if surfaces.get(slot) is surface) for slot, surface in surfaces.items() if slot in worn}
    return completed(surface(domain).map(lambda formed, slots=slots: (slots, formed)) for surface, slots in held.items())


def _joined(
    domain: SurfaceDomain, parts: tuple[tuple[frozenset[int], Raster], ...], padding: int, properties: Mapping[str, Channel], window: Window, reduction: int, /
) -> Generator[float, None, Outcome[Mapping[str, Plane]]]:
    """Takes each texel of a window from the surface of its slot, those that go on past the border of a chart included, and any other from the nearest one formed, found across the edge of the window up to `padding` texels away."""
    grown, inner = window.grown(domain.shape, math.ceil(padding / reduction), reduction)
    middles = grown.texels(reduction)
    slots, points = domain.slots[middles], domain.positions[middles]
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
        whole = held[0][1] if len(held) == 1 else MaterialMaps.composed(held)
        missed = (whole[COVERAGE][..., 0] <= 0.0) & (points[..., 3] > 0.0)
        bare = missed | ~numpy.any([mask for mask, _ in held], axis=0)
        nearest = tuple(distance_transform_edt(bare, return_distances=False, return_indices=True)[:, *inner]) if bare.any() and not bare.all() else inner

        def filled(name: str, plane: Plane, /) -> Plane:
            return plane if plane.shape[:2] == (1, 1) else plane[inner if name == COVERAGE else nearest]

        return MaterialMaps.of(whole.listing, ((name, filled(name, plane)) for name, plane in whole.values.items())).values

    return formed.map(cut)


def _held(maps: MaterialMaps, domain: SurfaceDomain, pitch: float, /) -> Outcome[Raster]:
    """Reads maps of a tile already in memory as a surface."""
    if maps.extent != domain.shape:
        return Error(Fault.of(Reason.OUTSIDE, domain.receiver, maps.extent, member=f"maps of {domain.shape} texels"))
    covered = maps if maps.sampled(COVERAGE) is not None else msgspec.structs.replace(maps, values={**maps.values, COVERAGE: numpy.maximum(domain.positions[..., 3:], 0.0)})

    def read(properties: Mapping[str, Channel], window: Window, reduction: int, /) -> Generator[float, None, Outcome[Mapping[str, Plane]]]:
        def cut(plane: Plane, /) -> Plane:
            if plane.shape[:2] == (1, 1):
                return plane
            part = plane[window.texels()]
            return part if reduction == 1 else part.reshape(window.height // reduction, reduction, window.width // reduction, reduction, -1).mean(axis=(1, 3))

        yield 1.0
        return Ok({name: cut(covered[name]) for name in properties})

    return Ok(Raster(listing=maps.listing, shape=domain.shape, texel=pitch, uv_map=domain.uv_map, read=read))


def _carried(maps: MaterialMaps, /) -> Plane:
    """Height in meters of the outermost surface left to the mesh, smoothed to what edges two texels long can follow."""
    return gaussian_filter(maps.outermost, (1.0, 1.0, 0.0), mode="wrap" if maps.uv_map is None else "nearest")


def _session_image(title: str, plane: ImagePlane, settings: ImageSettings, /) -> bpy.types.Image:
    """Writes a plane into the image made for its name under a title before, or into a new one, so nodes that show the image stay as they are."""
    pixels, mark = plane.pixels(), f"{title}\n{plane.name}"
    size = (pixels.shape[1], pixels.shape[0])

    def marked(image: bpy.types.Image, /) -> Outcome[bpy.types.Image]:
        image[_SESSION] = mark
        return settings.apply(image).map(lambda _: image)

    held = next((image for image in bpy.data.images if image.get(_SESSION) == mark), None)
    image = unwrap(build_id(Ok(bpy.data.images.new(plane.name, *size, alpha=True, float_buffer=True)), marked)) if held is None else held
    if tuple(image.size) != size:
        image.scale(*size)
    unwrap(write_pixels(image, pixels))
    return image


def _session_title(image: bpy.types.Image, /) -> str | None:
    """Name of the bake an image of this session was made for, `None` for any other image."""
    mark = image.get(_SESSION)
    return mark.partition("\n")[0] if isinstance(mark, str) else None


def _reread(paths: frozenset[Path], /) -> None:
    """Has every image that shows one of some files, or a tile of it, read it again."""
    for image in bpy.data.images:
        shown = str(_file_of(image)).replace("<UDIM>", "[0-9]" * 4)
        if any(fnmatchcase(str(path), shown) for path in paths):
            image.reload()


def _file_of(image: bpy.types.Image, /) -> Path:
    """File an image reads, a `<UDIM>` path for its tiles, blank for one that reads none."""
    return Path(bpy.path.abspath(image.filepath, library=image.library)).absolute() if image.source in {"FILE", "TILED"} and image.filepath else Path()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["BakeSettings", "PlacedDesign", "ShownMaps", "install_maps"]
