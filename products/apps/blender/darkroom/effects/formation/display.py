"""Display formation from scene-linear light and BT.2390 peak mapping in PQ."""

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
from rasm.compositing.effects.inputs import entered
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.records import CompositorRecord, Mix
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.snapshots.records import Snapshot
from rasm.image_data.color import views
from rasm.nodes.expressions.terms import Expr
from rasm.nodes.interfaces.declarations import Interface
from rasm.nodes.interfaces.ports import Fixed, Socket
from rasm.rasters.analysis.metering import pq_peak
from rasm.rasters.color.colorimetry import ST2084_CONSTANTS
from rasm.rasters.color.processors import color_space, converted, pq
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.files.buffers import unassociated
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.render_sessions.editors.viewers import READ

# --- [VALUES] ---------------------------------------------------------------------------

SOURCE_PEAK: Final = Socket(
    key="source_peak", kind=bpy.types.NodeSocketFloat, description="Source channel peak in cd/m²", min_value=0.0, max_value=ST2084_CONSTANTS.peak, default_value=ST2084_CONSTANTS.peak
)
TARGET_PEAK: Final = Socket(key="target_peak", kind=bpy.types.NodeSocketFloat, description="Display peak in cd/m²", min_value=0.0, max_value=ST2084_CONSTANTS.peak, default_value=1000.0)
DISPLAY_BLACK: Final = Socket(key="display_black", kind=bpy.types.NodeSocketFloatFactor, description="Share of fitted peak luminance, inverse of display contrast ratio")
KNEE_OFFSET: Final = Socket(key="knee_offset", kind=bpy.types.NodeSocketFloat, description="Offset from fitted peak down to knee, 0.5 in BT.2390", min_value=0.5, max_value=2.0, default_value=0.5)

# --- [TYPES] ----------------------------------------------------------------------------


class Formation(CompositorRecord, frozen=True, kw_only=True):
    """Applies the selected display view to scene-linear color."""

    display_view: Annotated[DisplayView, Fixed]

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        return Ok(convert_to_display(shell.color, self.display_view, key=Some(DISPLAY_NODE)))


class PeakMapping(CompositorRecord, frozen=True, kw_only=True):
    """Per-channel PQ peak compression with Hermite roll-off and black lift."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Maps formed PQ codes through the BT.2390 EETF over live peak, black, and knee inputs."""
        return Ok(eetf(shell.color, source=shell.input(SOURCE_PEAK), target=shell.input(TARGET_PEAK), black=shell.input(DISPLAY_BLACK), knee=shell.input(KNEE_OFFSET)))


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
    return display_nodes(identity, scene, entries=formation.entries(identity, scene))


def formed_view(identity: Identity, scene: bpy.types.Scene) -> Outcome[Option[DisplayView]]:
    """Returns the earliest formation entry's view, Nothing without one."""
    return formation.current(identity, scene).map(lambda found: found.map(lambda record: record.display_view))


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
    return formation.revised(identity, scene, entry, lambda record: Ok(msgspec.structs.replace(record, display_view=change(record.display_view))))


def reformed(identity: Identity, scene: bpy.types.Scene, change: Callable[[DisplayView], DisplayView], unformed_write: Callable[[], Outcome[bool]]) -> Outcome[bool]:
    """Writes a changed view into the earliest formation entry, else the scene view settings, answering whether either changed."""
    return option.of_optional(next(formation.entries(identity, scene), None)).map(lambda entry: revise_view(identity, scene, entry, change)).default_with(unformed_write)


# --- [COMMANDS]


def measure_peak(identity: Identity, _scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, file: ImageFile) -> Outcome[bool]:
    """Measure the source peak from the entry's captured PQ samples."""
    plane = file.rgba()
    return (
        color_space(PyOpenColorIO.GetCurrentConfig(), file.colorspace)
        .filter_with(pq, lambda _space: Fault.of(Reason.OUTSIDE, entry, file.colorspace, member="PQ input colorspace"))
        .map(lambda _: pq_peak(unassociated(plane)[..., :3], plane[..., 3] > 0.0))
        .bind(lambda peak: peak.map(lambda value: entered(identity, entry, {SOURCE_PEAK.key: value})).default_value(Ok(False)))
    )


def encode_formation(call: Call[Named]) -> Outcome[Answer]:
    """Select encoding-only formation after tone curve."""

    def selected(scene: bpy.types.Scene, found: tuple[DisplayView, PyOpenColorIO.Processor]) -> Outcome[Answer]:
        target, _ = found

        def apply_scene() -> Outcome[bool]:
            applied = view_snapshot(target).apply(scene)
            return applied.outcome.map(lambda _: bool(applied.written))

        return reformed(call.identity, scene, lambda _view: target, apply_scene).map(lambda changed: Done() if changed else Unchanged(reason=f"Formation encodes through {target.view}"))

    return context_member(call.context, bpy.types.Scene).bind(lambda scene: encoding(call.identity, scene, PyOpenColorIO.GetCurrentConfig()).bind(partial(selected, scene)))


# --- [COMPOSITION] ----------------------------------------------------------------------


def composed_formation() -> CompositorEffect[Formation]:
    """Binds display following to the entry selector of the same effect."""
    effect = CompositorEffect(
        Formation,
        mix=Mix.REPLACE,
        pointwise=True,
        synonyms=("display", "formation", "view transform", "agx", "aces", "filmic", "srgb", "p3", "hdr", "ocio", "output"),
        source=lambda scene: Formation(display_view=viewed(scene)),
        holds=Holds(scene=unformed),
    )
    return msgspec.structs.replace(effect, registers=(Operator(form=Named, run=encode_formation), DisplayFollowing(entries=effect.entries, on_match=store_followed)))


formation: Final = composed_formation()
peak_mapping: Final = CompositorEffect(
    PeakMapping,
    interface=Interface(inputs=(SOURCE_PEAK, TARGET_PEAK, DISPLAY_BLACK, KNEE_OFFSET)),
    mix=Mix.STRAIGHT,
    pointwise=True,
    synonyms=("peak mapping", "hdr", "pq", "nits", "bt2390", "eetf", "rolloff", "highlights", "clip"),
    main=TARGET_PEAK.key,
    usual=(100.0, 4000.0),
    registers=(READ.measuring(measure_peak, native=True),),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Formation", "current_view", "displayed_frame", "displays", "encoding", "formation", "formed_view", "peak_mapping", "reformed"]
