"""Materials of the library, the open file and the asset libraries, found by word, photograph or color, shown at one real size, given to objects and kept for the next project."""

from collections.abc import Generator
from contextlib import closing, ExitStack, nullcontext
from dataclasses import dataclass, field
from functools import partial
from pathlib import Path
from typing import Annotated, Final, Self

import bpy
from expression import Error, identity, Ok, option
from expression.collections import seq
import msgspec
import numpy
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.icons import PREVIEWS
from rasm.addons.layout.buttons import Button
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.files import FileHandler, OpenFiles
from rasm.addons.operators.operator import Call, Draw, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.registration.declarations import Declarations
from rasm.addons.screens.areas import AreaQuery
from rasm.addons.settings.attachments import Attachment
from rasm.addons.settings.definitions import Update
from rasm.addons.theme import Metrics
from rasm.blend_files.assets.libraries import asset_libraries
from rasm.blend_files.assets.publishing import AssetMetadata, publish_assets
from rasm.blend_files.libraries import LibraryFile
from rasm.blend_files.registration import AssetDestination
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.conditions import ACTIVE_OBJECT
from rasm.datablocks.rna.structs import BpyStruct
from rasm.datablocks.rna.values import length_scale
from rasm.datablocks.rna.writes import write
from rasm.image_data.images import IMAGE_EXTENSIONS
from rasm.materials.designs.definitions import LIBRARY, Offered
from rasm.materials.designs.live import LIVE
from rasm.materials.designs.materials import active_item, MaterialDesign
from rasm.materials.designs.trees import DesignTree
from rasm.materials.slots import assign_material
from rasm.rasters.files.buffers import applied, rgba, srgb_curve, unassociated
from rasm.records.faults import Outcome, present
from rasm.records.progress import continued, portion
from rasm.records.transactions import commit
from rasm.textures.materials.appearances import Appearance, Comparison
from rasm.textures.materials.designs import Design
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.listing import Plane, Role
from rasm.textures.materials.search import AnswerKind, Look, Match, MaterialSearch, SearchEntry

# --- [VALUES] ---------------------------------------------------------------------------

_SIDE: Final = 6.0
"""Button heights across a picture."""

_PAGE: Final = 12
"""Pictures shown at a time."""

_SMALL: Final = 128
"""Pixels along a preview of unknown size."""

_USUAL: Final = Comparison()

# --- [TYPES] ----------------------------------------------------------------------------

# --- [QUERIES]


class Question(msgspec.Struct, frozen=True, kw_only=True):
    """What a person looks for, in meters and linear Rec.709."""

    text: str
    photograph: Path | None
    width: float
    color: tuple[float, float, float] | None
    comparison: Comparison


class MaterialQuery(bpy.types.PropertyGroup):
    """What is looked for among the materials, and how much of it every picture shows."""

    show: Annotated[bool, bpy.props.BoolProperty(name="Library", description="Find a material by word, photograph or color")]
    text: Annotated[
        str,
        bpy.props.StringProperty(
            name="Words", description="What people call it, a bond or finish it has, a control, or where it comes from. A misspelled word counts too", options={"TEXTEDIT_UPDATE"}
        ),
    ]
    photograph: Annotated[str, bpy.props.StringProperty(name="Photograph", description="Picture of a surface to look like", subtype="FILE_PATH", options={"PATH_SUPPORTS_BLEND_RELATIVE"})]
    photograph_width: Annotated[
        float,
        bpy.props.FloatProperty(
            name="It Shows", description="Length the photograph shows from left to right, which tells large bricks from small ones. 0 where nobody knows", min=0.0, soft_max=10.0, subtype="DISTANCE"
        ),
    ]
    use_color: Annotated[bool, bpy.props.BoolProperty(name="Color", description="Look for a color, picked from anything Blender shows")]
    color: Annotated[tuple[float, float, float], bpy.props.FloatVectorProperty(name="Color", size=3, min=0.0, soft_max=1.0, default=(0.35, 0.1, 0.04), subtype="COLOR")]
    texture: Annotated[
        float,
        bpy.props.FloatProperty(
            name="Color or Texture", description="0 compares colors alone, 1 patterns alone", min=0.0, max=1.0, default=_USUAL.texture / (_USUAL.color + _USUAL.texture), subtype="FACTOR"
        ),
    ]
    unmatched: Annotated[
        float, bpy.props.FloatProperty(name="Ignore up to", description="Share of the photograph that may match nothing, such as a window or a car", min=0.0, max=0.9, subtype="FACTOR")
    ]
    use_light: Annotated[bool, bpy.props.BoolProperty(name="Allow for the Light", description="Match a color seen in shade, at dusk or under a lamp", default=True)]
    use_direction: Annotated[bool, bpy.props.BoolProperty(name="Runs the Same Way", description="Count a pattern turned on its side as another one")]
    width: Annotated[
        float, bpy.props.FloatProperty(name="Pictures Show", description="Real width of every picture, so sizes compare", min=0.01, soft_min=0.1, soft_max=5.0, default=1.0, subtype="DISTANCE")
    ]
    page: Annotated[int, bpy.props.IntProperty(name="Page", min=1, default=1)]

    def question(self, unit: float, /) -> Question:
        """Reads what is looked for, `unit` the meters of one scene unit."""
        (red, green, blue), light = self.color, _USUAL if self.use_light else Comparison(stops=0.0, tint=0.0)
        counted = msgspec.structs.replace(light, color=1.0 - self.texture, texture=self.texture, unmatched=self.unmatched or None, upright=self.use_direction)
        return Question(
            text=self.text.strip(),
            photograph=Path(bpy.path.abspath(self.photograph)) if self.photograph else None,
            width=self.photograph_width * unit,
            color=(red, green, blue) if self.use_color else None,
            comparison=counted,
        )


class PictureChoice(bpy.types.PropertyGroup):
    """Picture a press is on, by its place among those found, with what its tooltip says."""

    index: Annotated[int, bpy.props.IntProperty(name="Material", min=0, options={"HIDDEN"})]
    note: Annotated[str, bpy.props.StringProperty(options={"HIDDEN", "SKIP_SAVE"})]


class KeptMaterial(AssetDestination):
    """Asset library a material goes to, and what else it is found by there."""

    words: Annotated[str, bpy.props.StringProperty(name="Other Words", description="What else people call it, the project or the client, with commas between")]


# --- [MATERIALS]


class OwnMaterial(SearchEntry, frozen=True, eq=False, kw_only=True):
    """A material of the open file, or one kept in a file of an asset library, `place` where a person finds it."""

    source: IdReference[bpy.types.Material] | LibraryFile
    place: str = "This File"

    @classmethod
    def of(cls, library: MaterialLibrary, material: bpy.types.Material, file: LibraryFile | None = None, place: str = "This File", /) -> Self:
        """Reads the words, the design and the preview of a material, the one `keep_material` gave it as wide as its design is shown and any other of unknown size."""
        data, preview, design = material.asset_data, material.preview, _tree(material).bind(lambda tree: tree.design(library)).to_option().to_optional()
        terms = () if data is None else (*(tag.name for tag in data.tags), data.description, data.catalog_simple_name)
        width = design.width if file is not None and design is not None and preview is not None and preview.is_image_custom else 0.0
        look = None if preview is None else _seen(library, preview, width)
        return cls(name=material.name, terms=tuple(filter(None, terms)), design=design, look=look, source=IdReference.of(material) if file is None else file, place=place)

    def load(self) -> Outcome[bpy.types.Material]:
        """Finds it in the open file, or copies it there from its library, where the copy made earlier serves again."""
        match self.source:
            case LibraryFile() as file:
                return file.append({bpy.types.Material: (self.name,)}, recursive=True, clear_asset_data=True, reuse_local_id=True).map(lambda held: _previewed(held[0]))
            case reference:
                return reference.resolve()


type _Source = tuple[IdReference[bpy.types.Material], str, str, tuple[int, ...]] | tuple[LibraryFile, str, int]


@dataclass(slots=True, eq=False)
class MaterialGallery:
    """What was found last, with a picture of each on the page shown. A search takes its steps on the main loop and gives way to the next."""

    addon: Addon
    looks: Path | None = None
    question: Question | None = None
    found: tuple[Match, ...] = ()
    message: str = ""
    current: bool = False
    _turn: int = 0
    _own: dict[_Source, tuple[OwnMaterial, ...]] = field(default_factory=dict)
    _search: tuple[object, Outcome[MaterialSearch]] | None = None
    _photograph: tuple[object, Outcome[Appearance]] | None = None
    _formed: dict[str | None, Look] = field(default_factory=dict)

    def ask(self, query: MaterialQuery, /) -> None:
        """Looks for what a query states, on its first page where that is new."""
        unit = length_scale(bpy.context.scene)
        asked, earlier = query.question(unit), self.question
        self.question = asked
        if asked != earlier and query.page != 1:
            query.page = 1
            return
        self._turn += 1
        self.current = self.addon.scheduler.run(self._asked(self._turn, self._answered(asked, query.page, query.width * unit))).is_ok()

    def page(self, number: int, /) -> tuple[int, tuple[Match, ...]]:
        """Matches of a page, counted from 1 and the last one past the end, with the place of the first among all."""
        first = max(0, min(number - 1, (len(self.found) - 1) // _PAGE)) * _PAGE
        return first, self.found[first : first + _PAGE]

    def _asked(self, turn: int, steps: Generator[float], /) -> Generator[float, None, Outcome[None]]:
        """Takes the steps of a search until the next begins. The next redraw asks again where another file, or an undo, cut it short."""
        try:
            with closing(steps):
                yield 0.0
                while turn == self._turn and (share := next(steps, None)) is not None:
                    yield share
        except GeneratorExit:
            self.current = False
            raise
        return Ok(None)

    # --- [SEARCH]

    def _answered(self, asked: Question, page: int, width: float, /) -> Generator[float]:
        """Answers with the materials read so far, then again once those that changed since are read."""
        match LIBRARY[self.addon]():
            case Error(faults):
                self.found, self.message = (), faults[0].message
                AreaQuery(space=bpy.types.SpaceProperties).redraw()
            case Ok(library):
                yield from self._shown(library, asked, page, width)
                sources = dict.fromkeys(_sources())
                if sources.keys() != self._own.keys():
                    self._own = {source: held for source, held in self._own.items() if source in sources}
                    for source in tuple(source for source in sources if source not in self._own):
                        self._own[source] = _materials_of(self.addon, library, source)
                        yield 0.5
                    yield from self._shown(library, asked, page, width)

    def _shown(self, library: MaterialLibrary, asked: Question, page: int, width: float, /) -> Generator[float]:
        """Finds the materials, one's own first among equals, and pictures a page of them."""
        like, own = self._like(library, asked), tuple(entry for held in self._own.values() for entry in held)
        answer = self._searched(library, own).bind(lambda search: like.bind(lambda seen: search.find(asked.text, like=seen, comparison=asked.comparison, least=0.5)))
        offered = (match for match in answer.default_value(()) if match.stage is None or match.stage.role in {Role.SUBSTANCE, *_LAID})
        self.found = tuple(sorted(offered, key=lambda match: (-match.score, match.entry is None)))
        self.message = answer.map(lambda _: _missed(self.found)).map_error(lambda faults: faults[0].message).merge()
        AreaQuery(space=bpy.types.SpaceProperties).redraw()
        yield 0.0
        yield from self._pictured(self.page(page)[1], width)

    def _searched(self, library: MaterialLibrary, own: tuple[OwnMaterial, ...], /) -> Outcome[MaterialSearch]:
        """Gathers the words of every material once for as long as one's own stay as they are, without the looks where this machine holds none, which the log says once."""
        if self._search is None or self._search[0] != own:
            whole = MaterialSearch.of(library, own, looks=self.looks)
            self._search = own, self.addon.log.to_option(whole).map(Ok).default_with(lambda: MaterialSearch.of(library, own))
        return self._search[1]

    def _like(self, library: MaterialLibrary, asked: Question, /) -> Outcome[Appearance | None]:
        """Measures the photograph once for any number of words, a color taking the place of those in it."""
        tint, shown = None if asked.color is None else Appearance.of_colors({asked.color: 1.0}), (asked.photograph, asked.width)
        if asked.photograph is None:
            return Ok(tint)
        if self._photograph is None or self._photograph[0] != shown:
            self._photograph = shown, Appearance.of(library, asked.photograph, width=asked.width)
        return self._photograph[1].map(lambda seen: seen if tint is None else msgspec.structs.replace(seen, colors=tint.colors))

    # --- [PICTURES]

    def _pictured(self, page: tuple[Match, ...], width: float, /) -> Generator[float]:
        """Pictures every match of a page at one real size, a design nobody measured formed first where this machine can."""
        previews, side = PREVIEWS[self.addon], bpy.app.render_preview_size
        self._formed = {match.text: self._formed[match.text] for match in page if match.text in self._formed}
        for index, match in enumerate(page):
            key = _picture_key(match, width)
            if previews.read((MaterialGallery, index), key).is_none():
                look = self._formed.get(match.text, match.look)
                if look is None or not all(look.extent):
                    formed = yield from continued(match.design(), Look.of)
                    look = formed.default_value(look)
                    self._formed |= {} if look is None or formed.is_error() else {match.text: look}
                picture = option.of_optional(look).bind(lambda held: self.addon.log.to_option(held.square(width, side))).map(_displayed)
                self.addon.log.faults(previews.written((MaterialGallery, index), key, picture))
                yield 0.5


class MaterialFinder(msgspec.Struct, frozen=True):
    """Words, a photograph or a color to look for, and what was found as pictures that go onto the object with one press.

    `looks` is the file of measured looks a search by photograph or color compares with, as `MaterialSearch.of` takes it.
    """

    looks: Path | None = None

    @property
    def prerequisites(self) -> Declarations:
        """What the pictures and the search are held in."""
        return PREVIEWS, LIBRARY, LIVE, GALLERY, QUERY

    def declarations(self, addon: Addon, /) -> Declarations:
        """Registers what a press does, and a photograph dropped on the properties of a material."""
        GALLERY[addon].looks = self.looks
        dropped = FileHandler(key="material_photograph", label="Find a Material", extensions=IMAGE_EXTENSIONS, importing=find_by_photograph, drop=frozenset({"PROPERTIES"}))
        return place_found_material, dropped

    @staticmethod
    def drawn(_addon: Addon, /) -> Outcome[Draw[BpyStruct]]:
        """Reads what was found last at each redraw."""
        return Ok(_drawn)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [READING]


def _tree(material: bpy.types.Material, /) -> Outcome[DesignTree]:
    return MaterialDesign.of(material).bind(lambda held: held.required)


def _sources() -> tuple[_Source, ...]:
    """Lists the materials of the open file and the files of every asset library on this machine, each with what tells that it changed."""
    worn = (
        (IdReference.of(held), held.name, MaterialDesign.of(held).map(lambda design: design.formed).default_value(""), () if held.preview is None else tuple(held.preview.image_size))
        for held in bpy.data.materials
        if not held.is_grease_pencil
    )
    kept = ((LibraryFile(path), shelf.name, path.stat().st_mtime_ns) for shelf in asset_libraries() if shelf.folder is not None for path in shelf.files().default_value(()))
    return (*worn, *kept)


def _materials_of(addon: Addon, library: MaterialLibrary, source: _Source, /) -> tuple[OwnMaterial, ...]:
    """Reads one material of the open file, or those a file of an asset library offers in a database of its own."""
    match source:
        case (LibraryFile() as file, shelf, _):
            with bpy.data.temp_data(filepath="") as data:
                names = file.contents(assets_only=True).map(lambda contents: contents.names(bpy.types.Material))
                held = names.bind(lambda offered: file.link({bpy.types.Material: offered}, data=data, assets_only=True) if offered else Ok(()))
                return tuple(OwnMaterial.of(library, material, file, shelf) for material in addon.log.to_option(held).default_value(()))
        case (reference, *_):
            return tuple(OwnMaterial.of(library, material) for material in reference.resolve().to_option().to_list())


def _seen(library: MaterialLibrary, preview: bpy.types.ImagePreview, width: float, /) -> Look | None:
    """Measures what a preview shows, `None` for one Blender has yet to render. One of unknown size is kept as small as it is shown, as an asset library can hold hundreds."""
    columns, rows = preview.image_size
    pixels = numpy.empty((rows, columns, 4), numpy.float32)
    if not pixels.size:
        return None
    preview.image_pixels_float.foreach_get(pixels.ravel())
    plane = unassociated(applied(srgb_curve(PyOpenColorIO.TRANSFORM_DIR_FORWARD), pixels[::-1]))
    look = Appearance.of(library, plane, width=width).map(lambda seen: Look(seen, plane, (width, width * rows / columns)))
    return look.bind(lambda held: Ok(held) if width else held.square(1.0, _SMALL).map(lambda small: msgspec.structs.replace(held, picture=small))).to_option().to_optional()


def _previewed(material: bpy.types.Material, /) -> bpy.types.Material:
    """Has Blender render the preview of a material anew, in place of the picture it is kept with."""
    if material.preview is not None:
        material.preview.is_image_custom = False
    return material


def _displayed(plane: Plane, /) -> Plane:
    """Encodes a picture as an icon holds it."""
    return applied(srgb_curve(PyOpenColorIO.TRANSFORM_DIR_INVERSE), rgba(plane))


# --- [PLACING]


def place_material(context: bpy.types.Context, item: bpy.types.Object, source: Design | bpy.types.Material, /, *, name: str | None = None) -> Outcome[bpy.types.Material]:
    """Gives the active slot of an object a design as a new material, or a material there is.

    A design another object wears goes on in a material of its own over the same tree, so that each object is
    formed by itself and an edit of the design reaches all of them.

    Returns:
        The material the object wears, or a fault with the object as it was.
    """
    match source:
        case Design():
            return MaterialDesign.place(context, item, source, name=name).map(lambda held: held.material)
        case material if material != item.active_material and material.users > material.use_fake_user and (tree := _tree(material)).is_ok():
            return tree.bind(lambda shared: MaterialDesign.place(context, item, shared, name=material.name, like=material)).map(lambda held: held.material)
        case material:
            with ExitStack() as scope:
                return commit(assign_material(scope, item, material).map(lambda _: material), scope)


def keep_material(material: bpy.types.Material, folder: Path, metadata: AssetMetadata, /, *, namespace: str, library: MaterialLibrary | None = None) -> Generator[float, None, Outcome[Path]]:
    """Writes a material with everything it reads into a file of its own in the folder of an asset library, in place of the one kept there earlier.

    Its picture there is its design at real size, by which `OwnMaterial.of` finds it again. A material
    without a design gets the preview Blender renders, as does every one without a `library` that forms designs here.

    Returns:
        The file, or a fault for a material that is gone or a file that cannot be written.

    Yields:
        Share done.
    """
    held, name = IdReference.of(material), bpy.path.clean_name(material.name)
    design = present(name, "library that forms its design", library).bind(lambda forming: _tree(material).bind(lambda tree: tree.design(forming)))
    look = yield from portion(continued(design, Look.of), start=0.0, share=0.5)
    picture = look.bind(lambda seen: seen.square(seen.extent[0], bpy.app.render_preview_size)).map(_displayed)

    def published(live: bpy.types.Material, /) -> Generator[float, None, Outcome[Path]]:
        preview = live.preview_ensure()
        for plane in picture.to_option().to_list() if preview is not None else ():
            preview.image_size = plane.shape[1], plane.shape[0]
            preview.image_pixels_float.foreach_set(numpy.ascontiguousarray(plane[::-1]).ravel())
        return (yield from publish_assets(folder, name, {live: metadata}, namespace=namespace))

    try:
        return (yield from portion(continued(held.resolve(), published), start=0.5, share=0.5))
    finally:
        seq.iter(_previewed)(held.resolve().to_option().to_list() if picture.is_ok() else ())


# --- [COMMANDS]


@Operator.of(PictureChoice, condition=ACTIVE_OBJECT & Offered(), describe=lambda call: call.properties.note)
def place_found_material(call: Call[PictureChoice]) -> Outcome[OperatorResult]:
    """Gives the selected objects the material of a picture, or lays a finish or wear over the design the active one wears."""
    context, index = call.context, call.properties.index

    def laid(stage: str, base: str, /) -> Outcome[OperatorResult]:
        tree = MaterialDesign.active(context).bind(lambda design: design.required).bind(lambda held: held.editable)
        return tree.map(lambda held: held.add(stage, base)).map(lambda _: Finished())

    def given(match: Match, item: bpy.types.Object, /) -> Outcome[OperatorResult]:
        others = tuple(other for other in context.selected_objects if other != item and hasattr(other.data, "materials"))
        source = match.entry.load() if isinstance(match.entry, OwnMaterial) else match.design()
        first = source.bind(lambda held: place_material(context, item, held, name=_title(match)))
        placed = first.bind(lambda material: Finished.of((first, *(place_material(context, other, material) for other in others))))
        for _ in placed.to_option().to_list():
            LIVE[call.addon].form((item, *others))
        return placed

    def pressed(match: Match, /) -> Outcome[OperatorResult]:
        if match.stage is not None and match.stage.role in _LAID:
            return laid(match.stage.name, "" if match.preset is None else match.preset.name)
        return active_item(context).bind(partial(given, match))

    return present("Library", f"material {index + 1}", next(iter(GALLERY[call.addon].found[index : index + 1]), None)).bind(pressed)


@Operator.of(KeptMaterial, condition=ACTIVE_OBJECT, invoke=Popup[KeptMaterial].dialog(), seed=lambda _call, _event: {"catalog": "Materials"}, icon="ASSET_MANAGER", options=frozenset())
def keep_active_material(call: Call[KeptMaterial]) -> Generator[float, None, Outcome[OperatorResult]]:
    """Keeps the active material in an asset library, for the next project and for whoever shares the library."""
    addon, words = call.addon, frozenset(filter(None, map(str.strip, call.properties.words.split(","))))
    library, packed = LIBRARY[addon]().to_option().to_optional(), LIVE[addon].store()
    chosen = MaterialDesign.active(call.context).bind(lambda held: packed.bind(lambda _: AssetDestination.chosen(call.properties)).map(lambda place: (held.material, *place)))

    def kept(held: tuple[bpy.types.Material, Path, str], /) -> Generator[float, None, Outcome[Path]]:
        material, folder, catalog = held
        metadata = AssetMetadata(catalog=catalog, tags=words, preferred_import_method="APPEND_REUSE")
        return (yield from keep_material(material, folder, metadata, namespace=addon.manifest.id, library=library))

    written = yield from continued(chosen, kept)
    GALLERY[addon].current = False
    return written.map(lambda path: Finished.wrote((path,)))


@Operator.of(invoke=OpenFiles(extensions=lambda _: IMAGE_EXTENSIONS), icon="IMAGE_DATA", options=frozenset())
def find_by_photograph(call: Call) -> Outcome[OperatorResult]:
    """Finds materials that look like a photograph."""
    return QUERY.read(call.addon, call.context).bind(lambda query: write(query, {"photograph": str(call.paths[0]), "show": True})).map(lambda _: Finished())


# --- [PANEL]


def _drawn(layout: bpy.types.UILayout, context: bpy.types.Context, _holder: BpyStruct, addon: Addon, /) -> None:
    for query in addon.log.to_option(QUERY.read(addon, context)).to_list():
        gallery = GALLERY[addon]
        if not gallery.current:
            gallery.ask(query)
        layout.use_property_split = False
        layout.prop(query, "text", text="", icon="VIEWZOOM", placeholder="Old brick, wet slate, Flemish")
        layout.prop(query, "photograph", text="", placeholder="Photograph")
        row = layout.row()
        row.prop(query, "use_color")
        color = row.row()
        color.active = query.use_color
        color.prop(query, "color", text="")
        if query.photograph or query.use_color:
            _likeness(layout, query, addon)
        if gallery.message:
            layout.label_multiline(text=gallery.message)
        _pictures(layout, context, query, gallery)


def _likeness(layout: bpy.types.UILayout, query: MaterialQuery, addon: Addon, /) -> None:
    """Draws what counts when pictures are compared, a color having no pattern or size to state."""
    header, body = layout.panel(addon.identifier("material_likeness"), default_closed=True)
    header.label(text="What Counts")
    if body is not None:
        body.use_property_split = True
        seq.iter(partial(body.prop, query))((*(("photograph_width", "texture", "unmatched", "use_direction") if query.photograph else ()), "use_light"))


def _pictures(layout: bpy.types.UILayout, context: bpy.types.Context, query: MaterialQuery, gallery: MaterialGallery, /) -> None:
    """Draws a page of what was found, each picture over the button that places it."""
    addon, metrics, region = gallery.addon, Metrics.read(context), context.region
    width, (first, page) = query.width * length_scale(context.scene), gallery.page(query.page)
    columns = 1 if region is None else max(1, int(region.width / metrics.unit / (_SIDE + 1.0)))
    grid = layout.grid_flow(row_major=True, columns=columns, even_columns=True)
    for index, match in enumerate(page):
        cell = grid.column(align=True)
        picture = PREVIEWS[addon].read((MaterialGallery, index), _picture_key(match, width)).bind(identity)
        cell.template_icon(icon_value=picture.map(lambda held: held.icon_id).default_value(0), scale=_SIDE)
        Button(OperatorCall(place_found_material, {"index": first + index, "note": _reason(match)}), text=_title(match), translate=False).draw(cell, context, addon)
    row = layout.row()
    row.prop(query, "width")
    if len(gallery.found) > _PAGE:
        row.prop(query, "page")
        row.label(text=f"of {-(-len(gallery.found) // _PAGE)}", translate=False)


# --- [WORDING]


def _title(match: Match, /) -> str:
    """Names a match after itself and every layer laid on it to answer the words, as slate with rain."""
    return ", ".join(dict.fromkeys((match.title, *(answer.text for answer in match.answers if answer.kind is AnswerKind.LAYER))))


def _place(match: Match, /) -> str:
    return match.entry.place if isinstance(match.entry, OwnMaterial) else match.source or "Library"


def _picture_key(match: Match, width: float, /) -> object:
    return match.title, match.text, _place(match), width


def _missed(found: tuple[Match, ...], /) -> str:
    """Tells which words nothing answers."""
    rows = zip(*(match.answers for match in found), strict=True)
    words = " ".join(row[0].word for row in rows if row[0].weight and not any(answer.worth for answer in row))
    return f"Nothing answers {words}. These come closest" if words else "" if found else "Nothing answers this"


def _reason(match: Match, /) -> str:
    """Tells what a press does, where the material comes from and what answered."""
    difference = match.difference
    texture = None if difference is None else difference.texture
    coarser = 1.0 if texture is None or texture.coarseness is None else texture.coarseness
    lines = (
        "Lays it over the design the active object wears" if match.stage is not None and match.stage.role in _LAID else "Gives it to the selected objects",
        _place(match),
        ", ".join(dict.fromkeys(answer.text for answer in match.answers if answer.text and answer.text != match.title)),
        "" if difference is None else f"{max(0.0, 1.0 - difference.color):.0%} alike in color",
        "" if texture is None else f"{max(0.0, 1.0 - texture.distance):.0%} alike in texture",
        "" if texture is None or texture.width is None else f"As large as this where the photograph shows {texture.width:.2g} m",
        f"About {coarser:.1f} times coarser" if coarser >= 1.3 else f"About {1.0 / coarser:.1f} times finer" if coarser <= 1.0 / 1.3 else "",
    )
    return "\n".join(filter(None, lines))


# --- [COMPOSITION] ----------------------------------------------------------------------

_LAID: Final = frozenset({Role.FINISH, Role.WEAR})
"""Stages that go over a design, where any other forms a material."""


def _changed(addon: Addon, /) -> nullcontext[Update]:
    def asked(query: BpyStruct, _context: bpy.types.Context, /) -> None:
        if isinstance(query, MaterialQuery) and query.show:
            GALLERY[addon].ask(query)

    return nullcontext(asked)


GALLERY: Final = Resource[MaterialGallery](made=lambda addon: nullcontext(MaterialGallery(addon)), renewed=lambda held: MaterialGallery(held.addon, held.looks))
"""What each enabled extension found last in the open file."""

QUERY: Final = Attachment(key="material_query", form=MaterialQuery, owner=bpy.types.WindowManager, update=_changed)
"""What a person looks for in this session."""

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MaterialFinder", "OwnMaterial", "keep_material", "place_material"]
