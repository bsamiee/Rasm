"""An object baked with everything it wears, each material by its design or by its shader nodes."""

from collections.abc import Collection, Generator, Iterable, Mapping
from contextlib import ExitStack
from functools import cache, partial
from itertools import starmap
from pathlib import Path
from types import MappingProxyType
from typing import Final, Self

import bpy
from expression import Error, Ok, option
import msgspec
import numpy

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.ownership import OwnershipTag
from rasm.datablocks.rna.values import length_scale
from rasm.materials.baking.nodes import node_losses, node_surface
from rasm.materials.baking.positions import SurfaceDomain, UnwrappedObject
from rasm.materials.baking.surfaces import BakeSettings, form_slots, Formed, install_maps, PlacedDesign, ShownMaps, Surface
from rasm.materials.designs.materials import MaterialDesign
from rasm.materials.designs.sources import read_plane, read_strokes, Receiver
from rasm.materials.designs.trees import DesignTree, NAMESPACE
from rasm.nodes.trees.editing import tree_of
from rasm.nodes.trees.keys import KeyedTree
from rasm.nodes.trees.traversal import predecessors
from rasm.records.faults import accumulated, combined, completed, Fault, keyed, Outcome, Reason
from rasm.records.hashes import content_hash, ContentHash
from rasm.records.iterables import reachable
from rasm.records.progress import chained, portion
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.listing import Listing, packaged_listing
from rasm.textures.materials.maps import MaterialFile, MaterialMaps, OpenPBR
from rasm.textures.materials.programs import Raster

# --- [VALUES] ---------------------------------------------------------------------------

_BAKED: Final = "baked"
_PACKED_TEXELS: Final = 2**24
_KEPT_TEXELS: Final = 2**24
_DESIGN_TEXELS: Final = 2**22
_NODE_TEXELS: Final = 2**23
_TILTED: Final = ("geometry_normal", "geometry_coat_normal")

# --- [TYPES] ----------------------------------------------------------------------------


class ObjectBake(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """An object read once as it renders, with what each of its material slots wears.

    Every tile takes the controls of a design and the shader nodes as they stand when it is reached.
    After any other change `of` reads the object again, and takes over from an `earlier` bake what still holds.

    - `unwrapped`: The object, which holds until its mesh, its paint or what stands around it changes
    - `surfaces`: Surface of each slot that has a design or was given one
    - `origins`: What gives each slot its look, the tree of its design or the material its shader nodes are in
    - `asked`: What the object was read with
    - `domains`: Tiles measured before, by their number, shape and margin
    """

    context: bpy.types.Context
    library: MaterialLibrary | None
    settings: BakeSettings
    unwrapped: UnwrappedObject
    surfaces: Mapping[int, Surface]
    origins: Mapping[int, bpy.types.ID]
    asked: tuple[object, ...]
    domains: dict[tuple[int, tuple[int, int], int], SurfaceDomain]

    @classmethod
    def of(
        cls,
        context: bpy.types.Context,
        item: bpy.types.Object,
        library: MaterialLibrary | None = None,
        /,
        *,
        settings: BakeSettings | None = None,
        slots: Collection[int] | None = None,
        surfaces: Mapping[int, Surface] = MappingProxyType({}),
        earlier: Self | None = None,
    ) -> Outcome[Self]:
        """Reads an object and what it wears: a slot by the surface given for it, else by its design, else by its shader nodes.

        A material that shows an earlier bake of shader nodes stands for the material those nodes are in.

        - `settings`: By default those of the design in the active slot, or in the first slot that has one
        - `slots`: Slots to bake, by default all of them
        - `earlier`: A bake of the object since which neither its mesh and paint nor what stands around it changed

        Returns:
            The bake, or a fault for an object that wears nothing, for a design without a library, or for designs on several UV maps.
        """
        unit = length_scale(context.scene.unit_settings) if context.scene is not None else 1.0
        own, active = tuple(slot.material for slot in item.material_slots), item.active_material_index or 0
        ranked = sorted(range(len(own)), key=lambda slot: (slots is not None and slot not in slots, slot != active, slot))
        first = next((design for slot in ranked if (design := _design(own[slot])) is not None), None)
        sampled = settings or (BakeSettings() if first is None else first.settings(unit))
        excluded = frozenset(() if first is None or first.excluded is None else first.excluded.all_objects)
        named = frozenset(name for tree in bpy.data.node_groups if isinstance(tree, DesignTree) for name in tree.attributes)
        groups = None if surfaces else named & {group.name for group in item.vertex_groups}
        asked = (item, sampled.uv_map, sampled.space, sampled.surroundings, excluded, groups, len(own))
        kept = earlier if earlier is not None and earlier.asked == asked else None

        def dressed(held: UnwrappedObject, /) -> Outcome[Self]:
            wearing = enumerate((*own, *held.materials[len(own) :]))
            worn = {slot: material for slot, material in wearing if material is not None and slot not in surfaces and (slots is None or slot in slots)}
            designs = {slot: design for slot, material in worn.items() if (design := _design(material)) is not None}
            charts = dict.fromkeys(design.uv_map for design in designs.values())
            if settings is None and len(charts) > 1:
                return Error(Fault.of(Reason.INVALID, item, f"One bake covers one UV map, and its materials ask for {', '.join(name or 'the active one' for name in charts)}"))
            if designs and library is None:
                return Error(Fault.of(Reason.ABSENT, item, member=f"shader library for the design in slot {next(iter(designs)) + 1}"))
            formed = {} if library is None else _designed(library, designs, Receiver(item=item, frame=held.frame, unit=unit, pixels=cache(read_plane)))
            made = cls(
                context=context,
                library=library,
                settings=sampled,
                unwrapped=held,
                surfaces={**formed, **surfaces},
                origins={slot: _origin(material) for slot, material in worn.items()},
                asked=asked,
                domains={} if kept is None else kept.domains,
            )
            return Ok(made) if made.tiles else Error(Fault.of(Reason.ABSENT, item, member="material to bake"))

        return (sampled.unwrapped(context, item, excluded=excluded, groups=groups) if kept is None else Ok(kept.unwrapped)).bind(dressed)

    @property
    def item(self) -> bpy.types.Object:
        """The object."""
        return self.unwrapped.receiver

    @property
    def draft(self) -> Self:
        """The same bake at a quarter of the rows and columns."""
        return msgspec.structs.replace(self, settings=self.settings.draft)

    @property
    def delivered(self) -> Self:
        """The same bake as another program is to get it. A design the artist laid nodes of their own over counts with them as the object shows both, where `show` forms the design anew below those nodes."""
        worn = dict(enumerate(slot.material for slot in self.item.material_slots))
        mixed = {slot: material for slot in self.surfaces if (material := worn.get(slot)) is not None and _is_laid_over(material)}
        return msgspec.structs.replace(self, surfaces={slot: surface for slot, surface in self.surfaces.items() if slot not in mixed}, origins={**self.origins, **mixed})

    @property
    def tiles(self) -> tuple[int, ...]:
        """UDIM tiles its surfaces lie on."""
        return tuple(tile for tile, slots in self.unwrapped.tiles.items() if not slots.isdisjoint(self.slots))

    @property
    def slots(self) -> tuple[int, ...]:
        """Slots it bakes, those a modifier adds behind the object's own included."""
        return tuple(sorted(self.surfaces.keys() | self.origins.keys()))

    @property
    def nodes(self) -> Mapping[int, bpy.types.Material]:
        """Material whose shader nodes are baked, for each slot without a surface."""
        return {slot: origin for slot, origin in self.origins.items() if slot not in self.surfaces and isinstance(origin, bpy.types.Material)}

    @property
    def losses(self) -> tuple[Fault, ...]:
        """What a bake leaves out: shading no property describes, and materials a modifier puts on the object, which has no slot to show others in their place."""
        added = (slot for slot in self.slots if slot >= max(len(self.item.material_slots), 1))
        unshown = (fault for slot in added for fault in Fault.of(Reason.ABSENT, self.item, member=f"slot to show material {slot + 1} in, as a modifier puts it on"))
        return (*node_losses(self.nodes.values()), *unshown)

    def identity(self) -> Outcome[str]:
        """Tells what the object shows once it is baked from what another bake shows, blank where a surface states nothing to tell it by, as shader nodes do."""
        return accumulated(self._identity(tile, None) for tile in self.tiles).map(lambda held: "" if "" in held else content_hash(ObjectBake, *held).hex())

    # --- [RESULTS]

    def maps(self, *, tile: int | None = None, channels: Iterable[str] | None = None) -> Generator[float, None, Outcome[MaterialMaps]]:
        """Forms one tile whole in memory, the only one where none is named.

        Returns:
            The maps, or the fault of the tile, of what a slot refused, or of an object on several tiles where none is named.

        Yields:
            Share done.
        """
        chosen = self.tiles if tile is None else (tile,)
        if len(chosen) != 1 or chosen[0] not in self.tiles:
            return Error(Fault.of(Reason.OUTSIDE, self.item, chosen, member=f"one of the UDIM tiles {self.tiles}"))
        with ExitStack() as scope:

            def formed(domain: SurfaceDomain, /) -> Generator[float, None, Outcome[MaterialMaps]]:
                match self._raster(scope, domain):
                    case Ok(raster):
                        return (yield from self.settings.reading(raster, channels))
                    case Error(faults):
                        return Error(faults)

            return (yield from chained(self._measuring(chosen[0]), formed, share=0.25))

    def write(self, folder: Path, /, *, name: str, tiles: Collection[int] | None = None, channels: Iterable[str] | None = None) -> Generator[float, None, Outcome[dict[int, MaterialFile]]]:
        """Bakes every tile, or those chosen, to the file `<name>.<tile>.exr` in a folder.

        A tile stays as it is where its file states the same designs, mesh, paint and settings, so one
        change forms again only the tiles it reaches, and a stopped bake goes on from the tile it was in.
        Properties are formed for a few million texels at once.

        Returns:
            Every tile that has a file, or the fault of the first that failed, with the tiles before it finished.

        Yields:
            Share done.
        """
        strays = tuple(tile for tile in tiles or () if tile not in self.tiles)
        if strays:
            return Error(Fault.of(Reason.OUTSIDE, self.item, strays, member=f"the UDIM tiles {self.tiles}"))
        wanted = tuple(tile for tile in self.tiles if tiles is None or tile in tiles)
        names, files = None if channels is None else tuple(channels), {tile: folder / f"{name}.{tile}.exr" for tile in self.tiles}
        for index, tile in enumerate(wanted):
            baked = yield from portion(self._baked(tile, files[tile], names), start=index / len(wanted), share=1.0 / len(wanted))
            if isinstance(baked, Error):
                return baked
        return keyed((tile, MaterialFile.read(path)) for tile, path in files.items() if path.is_file())

    def show(self, *, name: str | None = None, folder: Path | None = None, packed: bool = True, shared: bool = False, channels: Iterable[str] = ()) -> Generator[float, None, Outcome[ShownMaps]]:
        """Bakes the object and shows the result on it, with every other object as it was.

        A slot with a design shows it in its own material, or in a copy where other objects wear that one
        too and nobody asks for them to be `shared`. Shader nodes stay in the material they are in, and a
        new one that remembers it shows them, so the next bake follows the nodes again. A slot given
        another material while the bake ran keeps that one.

        One tile of up to 4,096 texels a side goes into images the .blend file holds, or with `packed` off
        into images of this session. Several tiles or larger ones go into files in `folder`, else in
        `textures` beside the .blend file, which has to be saved unless `packed` is off. The step after 1 is the one that changes the object, so a
        caller can give it an undo step of its own. Properties in `channels` become controls of the
        material beside those its shading takes.

        Returns:
            The materials that show the bake, or the fault of the first step that failed with the object as it was.

        Yields:
            Share done.
        """
        title, own, (rows, columns) = name or self.item.name, max(len(self.item.material_slots), 1), self.settings.shape
        if self.slots[0] >= own:
            return Error(Fault.of(Reason.ABSENT, self.item, member="slot of its own to show a bake in, as a modifier puts on what it wears"))

        def shown(maps: MaterialMaps | dict[int, MaterialFile], /) -> Generator[float, None, Outcome[ShownMaps]]:
            wearing = dict(enumerate(slot.material for slot in self.item.material_slots))
            same = {slot: material for slot, material in wearing.items() if material is not None and _origin(material) == self.origins.get(slot)}
            sources = {slot: source for slot, source in self.nodes.items() if slot in same}
            placed = yield from install_maps(
                self.context,
                maps,
                self.item,
                name=title,
                slots=tuple(slot for slot in self.slots if slot in same or (slot not in self.origins and slot < own)),
                into={slot: f"{source.name} Baked" if same[slot] == source else same[slot] for slot, source in sources.items()},
                shared=shared,
                packed=packed,
                white_luminance=self.settings.white_luminance,
                namespace=NAMESPACE,
            )
            traced = placed.bind(lambda held: completed(OwnershipTag(key=_BAKED, source=source).write(NAMESPACE, held.materials[slot]) for slot, source in sources.items()))
            return traced.bind(lambda _: placed)

        whole = folder is None and len(self.tiles) == 1 and rows * columns <= _PACKED_TEXELS
        listing: Outcome[Listing] = packaged_listing() if self.library is None else Ok(self.library.listing)
        match combined(listing, Ok(None) if whole else _texture_folder(packed=packed) if folder is None else Ok(folder)).outcome:
            case Ok((held, place)):
                asked = (*OpenPBR.properties(held), *(_TILTED if self.nodes else ()), *channels)
                made = self.maps(channels=asked) if place is None else self.write(place, name=bpy.path.clean_name(title), channels=asked)
                return (yield from chained(made, shown, share=0.75))
            case Error(faults):
                return Error(faults)

    # --- [TILES]

    def _baked(self, tile: int, path: Path, channels: tuple[str, ...] | None, /) -> Generator[float, None, Outcome[Path]]:
        """Bakes one tile to its file, or leaves the file of the same bake."""
        prior = MaterialFile.read(path).map(lambda file: file.source).default_value("") if path.is_file() else ""
        stated = self._identity(tile, channels) if prior else Ok("")
        if isinstance(stated, Error) or (prior and stated.ok == prior):
            return stated.map(lambda _: path)
        with ExitStack() as scope:

            def written(domain: SurfaceDomain, /) -> Generator[float, None, Outcome[Path]]:
                match combined(self._raster(scope, domain), self._identity(tile, channels)).outcome:
                    case Ok((raster, identity)):
                        texels = _NODE_TEXELS if self._lit(domain) else _DESIGN_TEXELS
                        return (yield from MaterialMaps.stream(path, self.settings.shape, partial(self.settings.reading, raster, channels), texels=texels, identity=identity))
                    case Error(faults):
                        return Error(faults)

            return (yield from chained(self._measuring(tile), written, share=0.25))

    def _measuring(self, tile: int, /) -> Generator[float, None, Outcome[SurfaceDomain]]:
        """Measures a tile, or takes it from before. Tiles are kept while all of them together are small."""
        rows, columns = shape = self.settings.shape
        key = (tile, shape, self.settings.padding)
        if key in self.domains:
            return Ok(self.domains[key])
        measured = yield from self.unwrapped.measuring(tile, shape, reach=self.settings.padding)
        if isinstance(measured, Ok) and len(self.tiles) * rows * columns <= _KEPT_TEXELS:
            self.domains[key] = measured.ok
        return measured

    def _lit(self, domain: SurfaceDomain, /) -> Mapping[int, bpy.types.Material]:
        """Materials baked from their shader nodes that lie on a tile, by slot."""
        present = frozenset(numpy.unique(domain.slots).tolist())
        return {slot: material for slot, material in self.nodes.items() if slot + 1 in present}

    def _raster(self, scope: ExitStack, domain: SurfaceDomain, /) -> Outcome[Raster]:
        """Lays everything the object wears over one tile, to be read while the scope is open."""

        def lit(over: SurfaceDomain, /) -> Outcome[Raster]:
            listing = None if self.library is None else self.library.listing
            return node_surface(scope, self.context, over, self._lit(over), white_luminance=self.settings.white_luminance, listing=listing)

        return form_slots(domain, {**dict.fromkeys(self.nodes, lit), **self.surfaces}).bind(partial(self.settings.raster, domain))

    def _identity(self, tile: int, channels: tuple[str, ...] | None, /) -> Outcome[str]:
        """Tells a bake of one tile from any other before a texel is measured, blank where a slot holds more than a design, which alone states what it forms."""

        def named(slots: frozenset[int], formed: Formed, /) -> Outcome[tuple[tuple[int, ...], object, ContentHash] | None]:
            match formed:
                case PlacedDesign(design, options):
                    return design.identity().map(lambda held: (tuple(sorted(slots)), _plain(options), held))
                case _:
                    return Ok(None)

        def whole(rows: tuple[tuple[tuple[int, ...], object, ContentHash] | None, ...], /) -> str:
            return "" if None in rows else content_hash(ObjectBake, self.settings, channels, rows, self.unwrapped.identity(tile)).hex()

        blank = self.unwrapped.blank(tile)
        return Ok("") if self._lit(blank) else form_slots(blank, self.surfaces).bind(lambda rows: accumulated(starmap(named, rows))).map(whole)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _design(material: bpy.types.Material | None, /) -> MaterialDesign | None:
    """The design a material holds, none for one without a tree."""
    held = option.of_optional(material).bind(lambda found: MaterialDesign.of(found).to_option()).to_optional()
    return held if held is not None and held.design_tree is not None else None


def _origin(material: bpy.types.Material, /) -> bpy.types.ID:
    """What gives a material its look: the tree of its design, else the material whose nodes it shows baked, else itself."""
    design, tag = _design(material), OwnershipTag.read(NAMESPACE, material).to_optional()
    if design is not None and design.design_tree is not None:
        return design.design_tree
    return tag.source if tag is not None and tag.key == _BAKED and isinstance(tag.source, bpy.types.Material) else material


def _is_laid_over(material: bpy.types.Material, /) -> bool:
    """Whether nodes an artist added reach the output of a material beside those that show a bake."""

    def reaching(tree: bpy.types.ShaderNodeTree, /) -> bool:
        output, feeding, own = tree.get_output_node("CYCLES"), predecessors(tree), frozenset(KeyedTree.of(tree, NAMESPACE).nodes.values())
        reached = reachable(() if output is None else (output,), lambda node: feeding.get(node, ()))
        return any(node not in own and not isinstance(node, bpy.types.NodeReroute) for node in reached)

    return tree_of(material).map(reaching).default_value(value=False)


def _designed(library: MaterialLibrary, designs: Mapping[int, MaterialDesign], receiver: Receiver, /) -> Mapping[int, Surface]:
    """The surface each design forms, one for the slots of one material. Images and curves are read once."""

    @cache
    def strokes(source: bpy.types.Object, relative: bool) -> Outcome[tuple[Mapping[str, object], ...]]:  # ruff: ignore[boolean-annotated-positional-parameter]
        return read_strokes(source, receiver, NAMESPACE, relative=relative)

    over = msgspec.structs.replace(receiver, strokes=strokes)
    formed = {design.id_data: design.surface(library, over) for design in designs.values()}
    return {slot: formed[design.id_data] for slot, design in designs.items()}


def _texture_folder(*, packed: bool) -> Outcome[Path]:
    """Folder of baked images beside the open file. A file nobody saved has none, so a bake that is not to be kept goes to the folder of this session."""
    if packed and not bpy.data.filepath:
        return Error(Fault.of(Reason.UNMET, "This bake", "Its images are too large for the .blend file, or lie on several tiles", member="a saved file to stand beside"))
    folder = Path(bpy.path.abspath("//") if bpy.data.filepath else bpy.app.tempdir, "textures")
    return bpy_call(folder, folder.mkdir, parents=True, exist_ok=True).map(lambda _: folder)


def _plain(value: object, /) -> object:
    """States options by what they hold, a plane by the hash of its content."""
    match value:
        case numpy.ndarray():
            return content_hash(PlacedDesign, arrays=(value.astype(numpy.float64),))
        case Mapping():
            return {name: _plain(held) for name, held in value.items()}
        case _:
            return value


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ObjectBake"]
