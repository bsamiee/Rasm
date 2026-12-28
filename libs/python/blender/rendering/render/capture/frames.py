"""Saved multilayer render pixels, source selection, and capture metadata."""

from collections.abc import Mapping
from functools import partial
from itertools import groupby
from pathlib import Path
from types import MappingProxyType
from typing import Final, Self

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec
import PyOpenColorIO

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.evaluation.depsgraph import SceneFrame
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.image_data.color import display_view
from rasm.rasters.camera.lenses import Optics
from rasm.rasters.color.processors import color_space
from rasm.rasters.color.viewing import captured_scene_source, DisplayView
from rasm.rasters.files.images import ImageFile
from rasm.rasters.files.multilayer import Layer, Multilayer
from rasm.records.faults import Fault, Outcome, present, Reason
from rasm.records.hashes import content_hash, ContentHash
from rasm.render.capture.color_origins import output_origin
from rasm.render.files.written import Written

# --- [VALUES] ---------------------------------------------------------------------------

COMBINED: Final = "Combined"

COMPOSITE: Final = "Composite"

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

        def physical(camera: tuple[float, float]) -> Outcome[Option[Optics]]:
            focal_length, f_number = camera
            try:
                return Ok(Some(msgspec.convert({"focal_length": focal_length / 1000.0, "f_number": f_number}, Optics)))
            except msgspec.ValidationError as error:
                return Error(Fault.of(Reason.OUTSIDE, f"{type(self).__name__}.camera", error, member=Optics))

        return option.of_optional(self.camera).map(physical).default_value(Ok(NOTHING))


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
        encodings = {name: captured_scene_source(config, name) for name in dict.fromkeys((space, None if raw is None else raw.space)) if name is not None}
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

    def layer(self, view: str | None = None) -> Outcome[Layer]:
        """Returns the layer `read` decodes, from the file's headers alone."""
        return combined_layer(self.file, view=view, preferred=self.finished)

    def read(self, *, view: str | None = None) -> Outcome[ImageFile]:
        """Reads final pixels in their captured encoding."""
        return present(self.file.path, "encoding colorspace", self.space).bind(
            lambda space: self.layer(view).bind(partial(combined_image, self.file, self.config)).map(lambda file: msgspec.structs.replace(file, colorspace=space))
        )

    def source(self, *, layer: str | None = None, view: str | None = None) -> Outcome[ImageFile]:
        """Reads pre-effects pixels using captured native source selection."""
        return present(self.file.path, "raw render source", self.raw).bind(lambda raw: source_image(self.file, self.config, raw, layer=layer, view=view))


class FrameCapture(msgspec.Struct, frozen=True, kw_only=True):
    """What made one frame, read while its scene still stands at it."""

    number: int
    scene: IdReference[bpy.types.Scene]
    config: PyOpenColorIO.Config
    output: Option[tuple[str, Option[DisplayView]]]
    source_space: str
    encodings: Mapping[str, Outcome[Option[PyOpenColorIO.Processor]]]
    first_layer: str
    layers: tuple[str, ...]
    view: DisplayView | None
    optics: tuple[float, float] | None
    origin: RenderOrigin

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
        view = display_view(scene)

        def resolved(origin: str | DisplayView) -> Option[tuple[str, Option[DisplayView]]]:
            match origin:
                case DisplayView():
                    return origin.colorspace(config).map(lambda color: (color.getName(), NOTHING))
                case space:
                    return (
                        color_space(config, space)
                        .to_option()
                        .map(lambda color: (space, Some(view) if not color.isData() and color.getReferenceSpaceType() == PyOpenColorIO.REFERENCE_SPACE_SCENE else NOTHING))
                    )

        def evaluated() -> bpy.types.Object | None:
            with bpy.context.temp_override(scene=scene):
                return scene.evaluated_get(bpy.context.evaluated_depsgraph_get()).camera

        def read(space: PyOpenColorIO.ColorSpace) -> Self:
            linear, known = space.getName(), effects is not None
            output = output_origin(config, effects).bind(resolved) if effects is not None else NOTHING
            camera = evaluated() if known else None
            match camera:
                case bpy.types.Object(data=bpy.types.Camera(type="PERSP", lens=lens, dof=bpy.types.CameraDOFSettings(aperture_fstop=fstop))):
                    optics: tuple[float, float] | None = lens, fstop
                case _:
                    optics = None
            return cls(
                number=number,
                scene=IdReference.of(scene),
                config=config,
                output=output,
                source_space=linear,
                encodings=MappingProxyType({name: captured_scene_source(config, name) for name in dict.fromkeys((linear, *(held[0] for held in output.to_list())))}),
                first_layer=layer or scene.view_layers[0].name,
                layers=tuple(held.name for held in scene.view_layers if held.use) if layer is None else (layer,),
                view=view if known else None,
                optics=optics,
                origin=origin if known else msgspec.structs.replace(origin, camera_name="", sample=None),
            )

        return color_space(config, PyOpenColorIO.ROLE_SCENE_LINEAR).map(read)

    def finished_layer(self, file: Multilayer, /) -> str | None:
        """Returns the view layer whose picture Blender shows as the result, `None` where a compositor made it."""
        owners = owners_of(file)
        return None if COMPOSITE in owners else next((name for name in self.layers if name in owners), None)

    def completed(self, file: Multilayer, picture: ContentHash, /, *, codes: Outcome[Path | None] | None = None, written: tuple[Written, ...] = ()) -> CompletedRender:
        """Joins what made the frame with its saved pixels, and with its integer file where one was written."""
        owners, finished = owners_of(file), self.finished_layer(file)
        raw = tuple(name for name in owners if name and name != COMPOSITE)
        layer = finished or (self.first_layer if self.first_layer in raw else raw[0] if len(raw) == 1 else None)
        plain: Option[tuple[str, Option[DisplayView]]] = option.of_optional(self.view).map(lambda view: (self.source_space, Some(view)))
        output = self.output if COMPOSITE in owners else plain
        space = output.map(lambda held: held[0]).to_optional()
        return CompletedRender(
            file=file,
            config=self.config,
            number=self.number,
            picture=picture,
            origin=self.origin,
            scene=self.scene,
            space=space,
            raw=RenderSource(space=self.source_space, layer=layer, view=self.view, camera=self.optics) if raw else None,
            view=output.bind(lambda held: held[1]).to_optional(),
            finished=finished,
            encoding=present(file.path, "encoding colorspace", space).bind(lambda name: self.encodings[name]),
            source_encoding=self.encodings[self.source_space],
            codes=Ok(None) if codes is None else codes,
            written=written,
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def source_file(namespace: str, /) -> RecordProperty[str]:
    """Names the file a scene was copied from, on a scene saved for a render queue."""
    return RecordProperty.of(namespace, "source_file", msgspec.msgpack.Decoder(str))


def source_image(file: Multilayer, config: PyOpenColorIO.Config, raw: RenderSource, *, layer: str | None = None, view: str | None = None) -> Outcome[ImageFile]:
    """Reads a captured raw encoding and selected native view layer, requiring a choice when no default is proven."""
    return (
        option
        .of_optional(raw.layer if layer is None else layer)
        .to_result_with(partial(Fault.of, Reason.UNMET, file.path, member="raw render view layer"))
        .bind(lambda name: combined_layer(file, layer=name, view=view))
        .bind(partial(combined_image, file, config))
        .map(lambda image: msgspec.structs.replace(image, colorspace=raw.space))
    )


def owners_of(file: Multilayer) -> Mapping[str, tuple[Layer, ...]]:
    """Indexes every native Combined layer under its output owner."""
    entries = sorted(((owner, found) for found in file.layers for owner, _, kind in (found.name.rpartition("."),) if kind in {COMBINED, ""}), key=lambda pair: pair[0])
    return MappingProxyType({owner: tuple(found for _, found in group) for owner, group in groupby(entries, key=lambda pair: pair[0])})


def combined_pass(path: Path, config: PyOpenColorIO.Config, /, *, layer: str | None = None, view: str | None = None) -> Outcome[ImageFile]:
    """Reads the picture of a multilayer file as associated RGBA, opaque where the file holds no alpha.

    Args:
        path: File any program wrote.
        config: Color definitions naming the space its header states.
        layer: View layer to read, the compositor's result or else the first view layer when left out.
        view: Camera view to read, which a file with several asks for.

    Returns:
        The picture in the file's color space, or the fault of the file, or of a layer or view it does not hold.
    """
    return Multilayer.read(path).bind(lambda file: combined_layer(file, layer=layer, view=view).bind(partial(combined_image, file, config)))


def combined_channels(available: tuple[str, ...]) -> tuple[str, ...]:
    """Selects the native Combined color channels with alpha when present."""
    return "R", "G", "B", *(channel for channel in available if channel == "A")


def combined_image(file: Multilayer, config: PyOpenColorIO.Config, layer: Layer, /) -> Outcome[ImageFile]:
    """Decodes a Combined layer as RGBA."""
    return file.image(layer, combined_channels(layer.channels), config).map(lambda image: msgspec.structs.replace(image, pixels=image.rgba()))


def combined_layer(file: Multilayer, *, layer: str | None = None, view: str | None = None, preferred: str | None = None) -> Outcome[Layer]:
    """Selects a Combined layer by its owner and camera view, the compositor's result first, or a `REQUIRED` fault where a file has several views and none is named."""
    owners, views = owners_of(file), {index: spec.get_string_attribute("view") or None for index, spec in file.parts.items()}
    owner = next((name for name in (COMPOSITE, "", preferred) if name in owners), next(iter(owners), None)) if layer is None else layer

    def selected(owner: str) -> Outcome[Layer]:
        match tuple(found for found in owners.get(owner, ()) if view is None or views[found.part] == view):
            case (found,):
                return Ok(found)
            case (first, *rest):
                return Error(Fault.of(BlenderReason.REQUIRED, f"camera view for {owner}.{COMBINED} in {file.path}", tuple(views[found.part] for found in (first, *rest))))
            case _:
                return Error(Fault.of(Reason.ABSENT, file.path, member=f"{owner}.{COMBINED}" + ("" if view is None else f" ({view})")))

    return present(file.path, COMBINED, owner).bind(selected)


def picture_hash(file: Multilayer, layer: str | None = None, /) -> Outcome[ContentHash]:
    """Hashes the picture a render finished with, every camera view of it: the compositor's result, or that of a view layer without one."""
    owners = owners_of(file)
    owner = next((name for name in (COMPOSITE, "", layer) if name in owners), next(iter(owners), None))
    match owners.get(owner or "", ()):
        case ():
            return Error(Fault.of(Reason.ABSENT, file.path, member=COMBINED))
        case found:
            views = sorted(found, key=lambda held: str(file.parts[held.part].get_string_attribute("view")))
            return file.planes(held.picked(combined_channels(held.channels)) for held in views).map(lambda planes: content_hash(CompletedRender, arrays=planes))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CompletedRender", "RenderOrigin", "RenderSource", "combined_pass", "picture_hash"]
