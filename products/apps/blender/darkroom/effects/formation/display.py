"""Display formation: the thin Formation effect forming scene-linear color through Blender 5.4 Convert to Display, display helpers delegating to `rasm.blender.render.color.spaces`, and BT.2390 peak mapping."""

from collections.abc import Callable, Iterator
from functools import partial
from typing import Final, override

import bpy
from expression import Ok, Option, option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.blender.commands.operators import Answer, Call, Done, Operator, Unchanged
from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender.data.rna.paths import rooted
from rasm.blender.data.rna.snapshots import assigned, Snapshot
from rasm.blender.nodes.interface import Interface, Socket
from rasm.blender.nodes.terms import Expr
from rasm.blender.render.color import spaces
from rasm.blender.render.color.spaces import DISPLAY_NODE, DisplayFollowing, HdrWindow, NO_LOOK, viewed
from rasm.blender.render.compositor.color_ops import convert_to_display, eetf
from rasm.blender.render.compositor.effects import CompositorEffect, CompositorRecord, EffectScale, Mix
from rasm.blender.render.compositor.entries import Named
from rasm.blender.render.compositor.holds import Holds
from rasm.blender.render.compositor.inputs import entered, GraphInputs
from rasm.blender.render.compositor.viewers import READ
from rasm.imaging.analysis.metering import Samples
from rasm.imaging.color.processors import converted, DisplayView
from rasm.imaging.files.images import ImageFile
from rasm.records.faults import combined, Fault, Outcome, Reason

# --- [CONSTANTS] ------------------------------------------------------------------------

SOURCE_PEAK: Final = Socket(key="source_peak", kind=bpy.types.NodeSocketFloat, description="Brightest frame luminance", min_value=0.0, max_value=10000.0, default_value=10000.0)
TARGET_PEAK: Final = Socket(key="target_peak", kind=bpy.types.NodeSocketFloat, description="Display peak luminance", min_value=0.0, max_value=10000.0, default_value=1000.0)
DISPLAY_BLACK: Final = Socket(key="display_black", kind=bpy.types.NodeSocketFloatFactor, description="Share of fitted peak luminance, inverse of display contrast ratio")
KNEE_OFFSET: Final = Socket(key="knee_offset", kind=bpy.types.NodeSocketFloat, description="Offset from fitted peak down to knee, 0.5 in BT.2390", min_value=0.5, max_value=2.0, default_value=0.5)

# --- [MODELS] ---------------------------------------------------------------------------


class Formation(CompositorRecord, frozen=True, kw_only=True):
    """Scene-linear color formed through a display view via Blender 5.4 Convert to Display and ShaderNodeGamma."""

    display_view: DisplayView

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Builds Blender 5.4 Convert to Display keyed `display` with exposure ahead and ShaderNodeGamma after."""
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
    display = viewed(scene).display
    return (
        DisplayView
        .data(PyOpenColorIO.GetCurrentConfig(), display)
        .to_result_with(partial(Fault.of, Reason.ABSENT, display, member="data view"))
        .map(
            lambda view: Snapshot.of(
                bpy.types.Scene,
                {
                    ("view_settings", "view_transform"): view.view,
                    ("view_settings", "look"): NO_LOOK,
                    ("view_settings", "exposure"): 0.0,
                    ("view_settings", "gamma"): 1.0,
                    ("view_settings", "use_white_balance"): False,
                    ("view_settings", "use_curve_mapping"): False,
                },
            )
        )
    )


def formation_entries(identity: Identity, scene: bpy.types.Scene) -> Iterator[bpy.types.SceneCompositorEffect]:
    """Yields the scene's owned formation entries in stack order."""
    return formation.entries(identity, scene)


def store_followed(identity: Identity, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, _node: bpy.types.CompositorNodeConvertToDisplay, view: DisplayView) -> Outcome[bool]:
    """Stores the matched display view on `entry`, preserving its exposure and gamma."""
    return formation.revised(
        identity, scene, entry, lambda record: Ok(msgspec.structs.replace(record, display_view=msgspec.structs.replace(view, exposure=record.display_view.exposure, gamma=record.display_view.gamma)))
    )


def displays(identity: Identity, scene: bpy.types.Scene) -> tuple[tuple[bpy.types.SceneCompositorEffect, bpy.types.CompositorNodeConvertToDisplay], ...]:
    """Returns the scene's formation entries in stack order, each with the Convert to Display node its group owns."""
    return spaces.displays(identity, scene, entries=formation.entries(identity, scene))


def formed_view(identity: Identity, scene: bpy.types.Scene) -> Outcome[Option[DisplayView]]:
    """Returns the earliest formation entry's view, Nothing without one."""
    return formation.current(identity, scene).map(lambda found: found.map(lambda record: record.display_view))


def current_view(identity: Identity, scene: bpy.types.Scene) -> Outcome[DisplayView]:
    """Returns the earliest formation entry's view, else the scene's."""
    return spaces.current_view(identity, scene, reader=formed_view)


def displayed_frame(identity: Identity, scene: bpy.types.Scene, plane: NDArray[numpy.float32], source: str, config: PyOpenColorIO.Config) -> Outcome[ImageFile]:
    """Returns display values of a written frame: a formation entry's frame tagged with its view's colorspace, else formed through the scene view."""

    def tagged(view: DisplayView) -> Outcome[ImageFile]:
        return combined(
            lambda pixels, colorspace: ImageFile(pixels=pixels, colorspace=colorspace.getName()),
            converted(config, PyOpenColorIO.ColorSpaceTransform(src=source, dst=PyOpenColorIO.ROLE_SCENE_LINEAR), plane),
            view.colorspace(config).to_result_with(partial(Fault.of, Reason.ABSENT, config, member=f"{view.display}/{view.view}")),
        )

    return formed_view(identity, scene).bind(lambda held: held.map(tagged).default_with(lambda: viewed(scene).image(config, plane, source)))


def encoding(identity: Identity, scene: bpy.types.Scene, config: PyOpenColorIO.Config) -> Outcome[tuple[DisplayView, PyOpenColorIO.Processor]]:
    """Returns the encoding view of the current view's display with its processor."""

    def found(view: DisplayView) -> Outcome[tuple[DisplayView, PyOpenColorIO.Processor]]:
        return DisplayView.for_encoding(config, view.display).bind(lambda held: held.to_result_with(partial(Fault.of, Reason.ABSENT, view.display, member="encoding view")))

    return current_view(identity, scene).bind(found)


def reformed(identity: Identity, scene: bpy.types.Scene, change: Callable[[DisplayView], DisplayView], unformed_write: Callable[[], Outcome[bool]]) -> Outcome[bool]:
    """Writes a changed view into the earliest formation entry, else the scene view settings, answering whether either changed."""
    return (
        option
        .of_optional(next(formation.entries(identity, scene), None))
        .map(lambda entry: formation.revised(identity, scene, entry, lambda record: Ok(msgspec.structs.replace(record, display_view=change(record.display_view)))))
        .default_with(unformed_write)
    )


# --- [COMMANDS]


def measure_peak(identity: Identity, _scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, file: ImageFile) -> Outcome[bool]:
    """Measure source peak from stage input."""
    return (
        Samples
        .of(PyOpenColorIO.GetCurrentConfig(), file.pixels)
        .map(Samples.peak)
        .bind(lambda peak: peak.map(lambda value: entered(identity, entry, {SOURCE_PEAK.key: value})).default_value(Ok(False)))
    )


def encode_formation(call: Call[Named]) -> Outcome[Answer]:
    """Select encoding-only formation after tone curve."""

    def selected(scene: bpy.types.Scene, target: DisplayView) -> Outcome[Answer]:
        return reformed(
            call.identity, scene, lambda _view: target, lambda: assigned(scene, {("view_settings", "view_transform"): target.view, ("view_settings", "look"): NO_LOOK}).map(lambda _: True)
        ).map(lambda changed: Done() if changed else Unchanged(reason=f"Formation encodes through {target.view}"))

    return rooted(bpy.types.Scene, call.context).bind(lambda scene: encoding(call.identity, scene, PyOpenColorIO.GetCurrentConfig()).bind(lambda found: selected(scene, found[0])))


# --- [COMPOSITION] ----------------------------------------------------------------------

formation: Final = CompositorEffect(
    Formation,
    mix=Mix.REPLACE,
    pointwise=True,
    scale=EffectScale.BROAD,
    synonyms=("display", "formation", "view transform", "agx", "aces", "filmic", "srgb", "p3", "hdr", "ocio", "output"),
    source=lambda scene: Formation(display_view=viewed(scene)),
    holds=Holds(scene=unformed),
    registers=(Operator(form=Named, run=encode_formation), DisplayFollowing(entries=formation_entries, on_match=store_followed)),
)
peak_mapping: Final = CompositorEffect(
    PeakMapping,
    interface=Interface(inputs=(SOURCE_PEAK, TARGET_PEAK, DISPLAY_BLACK, KNEE_OFFSET)),
    pointwise=True,
    scale=EffectScale.BROAD,
    synonyms=("peak mapping", "hdr", "pq", "nits", "bt2390", "eetf", "rolloff", "highlights", "clip"),
    main=TARGET_PEAK.key,
    usual=(100.0, 4000.0),
    registers=(READ.measuring(measure_peak, condition=Some(HdrWindow(absolute=True))),),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Formation", "PeakMapping", "current_view", "displayed_frame", "displays", "encoding", "formation", "formed_view", "peak_mapping", "reformed"]
