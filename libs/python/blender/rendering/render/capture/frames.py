"""Saved multilayer render pixels, source selection, and capture metadata."""

from collections.abc import Callable, Mapping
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
from rasm.image_data.color.management import display_view
from rasm.rasters.camera.lenses import Optics
from rasm.rasters.color.processors import color_space
from rasm.rasters.color.viewing import captured_scene_source, DisplayView
from rasm.rasters.files.images import ImageFile
from rasm.rasters.files.multilayer import Layer, Multilayer
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.hashes import content_hash, ContentHash
from rasm.render.capture.color_origins import flow
from rasm.render.files.written import Written

# --- [VALUES] ---------------------------------------------------------------------------

COMBINED: Final = "Combined"

COMPOSITE: Final = "Composite"

# --- [TYPES] ----------------------------------------------------------------------------


class CanonicalCapture(msgspec.Struct, frozen=True, kw_only=True):
    """Single canonical EXR capture passed atomically with its deterministic digest and stable metadata to history and exports."""

    path: Path
    digest: ContentHash
    metadata: Mapping[str, str] = MappingProxyType({})
    ephemeral: bool = False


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


class CompletedRender(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Finished render in one multilayer file, how its pixels are encoded, and what made it.

    `number` is the render's own for the session, so a slot, a stored copy and a drawing can name the same one. A picture made with effects nobody knows has no `space`, `sample` or camera.
    """

    file: Multilayer
    config: PyOpenColorIO.Config
    number: int | None = None
    picture: ContentHash | None = None
    sample: SceneFrame | None = None
    encoding: Outcome[Option[PyOpenColorIO.Processor]]
    source_encoding: Outcome[Option[PyOpenColorIO.Processor]]
    scene: Option[IdReference[bpy.types.Scene]] = NOTHING
    space: Option[str] = NOTHING
    raw: Option[RenderSource] = NOTHING
    view: Option[DisplayView] = NOTHING
    finished: str | None = None
    blend_file: str = ""
    scene_name: str = ""
    camera_name: str = ""
    engine: str = ""
    capture: Option[CanonicalCapture] = NOTHING
    codes: Outcome[Path | None] = Ok(None)
    written: tuple[Written, ...] = ()

    @classmethod
    def stored(cls, file: Multilayer, config: PyOpenColorIO.Config, *, space: Option[str], raw: Option[RenderSource] = NOTHING, sample: SceneFrame | None = None) -> Self:
        """Reads an explicitly selected ordinary file under current color definitions without copying the OCIO config."""
        encodings = {name: captured_scene_source(config, name) for name in dict.fromkeys((*space.to_list(), *(source.space for source in raw.to_list())))}
        return cls(
            file=file,
            config=config,
            space=space,
            raw=raw,
            sample=sample,
            finished=raw.bind(lambda source: option.of_optional(source.layer)).to_optional(),
            encoding=space.to_result_with(partial(Fault.of, Reason.ABSENT, file.path, member="encoding colorspace")).bind(lambda name: encodings[name]),
            source_encoding=raw.to_result_with(partial(Fault.of, Reason.ABSENT, file.path, member="raw render source")).bind(lambda source: encodings[source.space]),
        )

    def layer(self, view: str | None = None) -> Outcome[Layer]:
        """Returns the layer `read` decodes, from the file's headers alone."""
        return combined_layer(self.file, view=option.of_optional(view), preferred=option.of_optional(self.finished))

    def read(self, *, view: Option[str] = NOTHING) -> Outcome[ImageFile]:
        """Reads final pixels in their captured encoding."""
        return self.space.to_result_with(partial(Fault.of, Reason.ABSENT, self.file.path, member="encoding colorspace")).bind(
            lambda space: self.layer(view.to_optional()).bind(partial(combined_image, self.file, self.config)).map(lambda file: msgspec.structs.replace(file, colorspace=space))
        )

    def source(self, *, layer: Option[str] = NOTHING, view: Option[str] = NOTHING) -> Outcome[ImageFile]:
        """Reads pre-effects pixels using captured native source selection."""
        return self.raw.to_result_with(partial(Fault.of, Reason.ABSENT, self.file.path, member="raw render source")).bind(lambda raw: source_image(self.file, self.config, raw, layer=layer, view=view))


type Consume = Callable[[CompletedRender], Outcome[Option[str]]]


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
    sample: SceneFrame | None
    blend_file: str
    scene_name: str
    camera_name: str
    engine: str

    @classmethod
    def of(
        cls, scene: bpy.types.Scene, config: PyOpenColorIO.Config, /, *, number: int, blend_file: str, effects: tuple[bpy.types.SceneCompositorEffect, ...] | None, layer: str | None = None
    ) -> Outcome[Self]:
        """Reads what made the picture a scene just rendered.

        Args:
            scene: Scene still at the frame it rendered.
            config: Color definitions it rendered with.
            number: The render's own number.
            blend_file: File the scene is from.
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
            output = flow(config, effects, Some(linear)).default_value(Some(linear)).bind(resolved) if effects is not None else NOTHING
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
                sample=SceneFrame.of(scene) if known else None,
                blend_file=blend_file,
                scene_name=scene.name,
                camera_name="" if camera is None else camera.name,
                engine=scene.render.engine,
            )

        return color_space(config, PyOpenColorIO.ROLE_SCENE_LINEAR).map(read)

    def finished_layer(self, file: Multilayer, /) -> str | None:
        """Returns the view layer whose picture Blender shows as the result, `None` where a compositor made it."""
        owners = owners_of(file)
        return None if COMPOSITE in owners else next((name for name in self.layers if name in owners), None)

    def completed(
        self, file: Multilayer, picture: ContentHash, /, *, codes: Outcome[Path | None] = Ok(None), capture: Option[CanonicalCapture] = NOTHING, written: tuple[Written, ...] = ()
    ) -> CompletedRender:
        """Joins what made the frame with its saved pixels."""
        owners, finished = owners_of(file), self.finished_layer(file)
        raw = tuple(name for name in owners if name and name != COMPOSITE)
        layer = finished or (self.first_layer if self.first_layer in raw else raw[0] if len(raw) == 1 else None)
        plain: Option[tuple[str, Option[DisplayView]]] = option.of_optional(self.view).map(lambda view: (self.source_space, Some(view)))
        output = self.output if COMPOSITE in owners else plain
        space = output.map(lambda held: held[0])
        return CompletedRender(
            file=file,
            config=self.config,
            number=self.number,
            picture=picture,
            sample=self.sample,
            scene=Some(self.scene),
            space=space,
            raw=Some(RenderSource(space=self.source_space, layer=layer, view=self.view, camera=self.optics)) if raw else NOTHING,
            view=output.bind(lambda held: held[1]),
            finished=finished,
            encoding=space.to_result_with(partial(Fault.of, Reason.ABSENT, file.path, member="encoding colorspace")).bind(lambda name: self.encodings[name]),
            source_encoding=self.encodings[self.source_space],
            blend_file=self.blend_file,
            scene_name=self.scene_name,
            camera_name=self.camera_name,
            engine=self.engine,
            capture=capture,
            codes=codes,
            written=written,
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def stable_metadata_key(name: str) -> bool:
    """Returns whether an EXR metadata attribute name is deterministic across identical renders."""
    return name not in {"Date", "DateTime", "RenderTime", "Memory", "Hostname"} and not (
        name.startswith("cycles.") and name.rpartition(".")[2] in {"total_time", "render_time", "synchronization_time"}
    )


def header_metadata(file: Multilayer) -> Mapping[str, str]:
    """Extracts stable string header attributes from the first part of `file`."""
    return MappingProxyType({
        param.name: str(param.value) for spec in option.of_optional(next(iter(file.parts.values()), None)).to_list() for param in spec.extra_attribs if stable_metadata_key(param.name)
    })


def source_image(file: Multilayer, config: PyOpenColorIO.Config, raw: RenderSource, *, layer: Option[str] = NOTHING, view: Option[str] = NOTHING) -> Outcome[ImageFile]:
    """Reads a captured raw encoding and selected native view layer, requiring a choice when no default is proven."""
    return (
        layer
        .or_else_with(lambda: option.of_optional(raw.layer))
        .to_result_with(partial(Fault.of, Reason.UNMET, file.path, member="raw render view layer"))
        .bind(lambda name: combined_part(file, config, layer=Some(name), view=view))
        .map(lambda image: msgspec.structs.replace(image, colorspace=raw.space))
    )


def owners_of(file: Multilayer) -> Mapping[str, tuple[Layer, ...]]:
    """Indexes every native Combined layer under its output owner."""
    entries = sorted(((owner, found) for found in file.layers for owner, _, kind in (found.name.rpartition("."),) if kind in {COMBINED, ""}), key=lambda pair: pair[0])
    return MappingProxyType({owner: tuple(found for _, found in group) for owner, group in groupby(entries, key=lambda pair: pair[0])})


def combined_channels(available: tuple[str, ...]) -> tuple[str, ...]:
    """Selects the native Combined color channels with alpha when present."""
    return "R", "G", "B", *(channel for channel in available if channel == "A")


def combined_pass(path: str, config: PyOpenColorIO.Config, layer: Option[str] = NOTHING, *, view: Option[str] = NOTHING) -> Outcome[ImageFile]:
    """Reads associated Combined RGBA and requires a view when the selected layer is multiview."""
    return Multilayer.read(Path(path)).bind(lambda file: combined_part(file, config, layer=layer, view=view))


def combined_part(file: Multilayer, config: PyOpenColorIO.Config, *, layer: Option[str] = NOTHING, view: Option[str] = NOTHING, preferred: Option[str] = NOTHING) -> Outcome[ImageFile]:
    """Selects the Combined owner, then its native camera-view part."""
    return combined_layer(file, layer=layer, view=view, preferred=preferred).bind(partial(combined_image, file, config))


def combined_image(file: Multilayer, config: PyOpenColorIO.Config, layer: Layer, /) -> Outcome[ImageFile]:
    """Decodes a Combined layer as RGBA."""
    return file.image(layer, combined_channels(layer.channels), config).map(lambda image: msgspec.structs.replace(image, pixels=image.rgba()))


def combined_layer(file: Multilayer, *, layer: Option[str] = NOTHING, view: Option[str] = NOTHING, preferred: Option[str] = NOTHING) -> Outcome[Layer]:
    """Selects a Combined layer by its owner and camera view, the compositor's result first, or a `REQUIRED` fault where a file has several views and none is named."""
    owners, views = owners_of(file), {index: Some(spec.get_string_attribute("view")).filter(bool) for index, spec in file.parts.items()}

    def fallback() -> Option[str]:
        return (
            next((Some(name) for name in (COMPOSITE, "") if name in owners), NOTHING).or_else(preferred.filter(owners.__contains__)).or_else_with(lambda: option.of_optional(next(iter(owners), None)))
        )

    def selected(owner: str) -> Outcome[Layer]:
        match tuple(found for found in owners.get(owner, ()) if view.is_none() or views[found.part] == view):
            case (found,):
                return Ok(found)
            case (first, *rest):
                return Error(Fault.of(BlenderReason.REQUIRED, f"camera view for {owner}.{COMBINED} in {file.path}", tuple(views[found.part] for found in (first, *rest))))
            case _:
                return Error(Fault.of(Reason.ABSENT, file.path, member=f"{owner}.{COMBINED}" + view.map(lambda name: f" ({name})").default_value("")))

    return layer.or_else_with(fallback).to_result_with(partial(Fault.of, Reason.ABSENT, file.path, member=COMBINED)).bind(selected)


def picture_hash(file: Multilayer, layer: str | None = None, /) -> Outcome[ContentHash]:
    """Hashes the picture a render finished with, every camera view of it: the compositor's result, or that of a view layer without one."""
    owners = owners_of(file)
    owner = next((name for name in (COMPOSITE, "", layer) if name in owners), next(iter(owners), None))
    match owners.get(owner or "", ()):
        case ():
            return Error(Fault.of(Reason.ABSENT, file.path, member=COMBINED))
        case found:
            views = sorted(found, key=lambda held: str(file.parts[held.part].get_string_attribute("view")))
            return file.planes((held, combined_channels(held.channels)) for held in views).map(lambda planes: content_hash(CompletedRender, arrays=planes))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CanonicalCapture", "CompletedRender", "Consume", "FrameCapture", "RenderSource", "combined_part", "combined_pass", "picture_hash"]
