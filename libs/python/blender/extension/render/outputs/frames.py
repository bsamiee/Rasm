"""Saved multilayer render pixels, source selection, and capture metadata."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from functools import partial
from itertools import groupby
from pathlib import Path
from types import MappingProxyType
from typing import Final, Self

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.imaging.color.processors import captured_scene_source, DisplayView
from rasm.imaging.files.images import ImageFile
from rasm.imaging.files.multilayer import Layer, Multilayer
from rasm.imaging.geometry.lenses import Optics
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.stores import ContentHash

from ...data.ids.references import Handle
from ...errors import HostReason

type Consume = Callable[[CompletedRender], Outcome[Option[str]]]


COMBINED: Final = "Combined"


COMPOSITE: Final = "Composite"


class SceneSample(msgspec.Struct, frozen=True):
    """Scene position before time remapping."""

    frame: int
    subframe: float = 0.0

    @classmethod
    def of(cls, scene: bpy.types.Scene, /) -> Self:
        """Reads Blender's exact scene position."""
        return cls(scene.frame_current, scene.frame_subframe)

    def apply(self, scene: bpy.types.Scene, /) -> None:
        """Evaluates the scene and its camera at this position."""
        scene.frame_set(self.frame, subframe=self.subframe)

    @classmethod
    def preserve(cls, scope: ExitStack, scene: bpy.types.Scene, /) -> None:
        """Restores scene evaluation before restoring its active camera."""
        scope.callback(setattr, scene, "camera", scene.camera)
        scope.callback(cls.of(scene).apply, scene)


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
    """Owned multilayer file, canonical capture identity, and production facts held through deferred consumption."""

    file: Multilayer
    config: PyOpenColorIO.Config
    number: int | None
    sample: SceneSample | None = None
    encoding: Outcome[Option[PyOpenColorIO.Processor]]
    source_encoding: Outcome[Option[PyOpenColorIO.Processor]]
    scene: Option[Handle[bpy.types.Scene]] = NOTHING
    space: Option[str] = NOTHING
    raw: Option[RenderSource] = NOTHING
    view: Option[DisplayView] = NOTHING
    slot: int | None = None
    slot_name: str | None = None
    capture: Option[CanonicalCapture] = NOTHING
    codes: Outcome[Option[NDArray[numpy.uint8 | numpy.uint16]]] = Ok(NOTHING)

    @classmethod
    def stored(cls, file: Multilayer, config: PyOpenColorIO.Config, *, space: Option[str], raw: Option[RenderSource] = NOTHING, number: int | None = None, sample: SceneSample | None = None) -> Self:
        """Reads an explicitly selected ordinary file under current color definitions without copying the OCIO config."""
        encodings = {name: captured_scene_source(config, name) for name in dict.fromkeys((*space.to_list(), *(source.space for source in raw.to_list())))}
        return cls(
            file=file,
            config=config,
            space=space,
            raw=raw,
            number=number if sample is None else sample.frame,
            sample=sample,
            encoding=space.to_result_with(partial(Fault.of, Reason.ABSENT, file.path, member="encoding colorspace")).bind(lambda name: encodings[name]),
            source_encoding=raw.to_result_with(partial(Fault.of, Reason.ABSENT, file.path, member="raw render source")).bind(lambda source: encodings[source.space]),
        )

    def read(self, *, view: Option[str] = NOTHING) -> Outcome[ImageFile]:
        """Reads final pixels in their captured encoding."""
        return self.space.to_result_with(partial(Fault.of, Reason.ABSENT, self.file.path, member="encoding colorspace")).bind(
            lambda space: combined_part(self.file, self.config, partial(selected_output, preferred=self.raw.bind(lambda raw: option.of_optional(raw.layer))), view).map(
                lambda file: msgspec.structs.replace(file, colorspace=space)
            )
        )

    def source(self, *, layer: Option[str] = NOTHING, view: Option[str] = NOTHING) -> Outcome[ImageFile]:
        """Reads pre-effects pixels using captured native source selection."""
        return self.raw.to_result_with(partial(Fault.of, Reason.ABSENT, self.file.path, member="raw render source")).bind(lambda raw: source_image(self.file, self.config, raw, layer=layer, view=view))


class FrameCapture(msgspec.Struct, frozen=True, kw_only=True):
    """Production facts and prepared consumers of one native frame."""

    scene: Handle[bpy.types.Scene]
    config: PyOpenColorIO.Config
    output: Option[tuple[str, Option[DisplayView]]]
    source_space: str
    encodings: Mapping[str, Outcome[Option[PyOpenColorIO.Processor]]]
    compositor_layer: str
    requested_layer: Option[str]
    view: DisplayView
    camera: tuple[float, float] | None
    sample: SceneSample
    consumers: tuple[Outcome[Consume], ...]

    def completed(self, file: Multilayer, codes: Outcome[Option[NDArray[numpy.uint8 | numpy.uint16]]], slot: int | None, slot_name: str | None, capture: Option[CanonicalCapture]) -> CompletedRender:
        """Resolves actual final and raw source ownership from native saved parts."""
        owners = owners_of(file)
        raw = tuple(name for name in owners if name and name != COMPOSITE)
        preferred = self.requested_layer.or_else(Some(self.compositor_layer) if COMPOSITE in owners else NOTHING)
        layer = preferred.filter(raw.__contains__).or_else(Some(raw[0]) if len(raw) == 1 else NOTHING)
        output = self.output if COMPOSITE in owners else Some((self.source_space, Some(self.view)))
        space, formation = output.map(lambda held: held[0]), output.bind(lambda held: held[1])
        return CompletedRender(
            file=file,
            config=self.config,
            scene=Some(self.scene),
            space=space,
            raw=Some(RenderSource(space=self.source_space, layer=layer.to_optional(), view=self.view, camera=self.camera)) if raw else NOTHING,
            view=formation,
            number=self.sample.frame,
            sample=self.sample,
            encoding=space.to_result_with(partial(Fault.of, Reason.ABSENT, file.path, member="encoding colorspace")).bind(lambda name: self.encodings[name]),
            source_encoding=self.encodings[self.source_space],
            slot=slot,
            slot_name=slot_name,
            capture=capture,
            codes=codes,
        )


def source_image(file: Multilayer, config: PyOpenColorIO.Config, raw: RenderSource, *, layer: Option[str] = NOTHING, view: Option[str] = NOTHING) -> Outcome[ImageFile]:
    """Reads a captured raw encoding and selected native view layer, requiring a choice when no default is proven."""
    return (
        layer
        .or_else_with(lambda: option.of_optional(raw.layer))
        .to_result_with(partial(Fault.of, Reason.UNMET, file.path, member="raw render view layer"))
        .bind(lambda name: combined_part(file, config, lambda _: Some(name), view))
        .map(lambda image: msgspec.structs.replace(image, colorspace=raw.space))
    )


def owners_of(file: Multilayer) -> Mapping[str, tuple[Layer, ...]]:
    """Indexes every native Combined layer under its output owner."""
    entries = sorted(((owner, found) for found in file.layers for owner, _, kind in (found.name.rpartition("."),) if kind in {COMBINED, ""}), key=lambda pair: pair[0])
    return MappingProxyType({owner: tuple(found for _, found in group) for owner, group in groupby(entries, key=lambda pair: pair[0])})


def combined(path: str, config: PyOpenColorIO.Config, layer: Option[str] = NOTHING, *, view: Option[str] = NOTHING) -> Outcome[ImageFile]:
    """Reads a saved render's Combined RGBA.

    Args:
        path: Saved multilayer render.
        config: Configuration resolving native file colorspace tags.
        layer: View layer to read, else the compositor's output, then the unnamed sequencer layer, then the first view layer.
        view: Camera view from native part metadata, required when a layer holds more than one view.

    Returns:
        Associated RGBA image with native source colorspace, absent fault without a matching layer or view, required fault for an ambiguous camera view.
    """
    return Multilayer.read(Path(path)).bind(lambda file: combined_part(file, config, lambda owners: layer.or_else_with(lambda: selected_output(owners)), view))


def selected_output(owners: Mapping[str, tuple[Layer, ...]], *, preferred: Option[str] = NOTHING) -> Option[str]:
    """Selects Composite, unnamed output, captured raw selection, then first raw output."""
    return next((Some(name) for name in (COMPOSITE, "") if name in owners), preferred.filter(owners.__contains__)).or_else_with(lambda: next((Some(name) for name in owners), NOTHING))


def combined_part(file: Multilayer, config: PyOpenColorIO.Config, selection: Callable[[Mapping[str, tuple[Layer, ...]]], Option[str]], view: Option[str]) -> Outcome[ImageFile]:
    """Selects the Combined owner before selecting its native camera-view part."""
    owners = owners_of(file)
    views = {index: Some(spec.get_string_attribute("view")).filter(bool) for index, spec in file.parts.items()}

    def selected(owner: str) -> Outcome[ImageFile]:
        match tuple(found for found in owners.get(owner, ()) if view.is_none() or views[found.part] == view):
            case (found,):
                return file.image(found, ("R", "G", "B", "A"), config)
            case (first, *rest):
                return Error(Fault.of(HostReason.REQUIRED, f"camera view for {owner}.{COMBINED} in {file.path}", tuple(views[found.part] for found in (first, *rest))))
            case _:
                return Error(Fault.of(Reason.ABSENT, file.path, member=f"{owner}.{COMBINED}" + view.map(lambda name: f" ({name})").default_value("")))

    return selection(owners).to_result_with(partial(Fault.of, Reason.ABSENT, file.path, member=COMBINED)).bind(selected)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["COMBINED", "CanonicalCapture", "CompletedRender", "Consume", "FrameCapture", "RenderSource", "SceneSample", "combined", "header_metadata", "source_image", "stable_metadata_key"]
