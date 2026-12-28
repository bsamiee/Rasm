"""Display views as an effect, and pictures fitted to the peak of an HDR display."""

from collections.abc import Callable, Generator
from contextlib import contextmanager
from functools import partial
from itertools import starmap
from typing import Annotated, Final, override

import bpy
from expression import NOTHING, Ok, Option, option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.callbacks import Subscription
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.registration.declarations import Declarations
from rasm.compositing.color.transforms import convert_to_display, eetf, pointwise_color
from rasm.compositing.effects.declaration import CompositorEffect, CompositorRecord, Mix
from rasm.compositing.effects.entries import placed_effects, PlacedEffect
from rasm.compositing.effects.graphs import GraphInputs
from rasm.compositing.effects.scene_settings import Holds
from rasm.compositing.panels.effect_commands import EffectForm
from rasm.compositing.panels.viewers import measuring
from rasm.datablocks.rna.conditions import Condition
from rasm.datablocks.rna.paths import beneath
from rasm.datablocks.rna.structs import BpyStruct, context_member
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.records import Snapshot
from rasm.image_data.color import display_view, display_view_properties
from rasm.nodes.expressions.values import Expr, Input
from rasm.nodes.interfaces.sockets import Fixed
from rasm.nodes.trees.keys import KeyedTree
from rasm.rasters.analysis.metering import pq_peak
from rasm.rasters.color.colorimetry import ST2084_CONSTANTS
from rasm.rasters.color.processors import color_space, converted, hdr, named_space, pq
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.files.buffers import unassociated
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import accumulated, combined, Fault, Outcome, present, Reason
from rasm.records.fields import Identifier, Unit
from rasm.render.capture.color_origins import output_origin

# --- [VALUES] ---------------------------------------------------------------------------

DISPLAY_NODE: Final[Identifier] = "display"

# --- [TYPES] ----------------------------------------------------------------------------


type Nits = Annotated[float, msgspec.Meta(ge=0.0, le=ST2084_CONSTANTS.peak, extra={"unit": "cd/m2"})]


class ViewTransform(CompositorRecord, frozen=True, kw_only=True):
    """Forms the picture for a display through one of its views."""

    display_view: Annotated[DisplayView, Fixed]

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Forms straight color, as a view on half-covered light would brighten every soft edge."""
        return pointwise_color("formed", inputs.color, lambda color: Ok(convert_to_display(color, self.display_view, key=DISPLAY_NODE)))


class HDRPeakMapping(CompositorRecord, frozen=True, kw_only=True):
    """Fits a PQ picture to a display's own peak and black, as BT.2390 describes."""

    source_peak: Annotated[Input[Nits], msgspec.Meta(description="Brightest channel of the picture")] = ST2084_CONSTANTS.peak
    target_peak: Annotated[Input[Nits], msgspec.Meta(description="Peak of the display", extra={"usual": (100.0, 4000.0)})] = 1000.0
    display_black: Annotated[Input[Unit], msgspec.Meta(description="Black of the display as a share of its peak")] = 0.0
    knee_offset: Annotated[Input[float], msgspec.Meta(ge=0.5, le=2.0, description="Where the roll-off starts below the peak, 0.5 in BT.2390")] = 0.5

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        return Ok(eetf(inputs.color, source=self.source_peak, target=self.target_peak, black=self.display_black, knee=self.knee_offset))


# --- [DISPLAYS]


class DisplayFollowing(msgspec.Struct, frozen=True):
    """Keeps every View Transform on the display its scene shows, through the view Blender matches to the one before."""

    @staticmethod
    @contextmanager
    def declarations(addon: Addon, /) -> Generator[Declarations]:
        """Has the views follow once a person chose another display."""

        def matched(held: PlacedEffect[ViewTransform], node: bpy.types.CompositorNodeConvertToDisplay) -> Outcome[bool]:
            device = {"display_settings.display_device": str(held.scene.display_settings.display_device)}
            view = write(node, device).map(lambda _: display_view(node))
            return view.bind(lambda found: revise_view(held, lambda prior: msgspec.structs.replace(found, exposure=prior.exposure, gamma=prior.gamma)))

        def followed() -> Outcome[Option[str]]:
            shown = (row for scene in bpy.data.scenes for row in displays(addon, scene) if row[1].display_settings.display_device != scene.display_settings.display_device)
            return accumulated(starmap(matched, shown)).map(lambda moved: Some("Follow Display Device") if moved else NOTHING)

        with addon.scheduler.deferred(followed) as defer:

            def notified() -> Outcome[None]:
                defer()
                return Ok(None)

            yield (Subscription(bpy.types.ColorManagedDisplaySettings, ("display_device",), notified),)


class HdrWindow(Condition, frozen=True, kw_only=True):
    """Window showing HDR color while the context scene's preview forms an HDR frame, PQ alone under `absolute`."""

    absolute: bool = False

    def formed(self, context: bpy.types.Context) -> bool:
        """Whether the context scene's preview forms the frame into an HDR display space, absolute PQ under `absolute`, without mutating RNA or sampling curves."""

        def preview(scene: bpy.types.Scene) -> Option[PyOpenColorIO.ColorSpace]:
            config = PyOpenColorIO.GetCurrentConfig()
            entries = (entry for entry in scene.compositor_effects if entry.enable_for_preview)
            match output_origin(config, entries):
                case Some(DisplayView() as view):
                    return view.colorspace(config)
                case Some(str(name)):
                    return named_space(config, name).filter(lambda space: not space.isData()).bind(lambda _: display_view(scene, adjusted=False).colorspace(config))
                case _:
                    return NOTHING

        return option.of_optional(context.scene).bind(preview).filter(pq if self.absolute else hdr).is_some()

    @override
    def holds(self, context: bpy.types.Context, item: BpyStruct | None = None) -> bool:
        return self.formed(context) and any(window.support_hdr_color for window in option.of_optional(context.window).to_list())

    @property
    @override
    def message(self) -> str:
        return f"frame formed for {'PQ' if self.absolute else 'HDR'} display in window with HDR color"


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [VIEWS]


def unformed(scene: bpy.types.Scene) -> Outcome[Snapshot]:
    """Scene view settings passing formed values through: the scene display's data view with no look, exposure, gamma, white balance, or curve."""
    display = scene.display_settings.display_device
    return present(display, "data view", DisplayView.data(PyOpenColorIO.GetCurrentConfig(), display)).map(view_snapshot)


def view_snapshot(view: DisplayView) -> Snapshot:
    return Snapshot.of(bpy.types.Scene, {path: setting for path, setting in display_view_properties(view).items() if beneath(path, "view_settings")})


def displays(addon: Addon, scene: bpy.types.Scene) -> tuple[tuple[PlacedEffect[ViewTransform], bpy.types.CompositorNodeConvertToDisplay], ...]:
    """Returns the View Transform effects of a scene in stack order, each with the Convert to Display node of its group."""
    held = placed_effects(scene, view_transform, addon.manifest.id)
    nodes = ((placed, keys.nodes.get(DISPLAY_NODE)) for placed in held for keys in KeyedTree.used_by(placed.owner, placed.namespace).to_option().to_list())
    return tuple((placed, node) for placed, node in nodes if isinstance(node, bpy.types.CompositorNodeConvertToDisplay))


def formed_view(addon: Addon, scene: bpy.types.Scene) -> Outcome[Option[DisplayView]]:
    """Returns the earliest formation entry's view, Nothing without one."""
    found = next(iter(placed_effects(scene, view_transform, addon.manifest.id)), None)
    return Ok(NOTHING) if found is None else found.read().map(lambda held: Some(held.record.display_view))


def current_view(addon: Addon, scene: bpy.types.Scene) -> Outcome[DisplayView]:
    """Returns the earliest formation entry's view, else the scene's."""
    return formed_view(addon, scene).map(lambda held: held.default_with(lambda: display_view(scene)))


def displayed_frame(addon: Addon, scene: bpy.types.Scene, plane: NDArray[numpy.float32], source: str, config: PyOpenColorIO.Config) -> Outcome[ImageFile]:
    """Returns display values of a written frame: a formation entry's frame tagged with its view's colorspace, else formed through the scene view."""

    def tagged(view: DisplayView) -> Outcome[ImageFile]:
        return combined(
            converted(config, PyOpenColorIO.ColorSpaceTransform(src=source, dst=PyOpenColorIO.ROLE_SCENE_LINEAR), plane), present(config, f"{view.display}/{view.view}", view.colorspace(config))
        ).map(lambda pixels, colorspace: ImageFile(pixels=pixels, colorspace=colorspace.getName()))

    return formed_view(addon, scene).bind(lambda held: held.map(tagged).default_with(lambda: display_view(scene).image(config, plane, source)))


def encoding(addon: Addon, scene: bpy.types.Scene, config: PyOpenColorIO.Config) -> Outcome[tuple[DisplayView, PyOpenColorIO.Processor]]:
    """Returns the encoding view of the current view's display with its processor."""

    def found(view: DisplayView) -> Outcome[tuple[DisplayView, PyOpenColorIO.Processor]]:
        return DisplayView.for_encoding(config, view.display).bind(lambda held: present(view.display, "encoding view", held))

    return current_view(addon, scene).bind(found)


def revise_view(placed: PlacedEffect[ViewTransform], change: Callable[[DisplayView], DisplayView]) -> Outcome[bool]:
    return placed.change(lambda record: Ok(msgspec.structs.replace(record, display_view=change(record.display_view))))


def reformed(addon: Addon, scene: bpy.types.Scene, change: Callable[[DisplayView], DisplayView], unformed_write: Callable[[], Outcome[bool]]) -> Outcome[bool]:
    """Writes a changed view into the earliest formation entry, else the scene view settings, answering whether either changed."""
    found = next(iter(placed_effects(scene, view_transform, addon.manifest.id)), None)
    return unformed_write() if found is None else revise_view(found, change)


# --- [COMMANDS]


def measure_peak(placed: PlacedEffect[HDRPeakMapping], file: ImageFile, /) -> Outcome[bool]:
    """Measure the brightest channel of the PQ picture entering the effect."""
    plane = file.rgba()
    return (
        color_space(PyOpenColorIO.GetCurrentConfig(), file.colorspace)
        .filter_with(pq, lambda _space: Fault.of(Reason.OUTSIDE, peak_mapping.title, file.colorspace, member="PQ input colorspace"))
        .map(lambda _: pq_peak(unassociated(plane)[..., :3], plane[..., 3] > 0.0))
        .bind(lambda peak: peak.map(lambda nits: placed.change(lambda held: Ok(msgspec.structs.replace(held, source_peak=nits)))).default_value(Ok(False)))
    )


def use_display_encoding_only(call: Call[EffectForm]) -> Outcome[OperatorResult]:
    """Encode for the display with no look or tone curve of its own, for a picture a tone mapper has already formed."""

    def selected(scene: bpy.types.Scene, found: tuple[DisplayView, PyOpenColorIO.Processor]) -> Outcome[OperatorResult]:
        target, _ = found

        def apply_scene() -> Outcome[bool]:
            applied = view_snapshot(target).apply(scene)
            return applied.outcome.map(lambda _: bool(applied.written))

        return reformed(call.addon, scene, lambda _view: target, apply_scene).map(lambda changed: Finished() if changed else Cancelled(reason=f"The picture is already encoded through {target.view}"))

    return context_member(call.context, bpy.types.Scene).bind(lambda scene: encoding(call.addon, scene, PyOpenColorIO.GetCurrentConfig()).bind(partial(selected, scene)))


# --- [COMPOSITION] ----------------------------------------------------------------------

view_transform: Final = CompositorEffect(
    ViewTransform,
    mix=Mix.REPLACE,
    pointwise=True,
    synonyms=("display", "formation", "view transform", "agx", "aces", "filmic", "srgb", "p3", "hdr", "ocio", "output"),
    source=lambda scene: ViewTransform(display_view=display_view(scene)),
    holds=Holds(scene=unformed),
    registers=(Operator(form=EffectForm, run=use_display_encoding_only), DisplayFollowing()),
)
peak_mapping: Final = measuring(
    CompositorEffect(HDRPeakMapping, mix=Mix.STRAIGHT, pointwise=True, synonyms=("peak mapping", "hdr", "pq", "nits", "bt2390", "eetf", "rolloff", "highlights", "clip"), main=("target_peak",)),
    measure_peak,
    native=True,
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["HDRPeakMapping", "HdrWindow", "ViewTransform", "current_view", "displayed_frame", "displays", "encoding", "formed_view", "peak_mapping", "reformed", "view_transform"]
