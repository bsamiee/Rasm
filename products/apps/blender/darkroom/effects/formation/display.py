"""Display views as an effect, and pictures fitted to the peak of an HDR display."""

from collections.abc import Callable
from functools import partial
from typing import Annotated, Final, override

import bpy
from expression import Ok, Option, option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
from rasm.image_data.color.views import viewed

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Operator
from rasm.addons.commands.results import Answer, Done, Unchanged
from rasm.addons.lifecycle.identity import Identity
from rasm.compositing.color.displays import DISPLAY_NODE, display_nodes, DisplayFollowing, scene_view
from rasm.compositing.color.transforms import convert_to_display, eetf
from rasm.compositing.effects.entries import Named
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.holds import Holds
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.records import CompositorRecord, Mix
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.snapshots.records import Snapshot
from rasm.image_data.color import views
from rasm.nodes.expressions.terms import Expr, Input
from rasm.nodes.interfaces.ports import Fixed
from rasm.rasters.analysis.metering import pq_peak
from rasm.rasters.color.colorimetry import ST2084_CONSTANTS
from rasm.rasters.color.processors import color_space, converted, pq
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.files.buffers import unassociated
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.fields import Unit
from rasm.render_sessions.editors.viewers import READ

# --- [TYPES] ----------------------------------------------------------------------------


type Nits = Annotated[float, msgspec.Meta(ge=0.0, le=ST2084_CONSTANTS.peak, extra={"unit": "cd/m2"})]


class ViewTransform(CompositorRecord, frozen=True, kw_only=True):
    """Forms the picture for a display through one of its views."""

    display_view: Annotated[DisplayView, Fixed]

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        return Ok(convert_to_display(inputs.color, self.display_view, key=Some(DISPLAY_NODE)))


class HDRPeakMapping(CompositorRecord, frozen=True, kw_only=True):
    """Fits a PQ picture to a display's own peak and black, as BT.2390 describes."""

    source_peak: Annotated[Input[Nits], msgspec.Meta(description="Brightest channel of the picture")] = ST2084_CONSTANTS.peak
    target_peak: Annotated[Input[Nits], msgspec.Meta(description="Peak of the display", extra={"usual": (100.0, 4000.0)})] = 1000.0
    display_black: Annotated[Input[Unit], msgspec.Meta(description="Black of the display as a share of its peak")] = 0.0
    knee_offset: Annotated[Input[float], msgspec.Meta(ge=0.5, le=2.0, description="Where the roll-off starts below the peak, 0.5 in BT.2390")] = 0.5

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        return Ok(eetf(inputs.color, source=self.source_peak, target=self.target_peak, black=self.display_black, knee=self.knee_offset))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [VIEWS]


def unformed(scene: bpy.types.Scene) -> Outcome[Snapshot]:
    """Scene view settings passing formed values through: the scene display's data view with no look, exposure, gamma, white balance, or curve."""
    display = scene.display_settings.display_device
    return DisplayView.data(PyOpenColorIO.GetCurrentConfig(), display).to_result_with(partial(Fault.of, Reason.ABSENT, display, member="data view")).map(view_snapshot)


def view_snapshot(view: DisplayView) -> Snapshot:
    return Snapshot.of(bpy.types.Scene, {path: setting for path, setting in views.view_members(view).items() if path[0] == "view_settings"})


def store_followed(identity: Identity, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, _node: bpy.types.CompositorNodeConvertToDisplay, view: DisplayView) -> Outcome[bool]:
    """Stores the matched display view on `entry`, preserving its exposure and gamma."""
    return revise_view(identity, scene, entry, lambda prior: msgspec.structs.replace(view, exposure=prior.exposure, gamma=prior.gamma))


def displays(identity: Identity, scene: bpy.types.Scene) -> tuple[tuple[bpy.types.SceneCompositorEffect, bpy.types.CompositorNodeConvertToDisplay], ...]:
    """Returns the scene's formation entries in stack order, each with the Convert to Display node its group owns."""
    return display_nodes(identity, scene, entries=view_transform.entries(identity, scene))


def formed_view(identity: Identity, scene: bpy.types.Scene) -> Outcome[Option[DisplayView]]:
    """Returns the earliest formation entry's view, Nothing without one."""
    return view_transform.current(identity, scene).map(lambda found: found.map(lambda record: record.display_view))


def current_view(identity: Identity, scene: bpy.types.Scene) -> Outcome[DisplayView]:
    """Returns the earliest formation entry's view, else the scene's."""
    return scene_view(identity, scene, reader=formed_view)


def displayed_frame(identity: Identity, scene: bpy.types.Scene, plane: NDArray[numpy.float32], source: str, config: PyOpenColorIO.Config) -> Outcome[ImageFile]:
    """Returns display values of a written frame: a formation entry's frame tagged with its view's colorspace, else formed through the scene view."""

    def tagged(view: DisplayView) -> Outcome[ImageFile]:
        return combined(
            converted(config, PyOpenColorIO.ColorSpaceTransform(src=source, dst=PyOpenColorIO.ROLE_SCENE_LINEAR), plane),
            view.colorspace(config).to_result_with(partial(Fault.of, Reason.ABSENT, config, member=f"{view.display}/{view.view}")),
        ).map(lambda pixels, colorspace: ImageFile(pixels=pixels, colorspace=colorspace.getName()))

    return formed_view(identity, scene).bind(lambda held: held.map(tagged).default_with(lambda: viewed(scene).image(config, plane, source)))


def encoding(identity: Identity, scene: bpy.types.Scene, config: PyOpenColorIO.Config) -> Outcome[tuple[DisplayView, PyOpenColorIO.Processor]]:
    """Returns the encoding view of the current view's display with its processor."""

    def found(view: DisplayView) -> Outcome[tuple[DisplayView, PyOpenColorIO.Processor]]:
        return DisplayView.for_encoding(config, view.display).bind(lambda held: held.to_result_with(partial(Fault.of, Reason.ABSENT, view.display, member="encoding view")))

    return current_view(identity, scene).bind(found)


def revise_view(identity: Identity, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, change: Callable[[DisplayView], DisplayView]) -> Outcome[bool]:
    return view_transform.revised(identity, scene, entry, lambda record: Ok(msgspec.structs.replace(record, display_view=change(record.display_view))))


def reformed(identity: Identity, scene: bpy.types.Scene, change: Callable[[DisplayView], DisplayView], unformed_write: Callable[[], Outcome[bool]]) -> Outcome[bool]:
    """Writes a changed view into the earliest formation entry, else the scene view settings, answering whether either changed."""
    return option.of_optional(next(view_transform.entries(identity, scene), None)).map(lambda entry: revise_view(identity, scene, entry, change)).default_with(unformed_write)


# --- [COMMANDS]


def measure_peak(identity: Identity, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, file: ImageFile) -> Outcome[bool]:
    """Measure the brightest channel of the PQ picture entering the effect."""
    plane = file.rgba()
    return (
        color_space(PyOpenColorIO.GetCurrentConfig(), file.colorspace)
        .filter_with(pq, lambda _space: Fault.of(Reason.OUTSIDE, entry, file.colorspace, member="PQ input colorspace"))
        .map(lambda _: pq_peak(unassociated(plane)[..., :3], plane[..., 3] > 0.0))
        .bind(lambda peak: peak.map(lambda nits: peak_mapping.revised(identity, scene, entry, lambda held: Ok(msgspec.structs.replace(held, source_peak=nits)))).default_value(Ok(False)))
    )


def use_display_encoding_only(call: Call[Named]) -> Outcome[Answer]:
    """Encode for the display with no look or tone curve of its own, for a picture a tone mapper has already formed."""

    def selected(scene: bpy.types.Scene, found: tuple[DisplayView, PyOpenColorIO.Processor]) -> Outcome[Answer]:
        target, _ = found

        def apply_scene() -> Outcome[bool]:
            applied = view_snapshot(target).apply(scene)
            return applied.outcome.map(lambda _: bool(applied.written))

        return reformed(call.identity, scene, lambda _view: target, apply_scene).map(lambda changed: Done() if changed else Unchanged(reason=f"The picture is already encoded through {target.view}"))

    return context_member(call.context, bpy.types.Scene).bind(lambda scene: encoding(call.identity, scene, PyOpenColorIO.GetCurrentConfig()).bind(partial(selected, scene)))


# --- [COMPOSITION] ----------------------------------------------------------------------


def followed_view() -> CompositorEffect[ViewTransform]:
    """Binds display following to the entry selector of the same effect."""
    effect = CompositorEffect(
        ViewTransform,
        mix=Mix.REPLACE,
        pointwise=True,
        synonyms=("display", "formation", "view transform", "agx", "aces", "filmic", "srgb", "p3", "hdr", "ocio", "output"),
        source=lambda scene: ViewTransform(display_view=viewed(scene)),
        holds=Holds(scene=unformed),
    )
    return msgspec.structs.replace(effect, registers=(Operator(form=Named, run=use_display_encoding_only), DisplayFollowing(entries=effect.entries, on_match=store_followed)))


view_transform: Final = followed_view()
peak_mapping: Final = CompositorEffect(
    HDRPeakMapping,
    mix=Mix.STRAIGHT,
    pointwise=True,
    synonyms=("peak mapping", "hdr", "pq", "nits", "bt2390", "eetf", "rolloff", "highlights", "clip"),
    main=("target_peak",),
    registers=(READ.measuring(measure_peak, native=True),),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["HDRPeakMapping", "ViewTransform", "current_view", "displayed_frame", "displays", "encoding", "formed_view", "peak_mapping", "reformed", "view_transform"]
