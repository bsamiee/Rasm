"""Saved multilayer render pixels, source selection, and capture metadata."""

from collections.abc import Mapping
from functools import partial
from pathlib import Path
from types import MappingProxyType
from typing import Final, Self

import bpy
from expression import Error, NOTHING, Ok, Option, Some
import msgspec
import PyOpenColorIO

from rasm.datablocks.evaluation.depsgraph import SceneFrame
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.image_data.color import display_view
from rasm.rasters.camera.lenses import Optics
from rasm.rasters.color.processors import color_space
from rasm.rasters.color.viewing import captured_scene_source, DisplayView
from rasm.rasters.files.images import ImageFile
from rasm.rasters.files.multilayer import Layer, Multilayer
from rasm.records.faults import converted_value, Fault, Outcome, present, Reason
from rasm.records.hashes import content_hash, ContentHash
from rasm.records.iterables import grouped
from rasm.render.capture.color_origins import output_origin
from rasm.render.files.written import Written
from rasm.render.view_layers.selection import rendered_layers

# --- [VALUES] ---------------------------------------------------------------------------

COMBINED: Final = "Combined"
COMPOSITE: Final = "Composite"
_SOURCE_FILE_DECODER: Final = msgspec.msgpack.Decoder(str)

# --- [TYPES] ----------------------------------------------------------------------------


class RenderSource(msgspec.Struct, frozen=True, kw_only=True):
    """Captured raw encoding and native source selection, absent when a choice is unproven."""

    space: str
    layer: str | None = None
    view: DisplayView | None = None
    camera: tuple[float, float] | None = None

    @property
    def optics(self) -> Outcome[Option[Optics]]:
        """Physical optics from captured native lens millimeters and f-number."""
        if self.camera is None:
            return Ok(NOTHING)
        focal_length, f_number = self.camera
        return converted_value(Optics, f"{type(self).__name__}.camera", {"focal_length": focal_length / 1000.0, "f_number": f_number}).map(Some)


class RenderOrigin(msgspec.Struct, frozen=True, kw_only=True):
    """File, scene and camera a render shows by name, its engine, the number of the output path it rendered under, and its frame.

    What nobody knows is empty, or `None`, as is the number of a path without one.
    """

    blend_file: str = ""
    scene_name: str = ""
    camera_name: str = ""
    engine: str = ""
    version: int | None = None
    sample: SceneFrame | None = None

    @classmethod
    def of(cls, scene: bpy.types.Scene, /, *, blend_file: str | None = None, engine: str | None = None, version: int | None = None) -> Self:
        """Names a render of a scene as it stands. `blend_file` names the file the scene was copied from, and `engine` the one that made passes it renders again."""
        return cls(
            blend_file=bpy.data.filepath if blend_file is None else blend_file,
            scene_name=scene.name,
            camera_name="" if scene.camera is None else scene.camera.name,
            engine=scene.render.engine if engine is None else engine,
            version=version,
            sample=SceneFrame.of(scene),
        )


class CompletedRender(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Finished render in one multilayer file, how its pixels are encoded, and what made it.

    `number` is the render's own for the session, so a slot, a stored copy and a drawing can name the same one. A picture made with effects nobody knows has no `space`, and an `origin` without camera and frame.
    """

    file: Multilayer
    config: PyOpenColorIO.Config
    number: int | None = None
    picture: ContentHash | None = None
    origin: RenderOrigin = RenderOrigin()
    encoding: Outcome[Option[PyOpenColorIO.Processor]]
    source_encoding: Outcome[Option[PyOpenColorIO.Processor]]
    scene: IdReference[bpy.types.Scene] | None = None
    space: str | None = None
    raw: RenderSource | None = None
    view: DisplayView | None = None
    finished: str | None = None
    codes: Outcome[Path | None] = Ok(None)
    written: tuple[Written, ...] = ()

    @classmethod
    def stored(cls, file: Multilayer, config: PyOpenColorIO.Config, *, space: str | None, raw: RenderSource | None = None, origin: RenderOrigin | None = None) -> Self:
        """Reads an explicitly selected ordinary file under current color definitions without copying the OCIO config."""
        encodings = _encodings(config, space, raw)
        return cls(
            file=file,
            config=config,
            space=space,
            raw=raw,
            origin=origin or RenderOrigin(),
            finished=None if raw is None else raw.layer,
            encoding=present(file.path, "encoding colorspace", space).bind(lambda name: encodings[name]),
            source_encoding=present(file.path, "raw render source", raw).bind(lambda source: encodings[source.space]),
        )

    @property
    def views(self) -> tuple[str, ...]:
        """Names the camera views of the picture in render order, none for a render through one camera."""
        owners = owners_of(self.file)
        found = owners.get(shown_owner(owners, self.finished) or "", ())
        return tuple(name for held in found if (name := view_of(self.file, held)))

    def layer(self, view: str | int = 0) -> Outcome[Layer]:
        """Returns the layer `read` decodes, from the file's headers alone."""
        return combined_layer(self.file, view=view, preferred=self.finished)

    def read(self, *, view: str | int = 0) -> Outcome[ImageFile]:
        """Reads final pixels in their captured encoding, of a camera view by its name or its place in `views`."""
        return present(self.file.path, "encoding colorspace", self.space).bind(lambda space: self.layer(view).bind(partial(combined_image, self.file, self.config, space=space)))

    def source(self, *, layer: str | None = None, view: str | int = 0) -> Outcome[ImageFile]:
        """Reads the pixels of a view layer before any effect, of the one the render shows unless a layer is named."""
        return present(self.file.path, "raw render source", self.raw).bind(
            lambda raw: (
                present(self.file.path, "raw render view layer", raw.layer if layer is None else layer)
                .bind(lambda name: combined_layer(self.file, layer=name, view=view))
                .bind(partial(combined_image, self.file, self.config, space=raw.space))
            )
        )


class FrameCapture(msgspec.Struct, frozen=True, kw_only=True):
    """What made one frame, read while its scene still stands at it."""

    number: int
    scene: IdReference[bpy.types.Scene]
    config: PyOpenColorIO.Config
    output: RenderSource | None
    source: RenderSource
    encodings: Mapping[str, Outcome[Option[PyOpenColorIO.Processor]]]
    layers: tuple[str, ...]
    origin: RenderOrigin
    picture: ContentHash | None = None

    @classmethod
    def of(
        cls, scene: bpy.types.Scene, config: PyOpenColorIO.Config, /, *, number: int, origin: RenderOrigin, effects: tuple[bpy.types.SceneCompositorEffect, ...] | None, layer: str | None = None
    ) -> Outcome[Self]:
        """Reads what made the picture a scene just rendered.

        Args:
            scene: Scene still at the frame it rendered.
            config: Color definitions it rendered with.
            number: The render's own number.
            origin: What made it, whose camera and frame are left out with `effects`.
            effects: Compositor effects the picture went through in order, `None` when nobody knows, which leaves its encoding, view, frame and camera out.
            layer: View layer rendered alone.

        Returns:
            The capture, or an `ABSENT` fault for a configuration without a scene-linear role.
        """
        view = display_view(scene) if effects is not None else None

        def resolved(origin: str | DisplayView) -> Option[RenderSource]:
            if isinstance(origin, DisplayView):
                return origin.colorspace(config).map(lambda color: RenderSource(space=color.getName()))
            return (
                color_space(config, origin)
                .to_option()
                .map(lambda color: RenderSource(space=origin, view=view if not color.isData() and color.getReferenceSpaceType() == PyOpenColorIO.REFERENCE_SPACE_SCENE else None))
            )

        def optics() -> tuple[float, float] | None:
            with bpy.context.temp_override(scene=scene):
                camera = scene.evaluated_get(bpy.context.evaluated_depsgraph_get()).camera
                data = camera.data if camera is not None else None
                return (data.lens, data.dof.aperture_fstop) if isinstance(data, bpy.types.Camera) and data.type == "PERSP" else None

        def read(space: PyOpenColorIO.ColorSpace) -> Self:
            output = output_origin(config, effects).bind(resolved).to_optional() if effects is not None else None
            source = RenderSource(space=space.getName(), layer=layer or scene.view_layers[0].name, view=view, camera=optics() if effects is not None else None)
            return cls(
                number=number,
                scene=IdReference.of(scene),
                config=config,
                output=output,
                source=source,
                encodings=_encodings(config, source.space, output),
                layers=tuple(held.name for held in rendered_layers(scene)) if layer is None else (layer,),
                origin=origin if effects is not None else msgspec.structs.replace(origin, camera_name="", sample=None),
            )

        return color_space(config, PyOpenColorIO.ROLE_SCENE_LINEAR).map(read)

    def completed(self, file: Multilayer, /, *, codes: Outcome[Path | None] = Ok(None), written: tuple[Written, ...] = ()) -> Outcome[CompletedRender]:
        """Joins the capture with its pixels and optional integer file, reusing the picture hash on later reads."""
        owners = owners_of(file)
        finished = None if COMPOSITE in owners else next((name for name in self.layers if name in owners), None)
        raw = tuple(name for name in owners if name and name != COMPOSITE)
        layer = finished or (self.source.layer if self.source.layer in raw else raw[0] if len(raw) == 1 else None)
        output = self.output if COMPOSITE in owners else self.source if self.source.view is not None else None
        space = output.space if output is not None else None
        picture = Ok(self.picture) if self.picture is not None else picture_hash(file, finished, owners=owners)
        return picture.map(
            lambda digest: CompletedRender(
                file=file,
                config=self.config,
                number=self.number,
                picture=digest,
                origin=self.origin,
                scene=self.scene,
                space=space,
                raw=msgspec.structs.replace(self.source, layer=layer) if raw else None,
                view=output.view if output is not None else None,
                finished=finished,
                encoding=present(file.path, "encoding colorspace", space).bind(lambda name: self.encodings[name]),
                source_encoding=self.encodings[self.source.space],
                codes=codes,
                written=written,
            )
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def combined_pass(path: Path, config: PyOpenColorIO.Config, /, *, layer: str | None = None, view: str | int = 0) -> Outcome[ImageFile]:
    """Reads the picture of a multilayer file as associated RGBA, opaque where the file holds no alpha.

    Args:
        path: File any program wrote.
        config: Color definitions naming the space its header states.
        layer: View layer to read, the compositor's result or else the first view layer when left out.
        view: Camera view to read, by its name or its place in render order, the first one when left out.

    Returns:
        The picture in the file's color space, or the fault of the file, or of a layer or view it does not hold.
    """
    return Multilayer.read(path).bind(lambda file: combined_layer(file, layer=layer, view=view).bind(partial(combined_image, file, config)))


def picture_hash(file: Multilayer, layer: str | None = None, /, *, owners: Mapping[str, tuple[Layer, ...]] | None = None) -> Outcome[ContentHash]:
    """Hashes the picture a render finished with, every camera view of it: the compositor's result, or that of a view layer without one."""
    owners = owners_of(file) if owners is None else owners
    match owners.get(shown_owner(owners, layer) or "", ()):
        case ():
            return Error(Fault.of(Reason.ABSENT, file.path, member=COMBINED))
        case found:
            views = sorted(found, key=partial(view_of, file))
            return file.planes(held.picked(combined_channels(held.channels)) for held in views).map(lambda planes: content_hash(CompletedRender, arrays=planes))


def source_file(namespace: str, /) -> RecordProperty[str]:
    """Names the file a scene was copied from, on a scene saved for a render queue."""
    return RecordProperty.of(namespace, "source_file", _SOURCE_FILE_DECODER)


def combined_channels(available: tuple[str, ...]) -> tuple[str, ...]:
    """Selects the native Combined color channels with alpha when present."""
    return "R", "G", "B", *(channel for channel in available if channel == "A")


def view_of(file: Multilayer, layer: Layer, /) -> str:
    """Returns the camera view a layer is of, empty in a render through one camera."""
    return file.parts[layer.part].get_string_attribute("view")


def combined_layer(file: Multilayer, *, layer: str | None = None, view: str | int = 0, preferred: str | None = None) -> Outcome[Layer]:
    """Selects a Combined layer by its owner, the compositor's result first, and by its camera view, the first one where a file lacks the place asked for."""
    owners = owners_of(file)

    def selected(owner: str) -> Outcome[Layer]:
        match view, owners.get(owner, ()):
            case int(place), found:
                return present(file.path, f"{owner}.{COMBINED}", next(iter(found[place : place + 1] or found), None))
            case name, found:
                return present(file.path, f"{owner}.{COMBINED} ({name})", next((held for held in found if view_of(file, held) == name), None))

    return present(file.path, COMBINED, shown_owner(owners, preferred) if layer is None else layer).bind(selected)


def combined_image(file: Multilayer, config: PyOpenColorIO.Config, layer: Layer, /, *, space: str | None = None) -> Outcome[ImageFile]:
    """Decodes a Combined layer as RGBA."""
    return file.image(layer, combined_channels(layer.channels), config).map(lambda image: msgspec.structs.replace(image, pixels=image.rgba(), colorspace=image.colorspace if space is None else space))


def owners_of(file: Multilayer) -> Mapping[str, tuple[Layer, ...]]:
    """Indexes every native Combined layer under its output owner."""
    owners = grouped((owner, found) for found in file.layers for owner, _, kind in (found.name.rpartition("."),) if kind in {COMBINED, ""})
    return MappingProxyType(dict(sorted(owners.items())))


def shown_owner(owners: Mapping[str, tuple[Layer, ...]], layer: str | None, /) -> str | None:
    """Returns the owner of the picture Blender shows: the compositor, else the view layer named, else the first one, `None` for a file without any."""
    return next((name for name in (COMPOSITE, "", layer) if name in owners), next(iter(owners), None))


def _encodings(config: PyOpenColorIO.Config, space: str | None, other: RenderSource | None) -> Mapping[str, Outcome[Option[PyOpenColorIO.Processor]]]:
    names = dict.fromkeys((space, None if other is None else other.space))
    return MappingProxyType({name: captured_scene_source(config, name) for name in names if name is not None})


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CompletedRender", "RenderOrigin", "RenderSource", "combined_pass", "picture_hash"]
