"""An object baked with everything it wears, each material by its design or by its shader nodes."""

from collections.abc import Callable, Collection, Generator, Iterable, Mapping
from contextlib import ExitStack
from functools import cache, partial
from itertools import starmap
from pathlib import Path
from types import MappingProxyType
from typing import Final, Self

import bpy
from expression import Error, Ok, option
from mathutils import Euler, Vector
import msgspec

from rasm.datablocks.ids.ownership import OwnershipTag
from rasm.datablocks.rna.values import length_scale
from rasm.datablocks.rna.writes import write
from rasm.materials.baking.nodes import node_losses, node_surface
from rasm.materials.baking.positions import rendered_materials, SurfaceDomain, UnwrappedObject
from rasm.materials.baking.surfaces import BakeSettings, form_slots, Formed, install_maps, PACKED_TEXELS, PlacedDesign, plain, ShownMaps, Surface, texture_folder
from rasm.materials.designs.materials import MaterialDesign
from rasm.materials.designs.sources import read_plane, read_strokes, Receiver
from rasm.materials.designs.trees import DesignTree, NAMESPACE
from rasm.materials.surfaces.fields import FACINGS
from rasm.nodes.trees.editing import tree_of
from rasm.nodes.trees.keys import KeyedTree
from rasm.nodes.trees.links import predecessors
from rasm.records.faults import accumulated, combined, completed, Fault, keyed, Outcome, Reason
from rasm.records.hashes import content_hash, ContentHash
from rasm.records.iterables import reachable
from rasm.records.progress import chained, continued, portion
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.listing import listed, Listing
from rasm.textures.materials.maps import MaterialFile, MaterialMaps, OpenPBR, Window
from rasm.textures.materials.programs import Raster

# --- [VALUES] ---------------------------------------------------------------------------

_BAKED: Final = "baked"

# --- [TYPES] ----------------------------------------------------------------------------


class ObjectBake(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """An object read once as it renders, with what each of its material slots wears.

    Every tile takes the controls of a design and the shader nodes as they stand when it is reached.
    After any other change `of` reads the object again, and takes over from an `earlier` bake what still holds.

    - `unwrapped`: The object, which holds until its mesh, its paint or what stands around it changes
    - `surfaces`: Surface of each slot that has a design or was given one
    - `origins`: What gives each slot its look, the tree of its design or the material its shader nodes are in
    - `asked`: What the object was read with
    """

    context: bpy.types.Context
    library: MaterialLibrary | None
    settings: BakeSettings
    unwrapped: UnwrappedObject
    surfaces: Mapping[int, Surface]
    origins: Mapping[int, bpy.types.ID]
    asked: tuple[object, ...]

    @classmethod
    def of(
        cls,
        context: bpy.types.Context,
        item: bpy.types.Object,
        library: MaterialLibrary | None = None,
        /,
        *,
        settings: BakeSettings | None = None,
        slots: Collection[int] | Callable[[bpy.types.Material], bool] | None = None,
        surfaces: Mapping[int, Surface] = MappingProxyType({}),
        earlier: Self | None = None,
    ) -> Outcome[Self]:
        """Reads an object and what it wears: a slot by the surface given for it, else by its design, else by its shader nodes.

        A material that shows an earlier bake of shader nodes stands for the material those nodes are in.

        - `settings`: By default those of the design in the active slot, or in the first slot that has one, else of the material there
        - `slots`: Slots to bake by number or by what they wear, by default all of them, those a modifier fills included
        - `earlier`: A bake of the object since which neither its mesh and paint nor what stands around it changed

        Returns:
            The bake, or a fault for an object that wears nothing, for a design without a library, or for designs on several UV maps.
        """
        unit = length_scale(context.scene)
        own, active = tuple(slot.material for slot in item.material_slots), item.active_material_index or 0

        def wanted(slot: int, material: bpy.types.Material, /) -> bool:
            return slots is None or (slots(material) if callable(slots) else slot in slots)

        filled = own if any(own) else rendered_materials(context, item).default_value(())
        ranked = sorted(((slot, held) for slot, held in enumerate(filled) if held is not None), key=lambda row: (not wanted(*row), _design(row[1]) is None, row[0] != active, row[0]))
        stated = next((design for _, held in ranked for design in MaterialDesign.of(held).to_option().to_list()), None)
        sampled = settings or (BakeSettings() if stated is None else stated.settings(unit))
        excluded = frozenset(() if stated is None or stated.excluded is None else stated.excluded.all_objects)
        named = frozenset(name for tree in bpy.data.node_groups if isinstance(tree, DesignTree) for name in tree.attributes)
        groups = None if surfaces else named & {group.name for group in item.vertex_groups}
        asked = (item, sampled.uv_map, sampled.space, sampled.surroundings, excluded, groups, len(own))

        def dressed(held: UnwrappedObject, /) -> Outcome[Self]:
            wearing = enumerate((*own, *held.materials[len(own) :]))
            worn = {slot: material for slot, material in wearing if material is not None and slot not in surfaces and wanted(slot, material)}
            designs = {slot: design for slot, material in worn.items() if (design := _design(material)) is not None}
            charts = dict.fromkeys(design.uv_map for design in designs.values())
            if settings is None and len(charts) > 1:
                return Error(Fault.of(Reason.INVALID, item, f"One bake covers one UV map, and its materials ask for {', '.join(name or 'the active one' for name in charts)}"))
            if designs and library is None:
                return Error(Fault.of(Reason.ABSENT, item, member=f"shader library for the design in slot {next(iter(designs)) + 1}"))
            formed = {} if library is None else _designed(library, designs, Receiver(item=item, frame=held.frame, unit=unit, pixels=cache(read_plane)))
            origins = {slot: _origin(material) for slot, material in worn.items()}
            made = cls(context=context, library=library, settings=sampled, unwrapped=held, surfaces={**formed, **surfaces}, origins=origins, asked=asked)
            return Ok(made) if made.tiles else Error(Fault.of(Reason.ABSENT, item, member="material to bake"))

        kept = earlier if earlier is not None and earlier.asked == asked else None
        return (sampled.unwrapped(context, item, excluded=excluded, groups=groups) if kept is None else Ok(kept.unwrapped)).bind(dressed)

    @property
    def draft(self) -> Self:
        """The same bake at a quarter of the rows and columns."""
        return msgspec.structs.replace(self, settings=self.settings.draft)

    @property
    def delivered(self) -> Self:
        """The same bake as another program is to get it. A design the artist laid nodes of their own over counts with them as the object shows both, where `show` forms the design anew below those nodes."""
        mixed = {slot: material for slot, material in self._worn.items() if slot in self.surfaces and _is_laid_over(material)}
        return msgspec.structs.replace(self, surfaces={slot: surface for slot, surface in self.surfaces.items() if slot not in mixed}, origins={**self.origins, **mixed})

    @property
    def _worn(self) -> Mapping[int, bpy.types.Material]:
        """What each slot wears now, those a modifier fills as the object was read."""
        item = self.unwrapped.receiver
        wearing = (*(slot.material for slot in item.material_slots), *self.unwrapped.materials[len(item.material_slots) :])
        return {slot: material for slot, material in enumerate(wearing) if material is not None}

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
    def filed(self) -> bool:
        """Whether `show` goes through image files, which the next bake of the same name writes again."""
        rows, columns = self.settings.shape
        return self.tiles != (1001,) or rows * columns > PACKED_TEXELS

    @property
    def losses(self) -> tuple[Fault, ...]:
        """Shading of its nodes that no property describes, which the bake leaves out."""
        return node_losses(self.nodes.values())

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
            return Error(Fault.of(Reason.OUTSIDE, self.unwrapped.receiver, chosen, member=f"one of the UDIM tiles {self.tiles}"))
        with ExitStack() as scope:
            laid = chained(self._measuring(chosen[0]), partial(self._raster, scope), share=0.8)
            return (yield from chained(laid, lambda raster: self._reading(None if channels is None else tuple(channels), raster), share=0.3))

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
            return Error(Fault.of(Reason.OUTSIDE, self.unwrapped.receiver, strays, member=f"the UDIM tiles {self.tiles}"))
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
        new one that remembers it shows them, so the next bake follows the nodes again, with the settings of the last.
        A slot given another material while the bake ran keeps that one. An object without a UV map gets one.

        The tile 1001 alone, of up to 4,096 texels a side, goes into images the .blend file holds, or with
        `packed` off into images of this session. Others go into files in `folder`, else in `textures` beside
        the .blend file, which holds them itself until somebody saves it. The step after 1 is the one that changes the object, so a
        caller can give it an undo step of its own. Properties in `channels` become controls of the
        material beside those its shading takes.

        - `name`: Name of the images, by default that of the object, and of its first material where others it wears are left out

        Returns:
            The materials that show the bake, or the fault of the first step that failed with the object as it was.

        Yields:
            Share done.
        """
        item, first = self.unwrapped.receiver, self.origins.get(self.slots[0])
        title = name or (item.name if first is None or self._worn.keys() <= set(self.slots) else f"{item.name} {first.name}")
        if item.library is not None:
            return Error(Fault.of(Reason.UNMET, item, "What it wears stands in the file it is linked from", member="a library override to show a bake on"))

        def shown(maps: MaterialMaps | dict[int, MaterialFile], /) -> Generator[float, None, Outcome[ShownMaps]]:
            same = {slot: material for slot, material in self._worn.items() if _origin(material) == self.origins.get(slot)}
            sources = {slot: source for slot, source in self.nodes.items() if slot in same}
            placed = yield from install_maps(
                self.context,
                maps,
                item,
                name=title,
                slots=tuple(slot for slot in self.slots if slot in same or slot not in self.origins),
                into={slot: f"{source.name} Baked" if same[slot] == source else same[slot] for slot, source in sources.items()},
                shared=shared,
                packed=packed,
                white_luminance=self.settings.white_luminance,
                namespace=NAMESPACE,
            )
            traced = placed.bind(lambda held: completed(_follow(source, same[slot], held.materials[slot]) for slot, source in sources.items()))
            return traced.bind(lambda _: placed)

        def baked(held: tuple[Listing, Path | None], /) -> Generator[float, None, Outcome[ShownMaps]]:
            asked = (*OpenPBR.properties(held[0]), *(FACINGS if self.nodes else ()), *channels)
            made = self.maps(channels=asked) if held[1] is None else self.write(held[1], name=bpy.path.clean_name(title), channels=asked)
            return (yield from chained(made, shown, share=0.75))

        return (
            yield from continued(
                combined(listed(None if self.library is None else self.library.listing), Ok(folder) if folder is not None else texture_folder() if self.filed else Ok(None)).outcome, baked
            )
        )

    # --- [TILES]

    def _baked(self, tile: int, path: Path, channels: tuple[str, ...] | None, /) -> Generator[float, None, Outcome[Path]]:
        """Bakes one tile to its file, or leaves the file of the same bake."""
        prior = MaterialFile.read(path).map(lambda file: file.source).default_value("") if path.is_file() else ""
        stated = self._identity(tile, channels) if prior else Ok("")
        if isinstance(stated, Error) or (prior and stated.ok == prior):
            return stated.map(lambda _: path)
        with ExitStack() as scope:

            def written(domain: SurfaceDomain, /) -> Generator[float, None, Outcome[Path]]:

                def streamed(raster: Raster, /) -> Generator[float, None, Outcome[Path]]:
                    read = partial(self._reading, channels, raster)
                    return (
                        yield from continued(
                            self._identity(tile, channels), lambda identity: MaterialMaps.stream(path, self.settings.shape, read, texels=2**23 if self._lit(domain) else 2**22, identity=identity)
                        )
                    )

                return (yield from chained(self._raster(scope, domain), streamed, share=0.05))

            return (yield from chained(self._measuring(tile), written, share=0.25))

    def _measuring(self, tile: int, /) -> Generator[float, None, Outcome[SurfaceDomain]]:
        return self.unwrapped.domain(tile, self.settings.shape, reach=self.settings.padding)

    def _lit(self, domain: SurfaceDomain, /) -> Mapping[int, bpy.types.Material]:
        """Materials baked from their shader nodes that lie on a tile, by slot."""
        worn = domain.worn
        return {slot: material for slot, material in self.nodes.items() if slot in worn}

    def _raster(self, scope: ExitStack, domain: SurfaceDomain, /) -> Generator[float, None, Outcome[Raster]]:
        """Lays everything the object wears over one tile, to be read while the scope is open."""

        def lit(over: SurfaceDomain, /) -> Outcome[Raster]:
            listing = None if self.library is None else self.library.listing
            return node_surface(scope, self.context, over, self._lit(over), white_luminance=self.settings.white_luminance, listing=listing)

        return (yield from continued(form_slots(domain, {**dict.fromkeys(self.nodes, lit), **self.surfaces}), partial(self.settings.raster, domain)))

    def _reading(self, channels: tuple[str, ...] | None, raster: Raster, window: Window | None = None, /) -> Generator[float, None, Outcome[MaterialMaps]]:
        """Reads the properties asked for, by default all that are stored, with the normals of shader nodes, which say how a surface faces beside its height."""
        asked = (*raster.listing.stored, *FACINGS) if channels is None and self.nodes else channels
        return self.settings.reading(raster, asked, window)

    def _identity(self, tile: int, channels: tuple[str, ...] | None, /) -> Outcome[str]:
        """Tells a bake of one tile from any other before a texel is measured, blank where a slot holds more than a design, which alone states what it forms."""

        def named(slots: frozenset[int], formed: Formed, /) -> Outcome[tuple[tuple[int, ...], object, ContentHash] | None]:
            match formed:
                case PlacedDesign(design, options):
                    return design.identity().map(lambda held: (tuple(sorted(slots)), plain(options), held))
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


def _follow(source: bpy.types.Material, worn: bpy.types.Material, shown: bpy.types.Material, /) -> Outcome[None]:
    """Has a material that shows baked nodes remember the one they are in, with the bake settings of the one worn before."""
    names = MaterialDesign.__annotations__.keys() - {"tree", "use_live", "formed", "in_place"}

    def sampled(prior: MaterialDesign, other: MaterialDesign, /) -> Outcome[object]:
        return write(other, {name: tuple(value) if isinstance(value := getattr(prior, name), Vector | Euler) else value for name in names})

    offered = worn != shown and MaterialDesign.of(shown).is_ok()
    copied = combined(MaterialDesign.of(worn), MaterialDesign.of(shown)).bind(sampled) if offered else Ok(None)
    return copied.bind(lambda _: OwnershipTag(key=_BAKED, source=source).write(NAMESPACE, shown))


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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ObjectBake"]
