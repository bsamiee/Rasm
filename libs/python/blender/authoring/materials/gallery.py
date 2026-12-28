"""Materials of the library, the open file and the asset libraries, found by word, photograph or color, shown at one real size, given to objects and kept for the next project."""

from collections.abc import Callable, Generator, Iterator
from contextlib import ExitStack, nullcontext
from dataclasses import dataclass, field
from functools import lru_cache, partial
from itertools import chain, islice
import math
from pathlib import Path
import time
from typing import Annotated, Final, override, Protocol, Self

import bpy
from expression import Error, identity, Ok, option
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import numpy
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.icons import PREVIEWS
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.items import Layout
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.files import FileHandler, OpenFiles
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.screens.areas import AreaQuery
from rasm.addons.settings.attachments import Attachment
from rasm.addons.settings.definitions import PropertyCallbacks
from rasm.addons.theme import Metrics
from rasm.blend_files.assets.libraries import asset_libraries
from rasm.blend_files.assets.publishing import AssetMetadata, publish_assets
from rasm.blend_files.libraries import LibraryFile
from rasm.blend_files.registration import AssetDestination
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.conditions import ACTIVE_OBJECT
from rasm.datablocks.rna.structs import BpyStruct
from rasm.datablocks.rna.values import length_scale
from rasm.datablocks.rna.writes import write
from rasm.materials.baking.surfaces import pack_session_images
from rasm.materials.designs.definitions import LIBRARY, Offered
from rasm.materials.designs.live import LIVE
from rasm.materials.designs.materials import active_item, MaterialDesign
from rasm.materials.designs.trees import DesignTree
from rasm.materials.slots import assign_material
from rasm.materials.texture_maps.marks import draw_marks, mark_photograph, MarkChoice, MarkedPhotograph, MARKS, read_photograph_colors
from rasm.materials.texture_maps.photographs import Photographs
from rasm.rasters.files.buffers import applied, rgba, srgb_curve, unassociated
from rasm.records.faults import combined, Fault, Outcome, present, Reason
from rasm.records.progress import continued, portion, threaded
from rasm.records.transactions import commit
from rasm.textures.materials.designs import Design
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.listing import Plane
from rasm.textures.materials.search import AnswerKind, Appearance, Comparison, Look, Match, MaterialSearch, SearchEntry
from rasm.textures.photographs import SurfacePart

# --- [VALUES] ---------------------------------------------------------------------------

_SIDE: Final = 6.0
"""Button heights across a picture."""

PAGE: Final = 12
"""Pictures shown at a time."""

_REST: Final = 0.25
"""Seconds a mark on a photograph has to stand still before it is measured again."""

_TEXTURE: Final = Comparison().texture / (Comparison().color + Comparison().texture)
"""Share of what counts that a photograph's pattern usually has."""

# --- [TYPES] ----------------------------------------------------------------------------

# --- [QUERIES]


class Question(msgspec.Struct, frozen=True, kw_only=True):
    """What a person looks for and how the answers are shown, lengths in units of the scene and the color in linear Rec.709. `part` is what of the photograph is the surface."""

    text: str
    photograph: Path | None
    photograph_width: float
    part: SurfacePart
    color: tuple[float, float, float] | None
    comparison: Comparison
    width: float
    page: int


class MaterialQuery(MarkedPhotograph, bpy.types.PropertyGroup):
    """What is looked for among the materials, and how much of it every picture shows."""

    show: Annotated[bool, bpy.props.BoolProperty(name="Library", description="Find a material by word, photograph or color")]
    text: Annotated[str, bpy.props.StringProperty(name="Words", description="Name, bond, finish, control or source. A misspelled word counts too", options={"TEXTEDIT_UPDATE"})]
    photograph: Annotated[
        str,
        bpy.props.StringProperty(
            name="Photograph",
            description="Picture of a surface to look like",
            subtype="FILE_PATH",
            options={"PATH_SUPPORTS_BLEND_RELATIVE"},
            update=lambda query, _context: query.unmark(new_file=True),
        ),
    ]
    photograph_width: Annotated[float, bpy.props.FloatProperty(name="It Shows", description="Width of what the photograph shows, 0 where nobody knows", min=0.0, soft_max=10.0, subtype="DISTANCE")]
    use_color: Annotated[bool, bpy.props.BoolProperty(name="Color", description="Look for a color, picked from anything Blender shows")]
    color: Annotated[tuple[float, float, float], bpy.props.FloatVectorProperty(name="Color", size=3, min=0.0, soft_max=1.0, default=(0.35, 0.1, 0.04), subtype="COLOR")]
    texture: Annotated[float, bpy.props.FloatProperty(name="Color or Texture", description="0 compares colors alone, 1 patterns alone", min=0.0, max=1.0, default=_TEXTURE, subtype="FACTOR")]
    unmatched: Annotated[float, bpy.props.FloatProperty(name="Ignore up to", description="Share of the photograph that is a window, a car or the like", min=0.0, max=0.9, subtype="FACTOR")]
    use_light: Annotated[bool, bpy.props.BoolProperty(name="Allow for the Light", description="Match a color seen in shade, at dusk or under a lamp", default=True)]
    use_direction: Annotated[bool, bpy.props.BoolProperty(name="Runs the Same Way", description="Count a pattern turned on its side as another one")]
    width: Annotated[float, bpy.props.FloatProperty(name="Pictures Show", description="Real width of every picture", min=0.01, soft_min=0.1, soft_max=5.0, default=1.0, subtype="DISTANCE")]
    page: Annotated[int, bpy.props.IntProperty(name="Page", min=1, default=1)]
    use_trials: Annotated[
        bool, bpy.props.BoolProperty(name="Show in the 3D View", description="Show these pictures along the lower edge of the 3D View too. Resting on one there tries it on the object", default=True)
    ]

    @override
    def spans(self, width: float, /) -> None:
        self.photograph_width = width

    @property
    def question(self) -> Question:
        """What the settings ask, those of a photograph left out where there is none."""
        photograph, (red, green, blue) = Path(bpy.path.abspath(self.photograph)) if self.photograph else None, self.color
        light = Comparison() if self.use_light else Comparison(stops=0.0, tint=0.0)
        compared = msgspec.structs.replace(light, color=1.0 - self.texture, texture=self.texture, unmatched=self.unmatched or None, upright=self.use_direction)
        color, comparison = (red, green, blue) if self.use_color else None, light if photograph is None else compared
        part = SurfacePart() if photograph is None else self.part
        return Question(text=self.text.strip(), photograph=photograph, photograph_width=self.photograph_width, part=part, color=color, comparison=comparison, width=self.width, page=self.page)


class PictureChoice(bpy.types.PropertyGroup):
    """Picture a press is on, by its place on the page."""

    index: Annotated[int, bpy.props.IntProperty(name="Material", min=0, options={"HIDDEN"})]


class KeptMaterial(AssetDestination):
    """Asset library a material goes to, and what else it is found by there."""

    words: Annotated[str, bpy.props.StringProperty(name="Other Words", description="What else people call it, the project or the client, with commas between")]


# --- [MATERIALS]


class OwnMaterial(SearchEntry, frozen=True, eq=False, kw_only=True):
    """A material of the open file, or one kept in a file of an asset library."""

    source: IdReference[bpy.types.Material] | LibraryFile

    @classmethod
    def of(cls, library: MaterialLibrary, material: bpy.types.Material, file: LibraryFile | None = None, place: str = "This File", /) -> Self:
        """Reads the words, the design and the preview of a material, the one `keep_material` gave it as wide as its design is shown and any other of unknown size."""
        data, preview, design = material.asset_data, material.preview, _tree(material).bind(lambda tree: tree.design(library)).to_option().to_optional()
        terms = () if data is None else (*(tag.name for tag in data.tags), data.description, data.catalog_simple_name)
        width = design.width if file is not None and design is not None and preview is not None and preview.is_image_custom else 0.0
        look = None if preview is None else _seen(library, preview, width)
        return cls(name=material.name, terms=tuple(filter(None, terms)), design=design, look=look, place=place, source=IdReference.of(material) if file is None else file)

    @property
    def icon(self) -> int:
        """Preview Blender keeps of a material of the open file, which it renders once somebody sees it, 0 for one in a library."""
        return 0 if isinstance(self.source, LibraryFile) else self.source.resolve().map(bpy.types.UILayout.icon).default_value(0)

    @property
    def preview(self) -> bpy.types.ImagePreview | None:
        """The pixels behind that icon, none for a material in a library."""
        return None if isinstance(self.source, LibraryFile) else self.source.resolve().map(lambda held: held.preview).default_value(None)

    def load(self) -> Outcome[bpy.types.Material]:
        """Finds it in the open file, or copies it there from its library, where the copy made earlier serves again."""
        match self.source:
            case LibraryFile() as file:
                return file.append({bpy.types.Material: (self.name,)}, recursive=True, clear_asset_data=True, reuse_local_id=True).map(lambda held: _previewed(held[0]))
            case reference:
                return reference.resolve()


type _Source = tuple[IdReference[bpy.types.Material], str, str, int] | tuple[LibraryFile, str, int]


class _Measure(Protocol):
    """Measures a selected part of a photograph at its physical width."""

    def __call__(self, library: MaterialLibrary, file: Path, /, *, part: SurfacePart | None, width: float) -> Outcome[Appearance]: ...


@dataclass(slots=True, eq=False)
class MaterialGallery:
    """What was found last, with a picture of each on the page shown, and which one a press gave last. A question is answered in steps on the main loop, which give way to those of the next."""

    addon: Addon
    asked: Question | None = None
    found: tuple[Match, ...] = ()
    message: str = ""
    width: float = 0.0
    given: Match | None = None
    _course: Iterator[float] = field(default_factory=lambda: iter(()))
    _files: tuple[_Source, ...] | None = None
    _own: dict[_Source, tuple[OwnMaterial, ...]] = field(default_factory=dict)
    _formed: dict[str | None, Look] = field(default_factory=dict)
    _measured: _Measure = field(default_factory=lambda: lru_cache(maxsize=1)(Appearance.of))
    _gathered: Callable[[Addon, MaterialLibrary, tuple[OwnMaterial, ...], Path | None], Outcome[MaterialSearch]] = field(default_factory=lambda: lru_cache(maxsize=1)(_searched))

    def ask(self, question: Question, unit: float, looks: Path | None, photographs: Photographs, /) -> None:
        """Looks for what a person asks, `unit` the meters of one unit of the scene."""
        self.asked, self.width, self._course = question, question.width * unit, self._answered(question, unit, looks, photographs)
        self.addon.scheduler.repeat(self._advance)

    def forget(self) -> Self:
        """Has the next redraw ask again, over what the file and the asset libraries hold by then. A file read before and unchanged since is not read again."""
        self.asked = self._files = None
        return self

    def page(self, number: int, /) -> tuple[tuple[int, Match], ...]:
        """Matches of a page by their place among all, the page counted from 1 and the last one past the end."""
        first = max(0, min(number - 1, (len(self.found) - 1) // PAGE)) * PAGE
        return tuple(islice(enumerate(self.found), first, first + PAGE))

    # --- [SEARCH]

    def _advance(self) -> Outcome[float | None]:
        return Ok(None if next(self._course, None) is None else 0.0)

    def _answered(self, question: Question, unit: float, looks: Path | None, photographs: Photographs, /) -> Generator[float]:
        """Answers with the materials read so far, then again once those that changed since are read. A search by look has Blender render the previews nobody saw yet."""
        match LIBRARY[self.addon]():
            case Error(faults):
                self.found, self.message = (), faults[0].message
                self.addon.log.faults(_redrawn())
            case Ok(library):
                yield from self._shown(library, question, unit, looks, photographs)
                if question.color is not None or question.photograph is not None:
                    seq.iter(lambda held: held.asset_generate_preview())(held for held in _surfaces() if held.preview is None or not all(held.preview.image_size))
                    yield 0.0
                self._files = _files() if self._files is None else self._files
                sources = dict.fromkeys((*map(_stated, _surfaces()), *self._files))
                if sources.keys() != self._own.keys():
                    self._own = {source: held for source, held in self._own.items() if source in sources}
                    unread = tuple(source for source in sources if source not in self._own)
                    for number, source in enumerate(unread, 1):
                        self._own[source] = self.addon.log.to_option(bpy_call(source[0], _materials_of, library, source).bind(identity)).default_value(())
                        self.message = f"Reading your own materials, {number} of {len(unread)}"
                        self.addon.log.faults(_redrawn())
                        yield 0.0
                    yield from self._shown(library, question, unit, looks, photographs)

    def _shown(self, library: MaterialLibrary, question: Question, unit: float, looks: Path | None, photographs: Photographs, /) -> Generator[float]:
        """Finds the materials, a color taking the place of those in the photograph, and pictures a page of them."""
        photograph, tint = question.photograph, None if question.color is None else Appearance.of_colors({question.color: 1.0})
        rested = time.monotonic() + (0.0 if question.part.is_whole else _REST)
        while time.monotonic() < rested:
            yield 0.0
        file = Ok(None) if photograph is None else photographs.develop(self.addon, photograph)
        seen = yield from continued(file, lambda held: threaded(self._seen(library, held, question, unit)))
        like = seen.map(lambda held: held if tint is None else tint if held is None else msgspec.structs.replace(held, colors=tint.colors))
        search = self._gathered(self.addon, library, tuple(chain.from_iterable(self._own.values())), looks)
        answer = combined(search, like).bind(lambda search, like: search.find(question.text, like=like, comparison=question.comparison, least=0.5))
        self.found, self.message = answer.default_value(()), answer.map(_missed).map_error(lambda faults: faults[0].message).merge()
        self.addon.log.faults(_redrawn())
        yield 0.0
        yield from self._pictured(question.page)

    def _seen(self, library: MaterialLibrary, file: Path | None, question: Question, unit: float, /) -> Generator[float, None, Outcome[Appearance | None]]:
        """Measures the photograph beside Blender, as somebody may be marking it meanwhile."""
        yield 0.0
        return Ok(None) if file is None else self._measured(library, file, part=question.part, width=question.photograph_width * unit)

    # --- [PICTURES]

    def icon(self, index: int, match: Match, /) -> int:
        """Picture of a match by its place, Blender's own preview for a material of the open file without one, 0 while there is none."""
        picture = PREVIEWS[self.addon].read((MaterialGallery, index % PAGE), self.key(match)).bind(identity)
        return picture.map(lambda held: held.icon_id).default_with(lambda: match.entry.icon if isinstance(match.entry, OwnMaterial) else 0)

    def preview(self, index: int, match: Match, /) -> bpy.types.ImagePreview | None:
        """The same picture with its pixels."""
        picture = PREVIEWS[self.addon].read((MaterialGallery, index % PAGE), self.key(match)).bind(identity)
        return picture.or_else_with(lambda: option.of_optional(match.entry.preview if isinstance(match.entry, OwnMaterial) else None)).to_optional()

    def _pictured(self, number: int, /) -> Generator[float]:
        """Pictures every match of a page at one real size, a design nobody measured formed first where this machine can."""
        previews, page = PREVIEWS[self.addon], self.page(number)
        self._formed = {match.text: self._formed[match.text] for _, match in page if match.text in self._formed}
        for index, match in page:
            slot, key, look = (MaterialGallery, index % PAGE), self.key(match), self._formed.get(match.text, match.look)
            if previews.read(slot, key).is_none():
                if look is None or not all(look.extent):
                    formed = yield from continued(match.design(), Look.of)
                    look = formed.default_value(look)
                    if look is not None and formed.is_ok():
                        self._formed[match.text] = look
                picture = option.of_optional(look).bind(lambda held: self.addon.log.to_option(held.square(self.width, bpy.app.render_preview_size))).map(_displayed)
                self.addon.log.faults(previews.written(slot, key, picture, notify=_redrawn))
                yield 0.0

    def key(self, match: Match, /) -> object:
        """What tells one picture from another."""
        return match.title, match.text, match.entry, self.width


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [READING]


def _searched(addon: Addon, library: MaterialLibrary, own: tuple[OwnMaterial, ...], looks: Path | None, /) -> Outcome[MaterialSearch]:
    """Gathers the words of every material, without the looks where this machine holds none, which the log says once."""
    return addon.log.to_option(MaterialSearch.of(library, own, looks=looks)).map(Ok).default_with(lambda: MaterialSearch.of(library, own))


def _tree(material: bpy.types.Material, /) -> Outcome[DesignTree]:
    return MaterialDesign.of(material).bind(lambda held: held.required)


def _surfaces() -> tuple[bpy.types.Material, ...]:
    return tuple(held for held in bpy.data.materials if not held.is_grease_pencil)


def _stated(material: bpy.types.Material, /) -> _Source:
    """States a material of the open file with what tells that it changed: its name, the bake it shows and its preview."""
    preview = material.preview
    codes = numpy.empty(0 if preview is None else math.prod(preview.image_size), numpy.int32)
    if preview is not None and codes.size:
        preview.image_pixels.foreach_get(codes)
    return IdReference.of(material), material.name, MaterialDesign.of(material).map(lambda design: design.formed).default_value(""), hash(codes.tobytes())


def _files() -> tuple[_Source, ...]:
    """Lists the files of every asset library on this machine beside the open one, each with when it was written."""
    current, stated = Path(bpy.data.filepath), catch(Path.stat, exception=OSError)
    paths = ((shelf.name, path) for shelf in asset_libraries() for path in shelf.files().default_value(()) if path != current)
    return tuple((LibraryFile(path), name, held.st_mtime_ns) for name, path in paths for held in stated(path).to_option().to_list())


def _materials_of(library: MaterialLibrary, source: _Source, /) -> Outcome[tuple[OwnMaterial, ...]]:
    """Reads one material of the open file, or those a file of an asset library offers in a database of its own."""
    match source:
        case (LibraryFile() as file, shelf, _):
            with bpy.data.temp_data(filepath="") as data:
                names = file.contents(assets_only=True).map(lambda contents: contents.names(bpy.types.Material))
                held = names.bind(lambda offered: file.link({bpy.types.Material: offered}, data=data, assets_only=True) if offered else Ok(()))
                return held.map(lambda materials: tuple(OwnMaterial.of(library, material, file, shelf) for material in materials))
        case (reference, *_):
            return Ok(tuple(OwnMaterial.of(library, material) for material in reference.resolve().to_option().to_list()))


def _seen(library: MaterialLibrary, preview: bpy.types.ImagePreview, width: float, /) -> Look | None:
    """Measures what a preview shows, `None` for one Blender has yet to render. One of unknown size is kept as small as it is shown, as an asset library can hold hundreds."""
    columns, rows = preview.image_size
    pixels = numpy.empty((rows, columns, 4), numpy.float32)
    if not pixels.size:
        return None
    preview.image_pixels_float.foreach_get(pixels.ravel())
    plane = applied(srgb_curve(PyOpenColorIO.TRANSFORM_DIR_FORWARD), pixels[::-1])
    look = Appearance.of(library, unassociated(plane), width=width).map(lambda seen: Look(seen, plane, (width, width * rows / columns)))
    return look.bind(lambda held: Ok(held) if width else held.square(1.0, 128).map(lambda small: msgspec.structs.replace(held, picture=small))).to_option().to_optional()


def _previewed(material: bpy.types.Material, /) -> bpy.types.Material:
    """Has Blender render the preview of a material anew, in place of the picture it is kept with."""
    if material.preview is not None:
        material.preview.is_image_custom = False
    return material


def _displayed(plane: Plane, /) -> Plane:
    """Encodes a picture as an icon holds it."""
    return applied(srgb_curve(PyOpenColorIO.TRANSFORM_DIR_INVERSE), rgba(plane))


# --- [PLACING]


def place_material(item: bpy.types.Object, source: Design | bpy.types.Material, /, *, name: str | None = None) -> Outcome[bpy.types.Material]:
    """Gives the active slot of an object a design as a new material, or a material there is.

    A design another object wears goes on in a material of its own over the same tree, so that each object is
    formed by itself and an edit of the design reaches all of them.

    Returns:
        The material the object wears, or a fault with the object as it was.
    """
    match source:
        case Design():
            return MaterialDesign.place(item, source, name=name).map(lambda held: held.material)
        case material if material != item.active_material and material.users > material.use_fake_user and (tree := _tree(material)).is_ok():
            return tree.bind(lambda shared: MaterialDesign.place(item, shared, like=material)).map(lambda held: held.material)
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
    picture = combined(design, look).bind(lambda formed, seen: seen.square(formed.width, bpy.app.render_preview_size)).map(_displayed)

    def pictured(preview: bpy.types.ImagePreview, /) -> None:
        for plane in picture.to_option().to_list():
            preview.image_size = plane.shape[1], plane.shape[0]
            preview.image_pixels_float.foreach_set(plane[::-1].ravel().tolist())

    def published(live: bpy.types.Material, /) -> Generator[float, None, Outcome[Path]]:
        shown = present(live, "preview to be chosen by", live.preview_ensure()).map(pictured)
        return (yield from continued(shown, lambda _: publish_assets(folder, name, {live: metadata}, namespace=namespace)))

    try:
        return (yield from portion(continued(held.resolve(), published), start=0.5, share=0.5))
    finally:
        for live in held.resolve().to_option().to_list() if picture.is_ok() else ():
            _previewed(live)


# --- [COMMANDS]


def _pressed(call: Call[PictureChoice], /) -> Outcome[Match]:
    """Finds the match a picture shows."""
    index, page = call.properties.index, QUERY.read(call.addon, call.context).map(lambda query: GALLERY[call.addon].page(query.page))
    return page.bind(lambda shown: present("Library", f"material {index + 1}", next((match for _, match in shown[index : index + 1]), None)))


@Operator.of(PictureChoice, condition=ACTIVE_OBJECT & Offered(), describe=lambda call: _pressed(call).map(_reason).default_value(""))
def place_found_material(call: Call[PictureChoice]) -> Outcome[OperatorResult]:
    """Gives the selected objects the material of a picture, or lays a finish or wear over the design the active one wears."""
    context = call.context

    def laid(match: Match, place: str, /) -> Outcome[OperatorResult]:
        tree = MaterialDesign.active(context).bind(lambda design: design.required)
        return combined(tree, match.design()).bind(lambda held, layer: held.edit(match.library, {place: layer})).map(lambda _: Finished())

    def given(match: Match, item: bpy.types.Object, /) -> Outcome[OperatorResult]:
        items = item, *(other for other in context.selected_objects if other != item and hasattr(other.data, "materials"))
        source = match.entry.load() if isinstance(match.entry, OwnMaterial) else match.design()
        first = source.bind(lambda held: place_material(item, held, name=material_title(match)))
        LIVE[call.addon].form(items if first.bind(_tree).is_ok() else ())
        return first.bind(lambda material: Finished.of((first, *(place_material(other, material) for other in items[1:]))))

    def pressed(match: Match, /) -> Outcome[OperatorResult]:
        GALLERY[call.addon].given = match
        return active_item(context).bind(partial(given, match)) if match.layer is None else laid(match, match.layer)

    return _pressed(call).bind(pressed)


def _chosen(call: Call[KeptMaterial], /) -> Outcome[tuple[bpy.types.Material, Path, AssetMetadata]]:
    """Reads what a person keeps, the library it goes to and what it is found by there."""
    words = frozenset(filter(None, map(str.strip, call.properties.words.split(","))))
    chosen = combined(MaterialDesign.active(call.context), AssetDestination.chosen(call.properties))
    return chosen.map(lambda held, place: (held.material, place[0], AssetMetadata(catalog=place[1], tags=words, preferred_import_method="APPEND_REUSE")))


def _replaced(call: Call[KeptMaterial], /) -> Outcome[str]:
    """Tells that the library holds a file of that name, which goes."""
    paths = _chosen(call).map(lambda held: held[1] / f"{bpy.path.clean_name(held[0].name)}.blend")
    return paths.map(lambda path: f"Replaces {path.name}, which the library holds already" if path.is_file() else "")


@Operator.of(
    KeptMaterial, condition=ACTIVE_OBJECT, invoke=Popup[KeptMaterial].dialog(message=_replaced), seed=lambda _call, _event: {"catalog": "Materials"}, icon="ASSET_MANAGER", options=frozenset()
)
def keep_active_material(call: Call[KeptMaterial]) -> Generator[float, None, Outcome[OperatorResult]]:
    """Keeps the active material in an asset library, for the next project and for whoever shares the library."""
    addon = call.addon
    library, chosen = LIBRARY[addon]().to_option().to_optional(), pack_session_images().bind(lambda _: _chosen(call))
    written = yield from continued(chosen, lambda held: keep_material(*held, namespace=addon.manifest.id, library=library))
    GALLERY[addon].forget()
    return written.map(lambda path: Finished.wrote((path,)))


def find_by_photograph(call: Call) -> Outcome[OperatorResult]:
    """Finds materials that look like a photograph."""
    asked = QUERY.read(call.addon, call.context).bind(lambda query: write(query, {"photograph": str(call.paths[0]), "show": True}))
    return asked.bind(lambda _: _redrawn()).map(lambda _: Finished())


def mark_sought_photograph(photographs: Photographs, call: Call[MarkChoice], /) -> Outcome[OperatorResult]:
    """Shows the photograph in an Image Editor, to drag four corners onto a rectangle of the surface and a line onto something known. What lies outside does not count, and a picture taken at an angle is seen straight on."""
    return mark_photograph(call.addon, call.context, *_sought(photographs, call), whole=call.properties.use_whole)


def read_sought_colors(photographs: Photographs, call: Call[MarkChoice], /) -> Generator[float, None, Outcome[OperatorResult]]:
    """Lists the colors of the surface, to turn off those of anything else, as mortar, a car or the sky."""
    return (yield from read_photograph_colors(call.addon, *_sought(photographs, call)))


def _sought(photographs: Photographs, call: Call[MarkChoice], /) -> tuple[Outcome[Path], Callable[[], Outcome[MaterialQuery]]]:
    """The photograph looked for and what finds its marks."""
    addon = call.addon
    selected = QUERY.read(addon, call.context).map(lambda query: query.photograph)

    def find() -> Outcome[MaterialQuery]:
        return selected.bind(lambda path: QUERY.read(addon, bpy.context).filter_with(lambda query: query.photograph == path, lambda _: Fault.of(Reason.ABSENT, path)))

    return selected.bind(lambda path: photographs.develop(addon, Path(bpy.path.abspath(path)))), find


# --- [PANEL]


def _redrawn() -> Outcome[None]:
    for space in (bpy.types.SpaceProperties, bpy.types.SpaceView3D):
        AreaQuery(space=space).redraw()
    return Ok(None)


def material_finder(looks: Path | None, photographs: Photographs, /) -> Layout:
    """Offers fields for words, a photograph or a color to look for, over what was found as pictures that go onto the object with one press.

    Args:
        looks: File of measured looks a photograph or color is compared with, as `MaterialSearch.of` takes it.
        photographs: What develops the files of a phone or camera.

    Returns:
        Items for a panel. A photograph dropped on the properties of a material is looked for too.
    """
    extensions = photographs.extensions
    finding = Operator.of(invoke=OpenFiles(extensions=extensions), icon="IMAGE_DATA", options=frozenset())(find_by_photograph)
    dropped = FileHandler(key="material_photograph", label="Find a Material", extensions=extensions, importing=finding, drop=frozenset({"PROPERTIES"}))
    mark = Operator.of(MarkChoice, icon="MESH_PLANE", options=frozenset())(partial(mark_sought_photograph, photographs))
    colors = Operator.of(MarkChoice, icon="COLOR", options=frozenset())(partial(read_sought_colors, photographs))
    reached = (PREVIEWS, LIBRARY, LIVE, GALLERY, QUERY, place_found_material, dropped, *MARKS, mark, colors)
    return Layout(partial(_drawn, looks, photographs, OperatorCall(mark), OperatorCall(colors)), prerequisites=reached)


def _drawn(looks: Path | None, photographs: Photographs, mark: OperatorCall, colors: OperatorCall, layout: bpy.types.UILayout, context: bpy.types.Context, _holder: BpyStruct, addon: Addon, /) -> None:
    for query in addon.log.to_option(QUERY.read(addon, context)).to_list():
        gallery, question = GALLERY[addon], query.question
        if gallery.asked is not None and question.page > 1 and msgspec.structs.replace(gallery.asked, width=question.width, page=question.page) != question:
            query.page, question = 1, msgspec.structs.replace(question, page=1)
        if gallery.asked != question:
            gallery.ask(question, length_scale(context.scene), looks, photographs)
        layout.use_property_split = False
        layout.prop(query, "text", text="", icon="VIEWZOOM", placeholder="Old brick, wet slate, Flemish")
        layout.prop(query, "photograph", text="", placeholder="Photograph")
        row = layout.row()
        row.prop(query, "use_color")
        color = row.row()
        color.active = query.use_color
        color.prop(query, "color", text="")
        if query.photograph or query.use_color:
            header, body = layout.panel(addon.identifier("material_likeness"), default_closed=True)
            header.label(text="What Counts")
            if body is not None:
                body.use_property_split = True
                if query.photograph:
                    draw_marks(body, context, addon, query, mark, colors)
                seq.iter(partial(body.prop, query))((*(("photograph_width", "texture", "unmatched", "use_direction") if query.photograph else ()), "use_light"))
        if gallery.message:
            layout.label_multiline(text=gallery.message)
        width = 0.0 if context.region is None else context.region.width / Metrics.read(context).unit
        grid = layout.grid_flow(row_major=True, columns=max(1, int(width / (_SIDE + 1.0))), even_columns=True)
        for index, match in gallery.page(query.page):
            cell = grid.column(align=True)
            cell.template_icon(icon_value=gallery.icon(index, match), scale=_SIDE)
            Button(OperatorCall(place_found_material, {"index": index % PAGE}), text=material_title(match), translate=False).draw(cell, context, addon)
        layout.prop(query, "use_trials")
        row = layout.row()
        row.prop(query, "width")
        if len(gallery.found) > PAGE:
            row.prop(query, "page")
            row.label(text=f"of {-(-len(gallery.found) // PAGE)}", translate=False)


# --- [WORDING]


def material_title(match: Match, /) -> str:
    """Names a match after itself and every layer laid on it to answer the words, as slate with rain."""
    return ", ".join(dict.fromkeys((match.title, *(answer.text for answer in match.answers if answer.kind is AnswerKind.LAYER))))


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
        "Gives it to the selected objects" if match.layer is None else "Lays it over the design the active object wears",
        match.source or "Library",
        ", ".join(dict.fromkeys(answer.text for answer in match.answers if answer.text and answer.text != match.title)),
        "" if difference is None else f"{max(0.0, 1.0 - difference.color):.0%} alike in color",
        "" if texture is None else f"{max(0.0, 1.0 - texture.distance):.0%} alike in texture",
        "" if texture is None or texture.width is None else f"As large as this where the photograph shows {texture.width:.2g} m",
        f"About {coarser:.1f} times coarser" if coarser >= 1.3 else f"About {1.0 / coarser:.1f} times finer" if coarser <= 1.0 / 1.3 else "",
    )
    return "\n".join(filter(None, lines))


# --- [COMPOSITION] ----------------------------------------------------------------------


def _reopened(addon: Addon, /) -> dict[str, PropertyCallbacks[MaterialQuery]]:
    def reopened(_query: MaterialQuery, _context: bpy.types.Context, /) -> None:
        GALLERY[addon].forget()

    return {"show": {"update": reopened}}


GALLERY: Final = Resource[MaterialGallery](made=lambda addon: nullcontext(MaterialGallery(addon)), renewed=MaterialGallery.forget)
"""What each enabled extension found last in the open file."""

QUERY: Final = Attachment(key="material_query", form=MaterialQuery, owner=bpy.types.WindowManager, callbacks=_reopened)
"""What a person looks for in this session. The asset libraries are looked through again each time the finder opens."""

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["OwnMaterial", "keep_material", "material_finder", "place_material"]
