"""Commands that make a material from picture files: a texture set as it is, or one laid from pictures of a surface and steered with a brush."""

from collections.abc import Callable, Container, Generator, Iterable, Mapping
from contextlib import ExitStack, nullcontext
from dataclasses import dataclass, field
from enum import auto
from functools import partial, reduce
from itertools import starmap, takewhile
import math
from pathlib import Path
import time
from types import MappingProxyType
from typing import Annotated, Final, override, Self

import bpy
from expression import Error, identity, Ok
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button, JobProgress
from rasm.addons.layout.forms import properties
from rasm.addons.lifecycle.callbacks import Handler, Startup
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.files import OpenFiles
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult, Report
from rasm.addons.panels import EditorRegion, Panel
from rasm.addons.registration.declarations import Declarations
from rasm.addons.screens.areas import AreaQuery
from rasm.addons.settings.attachments import Attachment
from rasm.addons.settings.definitions import property_definitions
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.evaluation.updates import when_updated
from rasm.datablocks.ids.blocks import build_id
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.conditions import ACTIVE_OBJECT
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import DescribedEnum, enum_items
from rasm.datablocks.rna.structs import BpyStruct
from rasm.datablocks.rna.values import length_scale
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.image_data.images import IMAGE_EXTENSIONS
from rasm.image_data.pixels import read_pixels, write_pixels
from rasm.materials.baking.positions import unfold, uv_density
from rasm.materials.baking.surfaces import install_maps, PACKED_TEXELS, ShownMaps, texture_folder
from rasm.materials.designs.materials import active_item
from rasm.materials.designs.trees import NAMESPACE
from rasm.materials.slots import assign_material
from rasm.materials.surfaces.outputs import install_surface
from rasm.materials.texture_maps.marks import draw_marks, mark_photograph, MarkChoice, MarkedPhotograph, MARKS, read_photograph_colors
from rasm.materials.texture_maps.sets import Textured
from rasm.nodes.trees.editing import emptied
from rasm.rasters.files.buffers import applied, pack_array, srgb_curve, unpack_array
from rasm.rasters.files.formats import jpeg_decoded, jpeg_encoded
from rasm.records.faults import accumulated, combined, completed, Fault, Outcome, present, Reason
from rasm.records.hashes import ContentHash, file_hash
from rasm.records.names import label, words
from rasm.records.progress import continued, portion, threaded
from rasm.records.transactions import commit
from rasm.textures.materials.maps import MaterialFile, MaterialMaps, OpenPBR
from rasm.textures.materials.texture_sets import TextureSet
from rasm.textures.photographs import SurfacePart
from rasm.textures.synthesis.exemplars import Exemplar
from rasm.textures.synthesis.plans import PatchPlan
from rasm.textures.synthesis.solver import Guide, stroke_directions, Synthesis

# --- [VALUES] ---------------------------------------------------------------------------

_SHOWN: Final = 1024
"""Texels on the longer side of the picture somebody paints over."""

_REST: Final = 1.0
"""Seconds without a brush after which strokes are kept."""

_USUAL: Final = Synthesis(size=(2.0, 2.0))

# --- [TYPES] ----------------------------------------------------------------------------


class TextureImport(bpy.types.PropertyGroup):
    """Texture placement and relief controls in the file browser."""

    openpbr: Annotated[bool, bpy.props.BoolProperty(name="OpenPBR", description="Use OpenPBR shading and native map values in place of Principled BSDF", default=True)]
    projection: Annotated[
        str,
        bpy.props.EnumProperty(
            name="Projection",
            items=enum_items(item for item in Descriptor.of(bpy.types.ShaderNodeTexImage, "projection", bpy.types.EnumProperty).prop.enum_items if item.identifier in {"FLAT", "BOX"}),
            default="FLAT",
        ),
    ]
    projection_blend: Annotated[float, bpy.props.FloatProperty(name="Box Blend", min=0.0, max=1.0, subtype="FACTOR")]
    uv_map: Annotated[str, bpy.props.StringProperty(name="UV Map", description="UV layer used by image sampling and tangent normals")]
    repeat: Annotated[tuple[float, float], bpy.props.FloatVectorProperty(name="Repeat", size=2, default=(1.0, 1.0))]
    opacity_channel: Annotated[str, bpy.props.EnumProperty(name="Opacity Channel", items=enum_items((channel, channel, None) for channel in ("Color", "Alpha")), default="Color")]
    deform: Annotated[bool, bpy.props.BoolProperty(name="Displacement", description="Use the selected height map for material displacement")]
    displacement_scale: Annotated[float, bpy.props.FloatProperty(name="Scale", subtype="DISTANCE", default=1.0)]
    midlevel: Annotated[float, bpy.props.FloatProperty(name="Midlevel", description="Texture value at rest", default=0.5)]


class Photographs(msgspec.Struct, frozen=True, kw_only=True):
    """Files of a phone or camera somebody may choose as a photograph, none by default. `rasm.rasters.files.photos` has all three.

    - `suffixes`: Their endings
    - `developed`: Turns one into a picture every reader takes, once for each folder, and leaves any other file where it is
    - `distinct`: Leaves out what a camera wrote twice
    """

    suffixes: frozenset[str] = frozenset()
    developed: Callable[[Path, Path], Outcome[Path]] = lambda file, _folder: Ok(file)
    distinct: Callable[[Iterable[Path]], tuple[Path, ...]] = tuple

    @property
    def extensions(self) -> tuple[str, ...]:
        """Endings of every file to choose from."""
        return tuple(sorted({*IMAGE_EXTENSIONS, *self.suffixes}))

    def develop(self, addon: Addon, file: Path, part: SurfacePart | None = None, /) -> Outcome[Path]:
        """Keeps the developed photograph in the user folder and a cut of it for this session."""
        return _developing(self, addon)(file, part)


class Photographed:
    """How a picture of a surface is used."""

    width: Annotated[
        float, bpy.props.FloatProperty(name="Picture Width", description="Length of the surface the picture shows from left to right", subtype="DISTANCE", min=0.0001, soft_max=10.0, default=1.0)
    ]
    evened: Annotated[
        float,
        bpy.props.FloatProperty(
            name="Even Light Past", description="Take out changes in brightness wider than this, as light falling across a photograph. 0 keeps the brightness as it is", subtype="DISTANCE", min=0.0
        ),
    ]
    weight: Annotated[float, bpy.props.FloatProperty(name="Share", description="How readily pieces come from this picture beside the others", min=0.0, soft_max=4.0, default=1.0)]
    turns: Annotated[
        int, bpy.props.IntProperty(name="Turns", description="Ways a piece may lie around the circle, 1 upright alone, 2 upside down too, 4 on its sides as well", min=1, max=24, default=1)
    ]
    use_mirror: Annotated[bool, bpy.props.BoolProperty(name="Mirror", description="Pieces may also lie mirrored")]


class RepeatingTile:
    """What is laid from pictures of a surface."""

    size: Annotated[
        tuple[float, float],
        bpy.props.FloatVectorProperty(name="Tile Size", description="Width and height of what is laid", size=2, subtype="XYZ_LENGTH", min=0.0001, soft_max=20.0, default=_USUAL.size),
    ]
    use_repeat: Annotated[tuple[bool, bool], bpy.props.BoolVectorProperty(name="Repeat", description="Whether it goes on without a seam sideways, and upward", size=2, default=_USUAL.periodic)]
    use_whole_repeats: Annotated[
        bool,
        bpy.props.BoolProperty(name="Whole Courses", description="Take the nearest size that holds whole bricks, tiles or threads, so none is cut where the material repeats", default=_USUAL.whole),
    ]
    texels: Annotated[int, bpy.props.IntProperty(name="Texels", description="Texels on the longer side, fewer where the pictures hold less detail", min=64, soft_min=512, max=16384, default=4096)]
    effort: Annotated[float, bpy.props.FloatProperty(name="Effort", description="Times each patch is tried again in search of a better fit", min=0.0, soft_max=10.0, default=_USUAL.effort)]
    seed: Annotated[int, bpy.props.IntProperty(name="Seed", description="Another number lays the patches another way", min=0)]
    strength: Annotated[float, bpy.props.FloatProperty(name="Brush Strength", description="How much what is painted counts beside a visible seam", min=0.0, soft_max=10.0, default=Guide().strength)]
    relief: Annotated[
        float, bpy.props.FloatProperty(name="Color or Relief", description="What pieces are matched by, 0 color alone and 1 relief and gloss alone", min=0.0, max=1.0, default=0.5, subtype="FACTOR")
    ]
    patch: Annotated[float, bpy.props.FloatProperty(name="Patch Size", description="Side of the pieces, 0 for the size the pictures suggest", min=0.0, subtype="DISTANCE")]
    overlap: Annotated[float, bpy.props.FloatProperty(name="Overlap", description="Share of a piece laid over the ones before it", min=0.0, max=0.9, default=_USUAL.overlap, subtype="FACTOR")]
    reuse: Annotated[float, bpy.props.FloatProperty(name="Variety", description="How much showing one place of a picture again counts against it", min=0.0, soft_max=1.0, default=_USUAL.reuse)]
    feather: Annotated[float, bpy.props.FloatProperty(name="Blend", description="Width over which two pieces mix along their seam", min=0.0, subtype="DISTANCE")]
    use_leveling: Annotated[bool, bpy.props.BoolProperty(name="Level", description="Shift pieces in tone and height until they meet", default=_USUAL.leveled)]
    uv_map: Annotated[str, bpy.props.StringProperty(name="UV Map", description="Blank uses the active UV map")]


class PictureFile(bpy.types.PropertyGroup):
    """One file of a picture, of which a scan has several."""

    path: Annotated[str, bpy.props.StringProperty(name="File", subtype="FILE_PATH", options={"PATH_SUPPORTS_BLEND_RELATIVE"})]


class TilePicture(Photographed, MarkedPhotograph, bpy.types.PropertyGroup):
    """A photograph of the surface, or the files of one scan of it."""

    files: Annotated["bpy.types.bpy_prop_collection_idprop[PictureFile]", bpy.props.CollectionProperty(name="Files", type=PictureFile)]

    @override
    def spans(self, width: float, /) -> None:
        self.width = width

    @property
    def paths(self) -> tuple[Path, ...]:
        """Its files on this machine."""
        return tuple(Path(bpy.path.abspath(file.path)) for file in self.files if file.path)

    @property
    def surface(self) -> SurfacePart:
        """What of a photograph is the surface, and all of a scan, whose files show nothing else."""
        return self.part if len(self.files) == 1 else SurfacePart()


class PhotographedTile(RepeatingTile, bpy.types.PropertyGroup):
    """What a material is laid from."""

    pictures: Annotated["bpy.types.bpy_prop_collection_idprop[TilePicture]", bpy.props.CollectionProperty(name="Pictures", type=TilePicture)]


class TileChoice(Photographed, RepeatingTile, bpy.types.PropertyGroup):
    """What the pictures chosen show, and what is laid from them."""


class LayChoice(bpy.types.PropertyGroup):
    """How much is laid again."""

    use_anew: Annotated[bool, bpy.props.BoolProperty(name="Everything", description="Lay all but what is kept again", options={"SKIP_SAVE"})]


class Layer(DescribedEnum):
    """What a brush says over the picture of what was laid."""

    COLOR = auto(), "Paint the colors you want, darker or the green of moss. Pieces that show them come there"
    COURSES = auto(), "Draw lines for courses, boards or grain to run along"
    DETAIL = auto(), "Paint white where much is to go on and black where little is"
    KEEP = auto(), "Paint over what stays as it is"
    BARE = auto(), "Paint over what is left open, as a doorway"


class LayerChoice(bpy.types.PropertyGroup):
    """Layer to paint, or to wipe."""

    layer: Annotated[str, bpy.props.EnumProperty(name="Layer", items=enum_items(Layer), options={"HIDDEN"})]
    clear: Annotated[bool, bpy.props.BoolProperty(name="Clear", options={"HIDDEN", "SKIP_SAVE"})]


class _Ground(msgspec.Struct, frozen=True):
    """What patches are chosen for: the tile, and of each picture its files, what is in them, and what of it is the surface with its width and its rows and columns."""

    size: tuple[float, float]
    whole: bool
    periodic: tuple[bool, bool]
    patch: tuple[float, float] | None
    pictures: tuple[tuple[tuple[str, ...], tuple[ContentHash, ...], tuple[SurfacePart, float, tuple[int, int]]], ...]

    def follows(self, before: "_Ground", /) -> bool:
        """Whether patches chosen before can be gone on from.

        Returns:
            Whether the tile is the same and its pictures are too, others added behind them or none. A picture is the same by what is in it, wherever it lies, or by its files, which somebody may have retouched but not cut to another size.
        """
        one, other = ((held.size, held.whole, held.periodic, held.patch) for held in (self, before))
        same = (span == size and (files == paths or content == held) for (files, content, span), (paths, held, size) in zip(self.pictures, before.pictures, strict=False))
        return one == other and len(self.pictures) >= len(before.pictures) and all(same)


class _Order(msgspec.Struct, frozen=True, eq=False, kw_only=True):
    """What one press asks for, read from the settings, lengths in meters.

    - `develop`: Turns a file of a camera, or the part of it that is the surface, into one that can be read
    - `pictures`: Files of each picture, the width they show and what of them is the surface, and `uses` what makes an exemplar of its maps
    - `strokes`: What is painted in each layer, `(rows, columns, 4)`, its last lane 0 where no brush went
    - `folder`: Where a tile goes that is too large for the .blend file
    """

    name: str
    uv_map: str
    texels: int
    relief: float
    strength: float
    synthesis: Synthesis
    develop: Callable[[Path, SurfacePart], Outcome[Path]]
    pictures: tuple[tuple[tuple[Path, ...], float, SurfacePart], ...]
    uses: tuple[Callable[..., Exemplar], ...]
    strokes: Mapping[str, NDArray[numpy.uint8]]
    folder: Path | None

    def ground(self, exemplars: tuple[Exemplar, ...], /) -> Outcome[_Ground]:
        """States what the patches are chosen for, the files of each picture read once for what is in them."""
        tile, contents = self.synthesis, completed(completed(map(file_hash, files)) for files, _, _ in self.pictures)
        return contents.map(
            lambda held: _Ground(
                size=tile.size,
                whole=tile.whole,
                periodic=tile.periodic,
                patch=tile.patch,
                pictures=tuple(
                    (tuple(map(str, files)), tuple(content), (part, width, exemplar.maps.extent)) for (files, width, part), content, exemplar in zip(self.pictures, held, exemplars, strict=True)
                ),
            )
        )


class _Patches(msgspec.Struct, frozen=True, eq=False):
    """Patches for a later press to go on from, `finished` unless somebody stopped it, with the strokes they follow."""

    ground: _Ground
    plan: PatchPlan
    finished: bool
    strokes: Mapping[str, NDArray[numpy.uint8]]


class _Kept(msgspec.Struct, frozen=True, kw_only=True):
    """What the .blend file keeps with a material that was laid.

    - `patches`: `_Patches` in few bytes, read where a press goes on from them
    - `shape`, `pitch`: Rows and columns of the tile, and the meters between them
    - `picture`: JPEG of what was laid, for somebody to paint over, blank until it was shown once
    - `painted`: Strokes of each layer in few bytes, `(rows, columns, 4)`, their last lane 0 where no brush went
    - `images`: Image of each layer, whose texels Blender does not save
    """

    patches: bytes
    shape: tuple[int, int]
    pitch: float
    finished: bool
    picture: bytes = b""
    painted: Mapping[str, bytes] = msgspec.field(default_factory=dict)
    images: Mapping[str, bpy.types.Image | None] = msgspec.field(default_factory=dict)


class _Chosen(msgspec.Struct, frozen=True, eq=False):
    """Patches chosen from some exemplars, and what is kept of them."""

    exemplars: tuple[Exemplar, ...]
    plan: PatchPlan
    kept: _Kept


class _Laid(msgspec.Struct, frozen=True, eq=False):
    """What a material was last laid from, with the picture of it somebody paints over in an image for each layer."""

    kept: _Kept
    picture: NDArray[numpy.uint8]
    layers: Mapping[str, IdReference[bpy.types.Image]]

    @classmethod
    def of(cls, kept: _Kept, layers: Mapping[str, IdReference[bpy.types.Image]] = MappingProxyType({}), /) -> Self:
        """Goes by the picture as the file gives it back, which texels are compared with in this session and in later ones."""
        blank = numpy.empty((0, 0, 3), numpy.uint8)
        return cls(kept, jpeg_decoded(kept.picture).default_value(blank) if kept.picture else blank, layers)

    def images(self) -> dict[str, bpy.types.Image]:
        """The layers there are, those somebody deleted left out."""
        return {layer: image for layer, held in self.layers.items() for image in held.resolve().to_option().to_list()}

    def strokes(self) -> dict[str, NDArray[numpy.uint8]]:
        """What is painted in each layer, one without an image as the file keeps it."""
        shown = {layer: _brushed(image, self.picture) for layer, image in self.images().items()}
        held = {layer: catch(STROKES.decode, exception=msgspec.DecodeError)(data) for layer, data in self.kept.painted.items() if layer not in shown}
        return {layer: plane for layer, found in {**held, **shown}.items() for plane in found.to_option().to_list()}

    def painted(self, brushed: Container[IdReference[bpy.types.Image]] | None = None, /) -> Self:
        """Takes the strokes of every layer into what is kept, or those of some images alone."""
        read = {layer: image for layer, image in self.images().items() if brushed is None or self.layers[layer] in brushed}
        return self.keeping({layer: plane for layer, image in read.items() for plane in _brushed(image, self.picture).to_option().to_list()})

    def keeping(self, strokes: Mapping[str, NDArray[numpy.uint8]], /) -> Self:
        """Keeps these strokes in place of what was painted in their layers, a layer without a stroke not at all."""
        still = {layer: data for layer, data in self.kept.painted.items() if layer not in strokes}
        return msgspec.structs.replace(self, kept=msgspec.structs.replace(self.kept, painted={**still, **_packed(strokes)}))

    def shown(self, images: Mapping[str, bpy.types.Image], strokes: Mapping[str, NDArray[numpy.uint8]], /) -> Outcome[None]:
        """Fills the image of each layer with the picture and what is painted over it. One that shows it already is left alone, as Blender asks to save every image written to."""
        rows, columns = self.picture.shape[:2]

        def filled(image: bpy.types.Image, plane: NDArray[numpy.uint8] | None, /) -> Outcome[None]:
            if tuple(image.size) != (columns, rows):
                image.scale(columns, rows)
            wanted = _painted(self.picture, None if plane is None else _fitted(plane, self.picture.shape))
            same = _codes(image).map(lambda codes: numpy.array_equal(codes, wanted)).default_value(value=False)
            return Ok(None) if same else write_pixels(image, wanted.astype(numpy.float32) / numpy.float32(255.0))

        return completed(filled(image, strokes.get(layer)) for layer, image in images.items()).map(lambda _: None)


@dataclass(slots=True, eq=False)
class LaidMaterials:
    """What each material was laid from, by its session UID, as it keeps it in the .blend file. An undo takes both back alike."""

    addon: Addon
    held: dict[int, _Laid] = field(default_factory=dict)
    _brushed: set[IdReference[bpy.types.Image]] = field(default_factory=set)
    _heard: float = 0.0

    def find(self, material: bpy.types.Material, /) -> _Laid | None:
        """What a material was laid from, read from the file where this session has not laid it. A copy goes on from what its original kept, in layers of its own."""
        uid = material.session_uid
        if uid not in self.held and (kept := _stored(material)) is not None:
            self.held[uid] = _Laid.of(msgspec.structs.replace(kept, images={}))
        return self.held.get(uid)

    def keep(self, material: bpy.types.Material, laid: _Laid, /) -> Outcome[None]:
        """Holds what a material was laid from, in the file too."""
        self.held[material.session_uid] = laid
        return LAYING.write(material, msgspec.structs.replace(laid.kept, images=laid.images())) if material.is_editable else Ok(None)

    def restore(self) -> Outcome[None]:
        """Shows the layers of an opened or appended file as somebody left them, as Blender saves no texel of an image nobody packed. A material whose record cannot be read is named."""
        fresh = (material for material in bpy.data.materials if material.is_editable and material.session_uid not in self.held)
        return accumulated(LAYING.read(material).bind(lambda held, material=material: held.map(partial(self._taken, material)).default_value(Ok(None))) for material in fresh).map(lambda _: None)

    def undone(self) -> Outcome[None]:
        """Follows an undo or redo, which takes what a material keeps back or forth with the file, and the strokes on its images by steps of their own."""

        def followed(material: bpy.types.Material, laid: _Laid, /) -> Outcome[None]:
            kept = _stored(material)
            if kept is None or (msgspec.structs.replace(kept, images={}) == laid.kept and _references(self._named(material, kept)) == laid.layers):
                return Ok(None)
            return self._taken(material, kept, laid.picture).bind(lambda _: self.keep(material, self.held[material.session_uid]))

        return accumulated(followed(material, laid) for material, laid in self._live() if material.is_editable).map(lambda _: None)

    def _named(self, material: bpy.types.Material, kept: _Kept, /) -> dict[str, bpy.types.Image]:
        """The images a record names, but for those another material paints on, as that of a copy names the ones of its original."""
        others = {held for uid, laid in self.held.items() if uid != material.session_uid for held in laid.layers.values()}
        return {layer: image for layer, image in kept.images.items() if image is not None and IdReference.of(image) not in others}

    def _taken(self, material: bpy.types.Material, kept: _Kept, before: NDArray[numpy.uint8] | None = None, /) -> Outcome[None]:
        """Goes on from a record, its images filled as it says. After an undo an image Blender calls changed holds the strokes instead, over the picture of the record or the one from `before`."""
        laid = _Laid.of(msgspec.structs.replace(kept, images={}))
        images = self._named(material, kept) if laid.picture.size else {}
        painted = {layer: _brushed(image, laid.picture, before) for layer, image in images.items() if before is not None and image.is_dirty}
        followed = laid.keeping({layer: plane for layer, found in painted.items() for plane in found.to_option().to_list()})
        self.held[material.session_uid] = msgspec.structs.replace(followed, layers=_references(images))
        return followed.shown(images, followed.strokes())

    def save(self) -> Outcome[None]:
        """Keeps what was painted since with every material, for a file about to be saved, and gives a copy a record that names no image of its original."""
        return accumulated(self.keep(material, laid.painted()) for material in bpy.data.materials if (laid := self.find(material)) is not None).map(lambda _: None)

    def notice(self, updates: tuple[bpy.types.DepsgraphUpdate, ...], /) -> Outcome[None]:
        """Hears a brush on any layer. Its strokes are kept once it rests, as a file saved by itself asks nobody."""
        brushed = {IdReference.of(image) for update in updates if isinstance(image := update.id, bpy.types.Image)}
        if not brushed.isdisjoint(held for laid in self.held.values() for held in laid.layers.values()):
            self._heard = time.monotonic()
            self._brushed |= brushed
            self.addon.scheduler.repeat(self.rest, after=_REST, persistent=False)
        return Ok(None)

    def rest(self) -> Outcome[float | None]:
        """Keeps the strokes once no brush moved for a moment, or answers how long that still is."""
        left = self._heard + _REST - time.monotonic()
        if left > 0.0:
            return Ok(left)
        brushed, self._brushed = self._brushed, set()
        touched = ((material, laid) for material, laid in self._live() if any(held in brushed for held in laid.layers.values()))
        return accumulated(self.keep(material, laid.painted(brushed)) for material, laid in touched).map(lambda _: None)

    def _live(self) -> tuple[tuple[bpy.types.Material, _Laid], ...]:
        return tuple((material, self.held[material.session_uid]) for material in bpy.data.materials if material.session_uid in self.held)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _shared_name(paths: Iterable[Path], /) -> str:
    """Words the names of some files open with, blank where they share none."""
    shared = takewhile(lambda row: len(set(row)) == 1, zip(*(words(path.stem) for path in paths), strict=False))
    return " ".join(first for first, *_ in shared)


def _unmatched(paths: Iterable[Path], /) -> tuple[Report, ...]:
    return tuple(("INFO", f"{path.name} matches no map kind") for path in paths)


# --- [TEXTURE_SETS]


def _texture_controls(layout: bpy.types.UILayout, context: bpy.types.Context, setup: TextureImport, _addon: Addon, /) -> None:
    layout.prop(setup, "openpbr")
    layout.prop(setup, "projection")
    match setup.projection, context.active_object:
        case "BOX", _:
            layout.prop(setup, "projection_blend")
        case _, bpy.types.Object(data=bpy.types.Mesh() as mesh):
            layout.prop_search(setup, "uv_map", mesh, "uv_layers")
        case _:
            layout.prop(setup, "uv_map")
    layout.prop(setup, "repeat")
    layout.prop(setup, "opacity_channel")
    layout.prop(setup, "deform")
    relief = layout.column()
    relief.enabled = setup.deform
    relief.prop(setup, "displacement_scale")
    relief.prop(setup, "midlevel")


@Operator.of(TextureImport, condition=ACTIVE_OBJECT, invoke=OpenFiles[TextureImport](extensions=IMAGE_EXTENSIONS), draw=_texture_controls)
def import_texture_set(call: Call[TextureImport]) -> Outcome[OperatorResult]:
    """Shade the active object with the texture files chosen, a new material named by the words their names share. An object without a UV map gets one."""

    def assigned(found: Textured, unmatched: tuple[Path, ...]) -> Outcome[OperatorResult]:
        if not found.maps:
            return Ok(Cancelled(reason="No chosen file matches a map kind"))
        form = call.properties
        chosen = {name: getattr(form, name) for name in ("openpbr", "projection", "projection_blend", "uv_map", "opacity_channel", "midlevel")}
        setup = msgspec.structs.replace(found, **chosen, repeat=(form.repeat[0], form.repeat[1]), displacement_scale=form.displacement_scale if form.deform else None)
        name = _shared_name(path for path in call.paths if path not in unmatched) or label(setup.ownership.key)

        def shaded(rollback: ExitStack, item: bpy.types.Object, /) -> Outcome[None]:
            chart = form.uv_map if form.projection == "BOX" else unfold(rollback, call.context, item, item, form.uv_map, repeats=True)
            laid = setup if isinstance(item.data, bpy.types.Mesh) and chart in item.data.uv_layers else msgspec.structs.replace(setup, uv_map=chart)
            made = setup.ownership.acquire(call.addon.manifest.id, lambda: bpy_call(name, bpy.data.materials.new, name).bind(emptied), scope=rollback)
            surfaced = made.bind(lambda material: install_surface(material, laid.outputs(), call.addon.manifest.id, method="BOTH" if form.deform else None, scope=rollback))
            return surfaced.bind(partial(assign_material, rollback, item))

        with ExitStack() as rollback:
            return commit(active_item(call.context).bind(lambda item: bpy_call(item, shaded, rollback, item).bind(lambda held: held)).map(lambda _: Finished(reports=_unmatched(unmatched))), rollback)

    return Textured.from_paths(call.paths).bind(lambda found: assigned(*found))


# --- [PICTURES]


def _fitted(plane: NDArray[numpy.uint8], shape: tuple[int, ...], /) -> NDArray[numpy.uint8]:
    """Lays a plane over a raster of another size."""
    down, across = (numpy.arange(count) * size // count for count, size in zip(shape, plane.shape[:2], strict=False))
    return plane[down[:, None], across]


def _references(images: Mapping[str, bpy.types.Image], /) -> dict[str, IdReference[bpy.types.Image]]:
    return {layer: IdReference.of(image) for layer, image in images.items()}


def _codes(image: bpy.types.Image, /) -> Outcome[NDArray[numpy.uint8]]:
    """Reads what an image holds in eight bits."""
    return read_pixels(image).map(lambda pixels: numpy.rint(255.0 * pixels).astype(numpy.uint8))


def _brushed(image: bpy.types.Image, *pictures: NDArray[numpy.uint8]) -> Outcome[NDArray[numpy.uint8]]:
    """What differs from a picture in an image and was not erased, by the one of these pictures it shows most of."""

    def over(codes: NDArray[numpy.uint8], picture: NDArray[numpy.uint8], /) -> NDArray[numpy.uint8]:
        held = _fitted(codes, picture.shape)
        mask = (held[..., :3] != picture).any(axis=2) & (held[..., 3] > 127)
        return numpy.dstack((held[..., :3], numpy.full(mask.shape, 255, numpy.uint8))) * mask[..., None]

    return _codes(image).map(lambda codes: min((over(codes, picture) for picture in pictures if picture.size), key=lambda plane: float(plane[..., 3].mean())))


def _painted(picture: NDArray[numpy.uint8], strokes: NDArray[numpy.uint8] | None, /) -> NDArray[numpy.uint8]:
    """States a picture as an image holds it, with strokes over it."""
    whole = numpy.dstack((picture, numpy.full(picture.shape[:2], 255, numpy.uint8)))
    return whole if strokes is None else numpy.where(strokes[..., 3:] > 0, strokes, whole)


def _changed(now: Mapping[str, NDArray[numpy.uint8]], then: Mapping[str, NDArray[numpy.uint8]], /) -> NDArray[numpy.bool]:
    """Texels where something was painted or wiped since, but for what is kept, which changes nothing by itself."""
    none = numpy.zeros((1, 1, 4), numpy.uint8)
    shape = next((plane.shape for plane in (*now.values(), *then.values())), none.shape)
    pairs = ((_fitted(held.get(layer, none), shape) for held in (now, then)) for layer in {*now, *then} - {Layer.KEEP})
    return reduce(numpy.logical_or, ((one != other).any(axis=2) for one, other in pairs), numpy.zeros(shape[:2], numpy.bool))


def _packed(strokes: Mapping[str, NDArray[numpy.uint8]], /) -> dict[str, bytes]:
    """States the layers somebody painted in few bytes, some 20 KB for one with a dozen long strokes."""
    return {layer: msgspec.msgpack.encode(plane, enc_hook=pack_array) for layer, plane in strokes.items() if plane[..., 3].any()}


def _stored(material: bpy.types.Material, /) -> _Kept | None:
    """What the file keeps of a material that was laid, none where it keeps nothing this release reads."""
    return LAYING.read(material).to_option().bind(identity).to_optional()


def _guide(strokes: Mapping[str, NDArray[numpy.uint8]], strength: float, /) -> Guide:
    """What the strokes ask of the patches."""
    went = {layer: plane[..., 3] > 0 for layer, plane in strokes.items() if plane[..., 3].any()}
    codes = {layer: strokes[layer][..., :3].astype(numpy.float32) / 255.0 for layer in went}
    missing = numpy.float32(numpy.nan)

    def colored() -> NDArray[numpy.float32]:
        light = applied(srgb_curve(PyOpenColorIO.TRANSFORM_DIR_FORWARD), codes[Layer.COLOR])
        return numpy.pad(numpy.where(went[Layer.COLOR][..., None], light, missing), ((0, 0), (0, 0), (0, 1)), constant_values=missing)

    return Guide(
        wanted={"base_color": colored()} if Layer.COLOR in went else {},
        direction=stroke_directions(went[Layer.COURSES]) if Layer.COURSES in went else None,
        amount=numpy.where(went[Layer.DETAIL], codes[Layer.DETAIL].mean(axis=2), missing) if Layer.DETAIL in went else None,
        strength=strength,
        kept=went.get(Layer.KEEP),
        covered=~went[Layer.BARE] if Layer.BARE in went else None,
    )


# --- [REPEATING_TILES]


def _tile(addon: Addon, context: bpy.types.Context, /) -> Outcome[tuple[bpy.types.Material, PhotographedTile]]:
    """The material an editor shows, or that of the active object, with what it is laid from."""
    shown = getattr(context, "material", None) or (None if context.active_object is None else context.active_object.active_material)
    return present(context, "active material", shown).bind(lambda material: TILE.read(addon, material).map(lambda tile: (material, tile)))


def _developing(photographs: Photographs, addon: Addon, /) -> Callable[[Path, SurfacePart | None], Outcome[Path]]:
    """Takes both folders before a worker reads the pictures."""
    folder, cuts = addon.folder / "photographs", Path(bpy.app.tempdir, "photographs")

    def read(file: Path, part: SurfacePart | None, /) -> Outcome[Path]:
        return photographs.developed(file, folder).bind(lambda held: Ok(held) if part is None else part.cut(held, cuts))

    return read


def _ordered(
    name: str,
    tile: RepeatingTile,
    pictures: Iterable[tuple[tuple[Path, ...], Photographed, SurfacePart]],
    strokes: Mapping[str, NDArray[numpy.uint8]],
    unit: float,
    developing: Callable[[Path, SurfacePart], Outcome[Path]],
    /,
) -> Outcome[_Order]:
    """Reads the settings, `unit` the meters of one length of the scene."""
    held = tuple((files, picture, part) for files, picture, part in pictures if files)
    across, down = (length * unit for length in tile.size)
    synthesis = Synthesis(
        size=(across, down),
        whole=tile.use_whole_repeats,
        periodic=(tile.use_repeat[1], tile.use_repeat[0]),
        patch=(tile.patch * unit, tile.patch * unit) if tile.patch > 0.0 else None,
        overlap=tile.overlap,
        reuse=tile.reuse,
        effort=tile.effort,
        leveled=tile.use_leveling,
        feather=tile.feather * unit,
        seed=tile.seed,
    )
    uses = tuple(
        partial(
            Exemplar,
            evened=picture.evened * unit or None,
            weight=picture.weight,
            mirrored=picture.use_mirror,
            turns=tuple(math.tau * turn / picture.turns for turn in range(picture.turns)) if picture.turns > 1 else None,
        )
        for _, picture, _ in held
    )
    large = tile.texels**2 * min(across, down) / max(across, down) > PACKED_TEXELS
    folder: Outcome[Path | None] = texture_folder() if large else Ok(None)
    order = folder.map(
        lambda place: _Order(
            name=name,
            uv_map=tile.uv_map,
            texels=tile.texels,
            relief=tile.relief,
            strength=tile.strength,
            synthesis=synthesis,
            develop=developing,
            pictures=tuple((files, picture.width * unit, part) for files, picture, part in held),
            uses=uses,
            strokes=strokes,
            folder=place,
        )
    )
    return order if held else Error(Fault.of(Reason.ABSENT, name, member="photographs"))


def _exemplar(developing: Callable[[Path, SurfacePart], Outcome[Path]], picture: tuple[tuple[Path, ...], float, SurfacePart], use: Callable[..., Exemplar], /) -> Outcome[Exemplar]:
    """Reads the maps of one picture. What is cut out of it, as a window or a passer-by, or left out by its color gives no pieces."""
    files, width, part = picture

    def sized(textures: TextureSet, /) -> Outcome[Exemplar]:
        columns, rows = textures.native
        maps = msgspec.structs.replace(textures, size=(width, width * rows / columns)).maps()
        return maps.map(lambda held: use(maps=held, usable=None if held["geometry_opacity"].shape[:2] == (1, 1) else held["geometry_opacity"][..., 0] > 0.5))

    return completed(developing(file, part) for file in files).bind(TextureSet.read).bind(sized)


def _choosing(order: _Order, before: _Kept | None, /, *, anew: bool) -> Generator[float, None, Outcome[_Chosen]]:
    """Reads the pictures and chooses the patches, going on from those laid before where they still fit. Closed, it returns what is chosen so far, if anything is."""
    yield 0.0
    read = completed(starmap(partial(_exemplar, order.develop), zip(order.pictures, order.uses, strict=True))).bind(lambda found: order.ground(found).map(lambda ground: (found, ground)))
    if isinstance(read, Error):
        return read
    exemplars, ground = read.ok
    channels = exemplars[0].maps.listing.channels
    finest = max(min(exemplar.pitch for exemplar in exemplars), max(order.synthesis.size) / order.texels)
    held = None if before is None else catch(PATCHES.decode, exception=msgspec.DecodeError)(before.patches).to_option().filter(lambda found: ground.follows(found.ground)).to_optional()
    earlier, changed = None if held is None else held.plan, None
    if held is not None and not anew:
        changed = _changed(order.strokes, held.strokes)
        if not held.finished:
            earlier, changed = held.plan.at(held.plan.pitch, mask=~changed), None
    pitch = finest if earlier is None else earlier.pitch * 2.0 ** round(math.log2(finest / earlier.pitch))
    weights = {name: 2.0 * (1.0 - order.relief if channel.color else order.relief) for name, channel in channels.items()}
    solving = msgspec.structs.replace(order.synthesis, pitch=pitch, weights=weights).solve(
        exemplars, guide=_guide(order.strokes, order.strength), earlier=earlier, changed=changed, anew=anew or (held is not None and held.finished)
    )
    plans = list[Outcome[PatchPlan]]()
    try:
        plans.append((yield from portion(solving, start=0.05, share=0.95, stopped=plans.append)))
    except GeneratorExit:
        if not plans:
            raise

    def packed(plan: PatchPlan, /) -> _Chosen:
        finished, (rows, columns) = plan.pitch <= pitch * (1.0 + 1e-6), plan.owners.shape
        patches = msgspec.msgpack.encode(_Patches(ground, plan, finished, order.strokes), enc_hook=pack_array)
        return _Chosen(exemplars, plan, _Kept(patches=patches, shape=(rows, columns), pitch=plan.pitch, finished=finished))

    return plans[0].map(packed)


def _forming(order: _Order, chosen: _Chosen, /, *, draft: bool) -> Generator[float, None, Outcome[tuple[NDArray[numpy.uint8], MaterialMaps | dict[int, MaterialFile]]]]:
    """Reads what the patches show, a small `draft` of it or the whole, with the picture somebody paints over."""
    plan, exemplars, properties = chosen.plan, chosen.exemplars, OpenPBR.properties(chosen.exemplars[0].maps.listing)
    longest = max(plan.owners.shape)

    def displayed(maps: MaterialMaps, /) -> NDArray[numpy.uint8]:
        colors = numpy.ascontiguousarray(numpy.broadcast_to(maps.returned, (*maps.extent, 3)))
        return numpy.rint(255.0 * applied(srgb_curve(PyOpenColorIO.TRANSFORM_DIR_INVERSE), colors).clip(0.0, 1.0)).astype(numpy.uint8)

    picture = yield from portion(plan.at(plan.pitch * longest / _SHOWN).raster(exemplars).reading("base_color"), start=0.0, share=0.1)
    raster = (plan.at(plan.pitch * 2 ** max(0, math.ceil(math.log2(longest / (2 * _SHOWN))))) if draft else plan).raster(exemplars)
    if order.folder is None or math.prod(raster.shape) <= PACKED_TEXELS:
        maps = yield from portion(raster.reading(properties), start=0.1, share=0.9)
        return combined(picture.map(displayed), maps).outcome
    streamed = MaterialMaps.stream(order.folder / f"{order.name}.exr", raster.shape, lambda window: raster.reading(properties, window=window), repeats=raster.repeats)
    written = yield from portion(streamed, start=0.1, share=0.9)
    return combined(picture.map(displayed), written.bind(MaterialFile.read).map(lambda file: {1001: file})).outcome


def _laying(
    addon: Addon, item: bpy.types.Object, order: _Order, material: bpy.types.Material | None, begun: Callable[[bpy.types.Material], Outcome[object]], /, *, anew: bool = False
) -> Generator[float, None, Outcome[OperatorResult]]:
    """Lays an order on an object while Blender goes on being used, in a material it wears or a new one, which `begun` gives its settings. Stopped, it shows what was chosen so far."""
    receiver, slot = IdReference.of(item), item.active_material_index or 0
    held, key = (None, 0) if material is None else (IdReference.of(material), material.session_uid)
    before = LAID[addon].held.get(0) if material is None else LAID[addon].find(material)

    def kept(chosen: _Chosen, /) -> _Chosen:
        """Holds what was chosen for the next press, whatever becomes of showing it, in the file too, or under 0 for a material that is still to be made."""
        for laid in LAID.get(addon).to_list():
            last = laid.held.get(key, _Laid.of(chosen.kept))
            laid.held[key] = msgspec.structs.replace(last, kept=msgspec.structs.replace(chosen.kept, picture=last.kept.picture, painted=last.kept.painted))
            for target in () if held is None else held.resolve().to_option().to_list():
                addon.log.faults(laid.keep(target, laid.held[key]))
        return chosen

    def rest(chosen: Outcome[_Chosen], /) -> None:
        """Shows a draft over the next passes of the main loop, which an undo leaves alone and another file ends."""

        def steps(stopped: Outcome[_Chosen], /) -> Generator[float]:
            addon.log.faults((yield from continued(stopped, partial(shown, draft=True))))

        showing = steps(chosen.map(kept))
        addon.scheduler.repeat(lambda: Ok(None if next(showing, None) is None else 0.0), persistent=False)

    def shown(chosen: _Chosen, /, *, draft: bool) -> Generator[float, None, Outcome[OperatorResult]]:
        try:
            formed = yield from portion(threaded(_forming(order, chosen, draft=draft)), start=0.0, share=0.95)
        except GeneratorExit:
            if not draft:
                rest(Ok(chosen))
            raise
        return (yield from continued(combined(receiver.resolve(), formed).outcome, lambda pair: worn(chosen, pair[0], *pair[1])))

    def worn(chosen: _Chosen, live: bpy.types.Object, picture: NDArray[numpy.uint8], maps: MaterialMaps | dict[int, MaterialFile], /) -> Generator[float, None, Outcome[OperatorResult]]:
        target = None if held is None else held.resolve().to_option().to_optional()
        slots = tuple(index for index, place in enumerate(live.material_slots) if target is not None and place.material == target)
        alone, (rows, columns) = target is not None and not slots, chosen.plan.owners.shape

        def installing(found: tuple[str, float] | None, /) -> Generator[float, None, Outcome[ShownMaps]]:
            """Puts the maps on the slots, or into a material somebody took off them alone, as large as it lies on the object."""
            chart, span = (order.uv_map, 0.0) if found is None else (found[0], found[1] * chosen.plan.pitch)
            repeat = (1.0 / (span * columns), 1.0 / (span * rows)) if span > 0.0 else None
            on, chosen_slots = (None, None) if alone else (live, slots or (slot,))
            return install_maps(bpy.context, maps, on, name=order.name, slots=chosen_slots, into=target or order.name, shared=True, uv_map=chart, repeat=repeat, namespace=NAMESPACE)

        installed = yield from continued(uv_density(bpy.context, live, order.uv_map) if alone else Ok(None), installing)

        def noted(shows: bpy.types.Material, /) -> Outcome[OperatorResult]:
            """Lays what was painted, until now and while this went on, over the picture of what was laid, and keeps both with the material."""
            last = LAID[addon].held.pop(key, _Laid.of(chosen.kept))
            strokes = last.strokes()
            laid = _Laid.of(msgspec.structs.replace(chosen.kept, picture=jpeg_encoded(picture), painted=_packed(strokes)), last.layers)
            answer = combined(begun(shows) if target is None else Ok(None), laid.shown(laid.images(), strokes), LAID[addon].keep(shows, laid))
            if not bpy.app.background:
                addon.log.faults(call_operator(bpy.ops.ed.undo_push, {"message": "Lay Photographs"}))
            return answer.map(lambda *_: Finished(reports=(_measured(chosen.plan),)))

        return installed.bind(lambda done: noted(next(iter(done.materials.values()))))

    chosen = yield from portion(threaded(_choosing(order, None if before is None else before.kept, anew=anew), stopped=rest), start=0.0, share=0.8)
    return (yield from continued(chosen.map(kept), lambda found: portion(shown(found, draft=False), start=0.8, share=0.2)))


def _measured(plan: PatchPlan, /) -> Report:
    """States the size a tile came out at, which whole courses decide."""
    rows, columns = plan.owners.shape
    return "INFO", f"Laid {columns * plan.pitch:.3g} by {rows * plan.pitch:.3g} m, in {columns} by {rows} texels"


# --- [REPEATING_COMMANDS]


def _tile_controls(layout: bpy.types.UILayout, _context: bpy.types.Context, form: TileChoice, _addon: Addon, /) -> None:
    layout.use_property_split = True
    seq.iter(partial(layout.prop, form))(("width", "size", "use_repeat", "use_whole_repeats", "texels", "evened", "effort", "seed"))


def repeating_material(photographs: Photographs, /) -> Operator[TileChoice]:
    """Returns the command that makes a material from pictures of a surface, those of a phone or camera too where `photographs` names them."""
    files = OpenFiles[TileChoice](extensions=photographs.extensions)
    return Operator.of(TileChoice, condition=ACTIVE_OBJECT, invoke=files, draw=_tile_controls, icon="TEXTURE", options=frozenset())(partial(make_repeating_material, photographs))


def make_repeating_material(photographs: Photographs, call: Call[TileChoice], /) -> Generator[float, None, Outcome[OperatorResult]]:
    """Makes a material that repeats without a seam from photographs or a scanned set of maps, in the active slot of the active object."""
    addon, form, paths = call.addon, call.properties, photographs.distinct(call.paths)
    name, unit = bpy.path.clean_name(_shared_name(paths) or paths[0].stem), length_scale(call.context.scene)
    tile, picture = ({member: getattr(form, member) for member in property_definitions(kind)} for kind in (RepeatingTile, Photographed))
    values, uses = ({member: tuple(value) if hasattr(value, "__len__") and not isinstance(value, str) else value for member, value in held.items()} for held in (tile, picture))
    taken = tuple(path for path in paths if path.suffix.lower() in photographs.suffixes)
    others = tuple(path for path in paths if path not in taken)
    sets = TextureSet.read(others).map(lambda found: (found,)).or_else_with(lambda _: completed(TextureSet.read((path,)) for path in others))
    chosen = sets.map(lambda found: (*(tuple(textures.files) for textures in found), *((path,) for path in taken)))

    def begun(material: bpy.types.Material, /) -> Outcome[object]:
        def filled(settings: PhotographedTile, /) -> Outcome[object]:
            def listed(files: tuple[Path, ...], /) -> Outcome[object]:
                row = settings.pictures.add()
                for file in files:
                    row.files.add().path = str(file)
                return write(row, {"name": files[0].stem, **uses})

            return completed(map(listed, chosen.default_value(()))).bind(lambda _: write(settings, values))

        return TILE.read(addon, material).bind(filled)

    order = chosen.bind(lambda found: _ordered(name, form, ((files, form, SurfacePart()) for files in found), {}, unit, _developing(photographs, addon)))
    ready = combined(active_item(call.context), order).outcome
    return (yield from continued(ready, lambda pair: _laying(addon, pair[0], pair[1], None, begun)))


def lay_photographs(photographs: Photographs, call: Call[LayChoice], /) -> Generator[float, None, Outcome[OperatorResult]]:
    """Lays the photographs again where something was painted since, or goes on where it was stopped."""
    addon, context, anew = call.addon, call.context, call.properties.use_anew

    def ordered(held: tuple[bpy.types.Material, PhotographedTile], /) -> Outcome[tuple[bpy.types.Material, _Order]]:
        material, tile = held
        laid = LAID[addon].find(material)
        pictures = ((row.paths, row, row.surface) for row in tile.pictures)
        order = _ordered(bpy.path.clean_name(material.name), tile, pictures, {} if laid is None else laid.strokes(), length_scale(context.scene), _developing(photographs, addon))
        return order.map(lambda stated: (material, stated))

    ready = combined(active_item(context), _tile(addon, context).bind(ordered)).outcome
    return (yield from continued(ready, lambda pair: _laying(addon, pair[0], pair[1][1], pair[1][0], Ok, anew=anew)))


@Operator.of(LayerChoice, condition=ACTIVE_OBJECT, describe=lambda call: Layer(call.properties.layer).description, icon="BRUSH_DATA")
def paint_photographed(call: Call[LayerChoice]) -> Outcome[OperatorResult]:
    """Paints over the picture of what was laid. The next press of Lay follows the brush."""
    addon, context, layer, clear = call.addon, call.context, call.properties.layer, call.properties.clear

    def begun(laid: _Laid, name: str, scope: ExitStack, /) -> Outcome[bpy.types.Image]:
        if (image := laid.images().get(layer)) is not None:
            return Ok(image)
        rows, columns = laid.picture.shape[:2]
        made = bpy_call(name, bpy.data.images.new, name, columns, rows, alpha=True)
        return build_id(made, lambda fresh: laid.shown({layer: fresh}, laid.strokes()).map(lambda _: fresh), scope)

    def unwrapped(item: bpy.types.Object, tile: PhotographedTile, laid: _Laid, name: str, /) -> Outcome[None]:
        """Gives the object a UV map in which the picture lies once where the tile lies once, for the brush to paint through."""
        mesh, kept = item.data, laid.kept
        if not isinstance(mesh, bpy.types.Mesh) or mesh.uv_layers.active is None:
            return Error(Fault.of(Reason.ABSENT, item, member="UV map to paint through"))
        tile.uv_map = tile.uv_map or mesh.uv_layers.active.name

        def scaled(found: tuple[str, float] | None, /) -> Outcome[None]:
            layer, density = mesh.uv_layers.get(name) or mesh.uv_layers.new(name=name, do_init=False), 0.0 if found is None else found[1]
            if layer is None or density <= 0.0:
                return Error(Fault.of(Reason.UNMET, item, member="room for another UV map" if layer is None else "faces with a size on the UV map"))
            corners = numpy.empty((len(mesh.loops), 2), numpy.float32)
            mesh.uv_layers[tile.uv_map].uv.foreach_get("vector", corners.reshape(-1))
            rows, columns = kept.shape
            layer.uv.foreach_set("vector", (corners / (numpy.float32(density * kept.pitch) * numpy.array((columns, rows), numpy.float32))).reshape(-1))
            mesh.uv_layers.active = layer
            return Ok(None)

        return uv_density(context, item, tile.uv_map).bind(scaled)

    def painted(material: bpy.types.Material, tile: PhotographedTile, laid: _Laid, item: bpy.types.Object, tools: bpy.types.ToolSettings, /) -> Outcome[object]:
        """Puts the brush on a layer. Blender builds its graph again, as it reports no stroke on an image a custom property came to name since."""
        name = f"{material.name} {label(layer)}"
        with ExitStack() as scope:
            still = call_operator(bpy.ops.object.mode_set, {"mode": "OBJECT"})
            image = commit(still.bind(lambda _: unwrapped(item, tile, laid, f"{material.name} Tile")).bind(lambda _: begun(laid, name, scope)), scope)
        for canvas in image.to_option().to_list():
            addon.log.faults(LAID[addon].keep(material, msgspec.structs.replace(laid, layers={**laid.layers, layer: IdReference.of(canvas)})))
            context.evaluated_depsgraph_get().debug_tag_update()
            tools.image_paint.mode, tools.image_paint.canvas = "IMAGE", canvas
            for space in (at.area.spaces.active for at in AreaQuery(space=bpy.types.SpaceView3D).areas()[:1]):
                if isinstance(space, bpy.types.SpaceView3D):
                    space.shading.type = "SOLID"
        return image.bind(lambda _: call_operator(bpy.ops.object.mode_set, {"mode": "TEXTURE_PAINT"}))

    def wiped(material: bpy.types.Material, laid: _Laid, /) -> Outcome[object]:
        image, layers = laid.images().get(layer), {name: held for name, held in laid.layers.items() if name != layer}
        wiped = LAID[addon].keep(material, msgspec.structs.replace(laid.keeping({layer: numpy.zeros((1, 1, 4), numpy.uint8)}), layers=layers))
        return wiped if image is None else wiped.bind(lambda _: bpy_call(image, bpy.data.images.remove, image))

    def pressed(material: bpy.types.Material, tile: PhotographedTile, /) -> Outcome[object]:
        laid = present(material, "picture to paint over yet", next((held for held in (LAID[addon].find(material),) if held is not None and held.picture.size), None))
        tools = present(context, "scene to paint in", context.tool_settings)
        return laid.bind(lambda held: wiped(material, held)) if clear else combined(laid, active_item(context), tools).bind(partial(painted, material, tile))

    return _tile(addon, context).bind(lambda held: pressed(*held)).map(lambda _: Finished())


def _shown_picture(photographs: Photographs, call: Call[MarkChoice], /) -> Outcome[tuple[Outcome[Path], Callable[[], Outcome[TilePicture]]]]:
    """Finds the file of a picture the active material is laid from, and its settings wherever an undo puts them."""
    addon, index = call.addon, call.properties.index

    def found(held: tuple[bpy.types.Material, PhotographedTile], /) -> Outcome[tuple[Outcome[Path], Callable[[], Outcome[TilePicture]]]]:
        material, tile = held
        reference = IdReference.of(material)
        paths = tuple(path for row in tile.pictures[index : index + 1] for path in row.paths)

        def find() -> Outcome[TilePicture]:
            current = reference.resolve().bind(lambda live: TILE.read(addon, live))
            return current.bind(lambda live: present("material", paths, next((row for row in live.pictures[index : index + 1] if row.paths == paths), None)))

        return present(material, f"photograph {index + 1}", next(iter(paths), None)).map(lambda path: (photographs.develop(addon, path), find))

    return _tile(addon, call.context).bind(found)


def mark_laid_photograph(photographs: Photographs, call: Call[MarkChoice], /) -> Outcome[OperatorResult]:
    """Shows the photograph in an Image Editor, to drag four corners onto a rectangle of the surface and a line onto something known. What lies outside gives no pieces, and a picture taken at an angle is seen straight on."""
    return _shown_picture(photographs, call).bind(lambda held: mark_photograph(call.addon, call.context, *held, whole=call.properties.use_whole))


def read_laid_colors(photographs: Photographs, call: Call[MarkChoice], /) -> Generator[float, None, Outcome[OperatorResult]]:
    """Lists the colors of the surface, to turn off those of anything else, as mortar, a car or the sky."""
    return (yield from continued(_shown_picture(photographs, call), lambda held: read_photograph_colors(call.addon, *held)))


def _marks(mark: Operator[MarkChoice], colors: Operator[MarkChoice], layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, addon: Addon, /) -> None:
    """Draws what can be marked on a photograph, and nothing for a scan of several files."""
    if isinstance(data, TilePicture) and len(data.files) == 1:
        rows = _tile(addon, context).map(lambda held: tuple(held[1].pictures)).default_value(())
        index = next((place for place, row in enumerate(rows) if row == data), None)
        if index is not None:
            draw_marks(layout, context, addon, data, OperatorCall(mark, {"index": index}), OperatorCall(colors, {"index": index}))


def _layers(lay: Operator[LayChoice], layout: bpy.types.UILayout, context: bpy.types.Context, _data: BpyStruct, addon: Addon, /) -> None:
    """Draws a button to paint each layer and one to wipe it, once there is something to paint over."""
    laid = _tile(addon, context).map(lambda held: LAID[addon].find(held[0])).default_value(None)
    row = layout.row(align=True)
    Button(OperatorCall(lay, {}), text="Lay" if laid is None or laid.kept.finished else "Go On").draw(row, context, addon)
    if laid is not None:
        Button(OperatorCall(lay, {"use_anew": True}), text="Lay Everything Again").draw(row, context, addon)
        for layer in Layer if laid.picture.size else ():
            row = layout.row(align=True)
            Button(OperatorCall(paint_photographed, {"layer": layer.value}), text=f"Paint {label(layer)}").draw(row, context, addon)
            if layer in laid.layers or layer in laid.kept.painted:
                Button(OperatorCall(paint_photographed, {"layer": layer.value, "clear": True}), text="", icon="X").draw(row, context, addon)


class PhotographPanel(msgspec.Struct, frozen=True):
    """Panel in Properties > Material where a material is laid from photographs, and laid again after a stroke of a brush. The .blend file keeps what was laid and painted, so both go on once it is opened again."""

    photographs: Photographs

    def declarations(self, addon: Addon, /) -> Declarations:
        """Registers its commands and the panel, and keeps what was painted as a file opens, a brush rests and the file is saved."""
        lay, events = Operator.of(LayChoice, condition=ACTIVE_OBJECT, icon="FILE_REFRESH", options=frozenset())(partial(lay_photographs, self.photographs)), bpy.app.handlers
        mark = Operator.of(MarkChoice, condition=ACTIVE_OBJECT, icon="MESH_PLANE")(partial(mark_laid_photograph, self.photographs))
        colors = Operator.of(MarkChoice, condition=ACTIVE_OBJECT, icon="COLOR")(partial(read_laid_colors, self.photographs))
        marks = properties(TILE, controls={"corners": lambda _path: partial(_marks, mark, colors)})
        place = EditorRegion(space="PROPERTIES", region="WINDOW", context="material")

        def heard(does: Callable[[LaidMaterials], Outcome[None]], /) -> Callable[[], Outcome[None]]:
            return lambda: does(LAID[addon])

        return (
            LAID,
            Startup(heard(LaidMaterials.restore)),
            Handler(events.blend_import_post, heard(LaidMaterials.restore)),
            Handler(events.undo_post, heard(LaidMaterials.undone)),
            Handler(events.redo_post, heard(LaidMaterials.undone)),
            Handler(events.depsgraph_update_post, when_updated((bpy.types.Image,), lambda _scene, updates: LAID[addon].notice(updates))),
            Handler(events.save_pre, heard(LaidMaterials.save)),
            lay,
            paint_photographed,
            *MARKS,
            mark,
            colors,
            Panel(key="photographs", title="Photographs", items=(partial(_layers, lay), JobProgress(), *marks), at=(place,), default_closed=True),
        )


# --- [COMPOSITION] ----------------------------------------------------------------------

TILE: Final = Attachment(key="photographed_tile", form=PhotographedTile, owner=bpy.types.Material)
"""What each material is laid from."""

LAID: Final = Resource[LaidMaterials](made=lambda addon: nullcontext(LaidMaterials(addon)), renewed=lambda laid: LaidMaterials(laid.addon))
"""What each material was laid from last, until another file opens."""

LAYING: Final = RecordProperty.of(NAMESPACE, "laid_photographs", msgspec.msgpack.Decoder(_Kept))
"""What a material keeps of it in the .blend file."""

PATCHES: Final = msgspec.msgpack.Decoder(_Patches, dec_hook=unpack_array)
STROKES: Final = msgspec.msgpack.Decoder(NDArray[numpy.uint8], dec_hook=unpack_array)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PhotographPanel", "Photographs", "import_texture_set", "repeating_material"]
