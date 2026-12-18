"""Darkroom metering: the scene meter written into the earliest Exposure entry, a meter region picked or dragged over the image, and viewport following through the inverse of the shown formation."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, nullcontext
from functools import partial
import math
from operator import delitem
from typing import Annotated, ClassVar, Final

from bl_ui.properties_render import RENDER_PT_color_management
import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec
import numpy
import PyOpenColorIO

from rasm.blender import render
from rasm.blender.commands import Answer, Button, Call, Chord, Done, Empty, Operator, Placement
from rasm.blender.data import Acquisitions, assigned, Declaration, Descriptor, FileHandlerHook, Handle, Identity, Job, Resource, root_in, rooted, SceneHandler, Setting, Timer
from rasm.blender.render import Enabled, entered, Latest, path_key, PreviewFeed, PreviewScene, queue, Rank, READ, value, valued, viewed
from rasm.blender.scene import camera_frame
from rasm.blender.settings import Attachment
from rasm.blender.ui import (
    AreaQuery,
    Canvas,
    Child,
    Drawing,
    DrawingPart,
    FrameRegion,
    HandlerRefresh,
    Located,
    Metrics,
    OperatorButton,
    Overlay,
    Panel,
    Picked,
    picking,
    Section,
    Signal,
    Store,
    Tool,
    Tools,
)
from rasm.imaging.analysis.metering import Meter
from rasm.imaging.color.luts import Lattice, Logarithmic
from rasm.imaging.color.processors import processor
from rasm.imaging.files.buffers import applied
from rasm.imaging.files.images import ImageFile
from rasm.imaging.geometry.frames import Quad, Region
from rasm.records import accumulated, combined, Fault, Outcome, Reason

from ..catalog import chain
from ..effects.grade.exposure import exposure, gain, STOPS
from ..render.sampling import Sampling

# --- [CONSTANTS] ------------------------------------------------------------------------

_VIEWPORTS: Final = AreaQuery(
    space=bpy.types.SpaceView3D,
    shows=Some(Setting(descriptor=Descriptor(root=bpy.types.SpaceView3D, owner=("shading",), prop=bpy.types.View3DShading.bl_rna.properties["type"]), accepted=("MATERIAL", "RENDERED"))),
)
_COMPOSITOR: Final = Descriptor(root=bpy.types.SpaceView3D, owner=("shading",), prop=bpy.types.View3DShading.bl_rna.properties["use_compositor"])
_COMPOSITED: Final = Setting(descriptor=_COMPOSITOR, accepted=("ALWAYS",)) | (
    Setting(descriptor=_COMPOSITOR, accepted=("CAMERA",))
    & Setting(descriptor=Descriptor(root=bpy.types.Context, owner=("region_data",), prop=bpy.types.RegionView3D.bl_rna.properties["view_perspective"]), accepted=("CAMERA",))
)

# --- [MODELS] ---------------------------------------------------------------------------


class Follow(bpy.types.PropertyGroup):
    """Viewport response speed, dead band, and agreement between readings."""

    speed: Annotated[float, bpy.props.FloatProperty(name="Speed", description="Share of remaining step per update", subtype="FACTOR", min=0.02, max=1.0, default=0.5)]
    band: Annotated[float, bpy.props.FloatProperty(name="Dead Band", description="Stops of gain change ignored", min=0.0, max=2.0, soft_max=1.0, step=1, precision=2, default=0.1)]
    tolerance: Annotated[float, bpy.props.FloatProperty(name="Tolerance", description="Stops between agreeing readings", min=0.0, max=2.0, soft_max=1.0, step=1, precision=2, default=0.1)]


class Metering(bpy.types.PropertyGroup):
    """One scene's meter shared by rendered-frame and viewport exposure."""

    low: Annotated[float, bpy.props.FloatProperty(name="Low", description="Percentile trimmed below", subtype="PERCENTAGE", min=0.0, max=100.0)]
    high: Annotated[float, bpy.props.FloatProperty(name="High", description="Percentile trimmed above", subtype="PERCENTAGE", min=0.0, max=100.0, default=100.0)]
    center: Annotated[float, bpy.props.FloatProperty(name="Center", description="Weight taken from samples outside the center", subtype="FACTOR", min=0.0, max=1.0)]
    use_region: Annotated[bool, bpy.props.BoolProperty(name="Region", description="Meter the region alone, the whole frame while off")]
    region: Annotated[
        bpy.types.bpy_prop_array,
        bpy.props.FloatVectorProperty(name="Bounds", description="Metered frame share from bottom left as left, bottom, right, and top", size=4, min=0.0, max=1.0, default=(0.0, 0.0, 1.0, 1.0)),
    ]
    bias: Annotated[float, bpy.props.FloatProperty(name="EV Bias", description="Stops added to each reading", min=-3.0, max=3.0, soft_min=-2.0, soft_max=2.0)]
    use_follow: Annotated[bool, bpy.props.BoolProperty(name="Follow Viewport", description="Step the chain gain toward viewport readings")]
    follow: Annotated[Follow, bpy.props.PointerProperty(type=Follow, name="Viewport Response")]

    @property
    def meter(self) -> Meter:
        """Meter of the trims, center weight, and region, the whole frame while the region is off."""
        return Meter(low=self.low, high=self.high, center_weight=self.center, region=Region.bounding(numpy.asarray(self.region, dtype=numpy.float64).reshape(2, 2)) if self.use_region else Region())


class _Following(msgspec.Struct, frozen=True, eq=False):
    """Inverse pipeline of the shown formation, `Nothing` until the composited lattice is sampled, and the scale dividing the Exposure gain out, with the enabled viewport meter, its bias, and agreement."""

    inverse: Option[PyOpenColorIO.CPUProcessor]
    compensation: float
    scene: Handle[bpy.types.Scene]
    meter: Meter
    bias: float
    tolerance: float
    config: PyOpenColorIO.Config


# --- [SERVICES] -------------------------------------------------------------------------

_INVERSES: Final = Resource[Latest[int, Sampling, PyOpenColorIO.CPUProcessor]](made=lambda _identity: nullcontext(Latest()))
_READINGS: Final = Resource[dict[Handle[bpy.types.Scene], tuple[object, float]]](made=lambda _identity: nullcontext({}), renewed=Some(lambda _readings: {}))
_SIGNAL: Final = Resource[Signal](made=lambda _identity: nullcontext(Signal()))


class AutoExposure(msgspec.Struct, frozen=True, kw_only=True):
    """Scene meter of the earliest Exposure entry's input frame, writing absolute stops into that entry, and the viewport following it through OCIO's inverse of a lattice sampled through the composited formation."""

    # --- [STATE]

    attachment: ClassVar[Attachment[Metering]] = Attachment(key="auto_exposure", form=Metering, owner=bpy.types.Scene)
    prerequisites: ClassVar[tuple[Declaration, ...]] = (attachment, _READINGS, _SIGNAL)

    # --- [EXPOSURE]

    @staticmethod
    def consumed(identity: Identity, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, file: ImageFile) -> Outcome[Option[str]]:
        """Writes the stops metered from the entry's input plus bias into the entry, naming the undo step from the command on a change."""

        def kept(metering: Metering) -> Outcome[Option[str]]:
            return (
                metering.meter
                .stops(PyOpenColorIO.GetCurrentConfig(), file.pixels)
                .bind(lambda measured: measured.map(lambda value: entered(identity, entry, {path_key(STOPS): value + metering.bias})).default_value(Ok(False)))
                .map(lambda changed: Some(bpy.path.display_name(meter_exposure.key)) if changed else NOTHING)
            )

        return AutoExposure.attachment.read(identity, scene).bind(kept)

    @staticmethod
    def stepped(identity: Identity, handle: Handle[bpy.types.Scene], token: object) -> Outcome[Option[str]]:
        """Moves the shown chain gain toward its current agreed target while viewport following remains enabled."""

        def nudged(scene: bpy.types.Scene, step: float) -> Outcome[Option[str]]:
            return (
                option
                .of_optional(next((entry for entry in exposure.entries(identity, scene) if entry.enable_for_preview), None))
                .map(
                    lambda held: (
                        render
                        .captured(identity, held)
                        .map(valued)
                        .bind(lambda values: value(values, float, STOPS))
                        .bind(lambda stops: entered(identity, held, {path_key(STOPS): stops + step}))
                        .map(lambda _: NOTHING)
                    )
                )
                .default_value(Ok(NOTHING))
            )

        def moved(scene: bpy.types.Scene, target: float, metering: Metering) -> Outcome[Option[str]]:
            follow = metering.follow
            return (
                gain(identity, scene, enabled=Enabled.PREVIEW).bind(lambda current: nudged(scene, follow.speed * (target - current)) if abs(target - current) > follow.band else Ok(NOTHING))
                if metering.use_follow
                else Ok(NOTHING)
            )

        match _READINGS[identity].get(handle):
            case (held, target) if held is token:
                return handle.resolve().bind(lambda scene: AutoExposure.attachment.read(identity, scene).bind(partial(moved, scene, target)))
            case _:
                return Ok(NOTHING)

    # --- [FORMATION]

    @staticmethod
    def viewport_entries(identity: Identity, scene: bpy.types.Scene) -> tuple[bpy.types.SceneCompositorEffect, ...]:
        """Returns preview-enabled pointwise entries other than Exposure, which a lattice samples as the composited viewport's formation."""
        return tuple(
            entry for entry in scene.compositor_effects if entry.enable_for_preview and chain.row(identity, entry).filter(lambda row: row.pointwise).filter(lambda row: row is not exposure).is_some()
        )

    @staticmethod
    def inverted(identity: Identity, request: Sampling, token: object) -> Outcome[None]:
        """Samples the requested formation, publishes its inverse while the request stays wanted, and refreshes viewport following."""
        config, lattice = PyOpenColorIO.GetCurrentConfig(), Lattice(shaper=Logarithmic())
        return (
            lattice
            .samples()
            .bind(partial(request.sampled, identity))
            .bind(lambda formed: processor(config, PyOpenColorIO.GroupTransform([lattice.transform(formed)], direction=PyOpenColorIO.TRANSFORM_DIR_INVERSE)))
            .bind(lambda built: _SIGNAL[identity].fired(changed=_INVERSES[identity].published(request.scene.uid, token, built.getDefaultCPUProcessor())))
        )

    @staticmethod
    def followed(identity: Identity, context: bpy.types.Context) -> Outcome[tuple[Located, ...]]:
        """Returns rendered viewports of the context's windows following exposure, native query order retained and each scene read once."""
        located = _VIEWPORTS.located(window for manager in root_in(bpy.types.WindowManager, context).to_list() for window in manager.windows)
        scenes = tuple(dict.fromkeys(at.window.scene for at in located))
        return (
            accumulated(AutoExposure.attachment.read(identity, scene).map(lambda settings: settings.use_follow) for scene in scenes)
            .map(lambda following: frozenset(scene for scene, on in zip(scenes, following) if on))
            .map(lambda following: tuple(at for at in located if at.window.scene in following))
        )

    @staticmethod
    def jobs(identity: Identity, context: bpy.types.Context) -> Outcome[tuple[queue.Job, ...]]:
        """Returns lattice sampling per followed window scene whose formation inverse is absent."""
        held, config = _INVERSES[identity], PyOpenColorIO.GetCurrentConfig()

        def queued(request: Sampling) -> tuple[queue.Job, ...]:
            _, token, value = held.wanting(request.scene.uid, request, same=lambda prior, wanted: prior == wanted and wanted.cached)
            return () if value.is_some() else (queue.Job(place=request.scene.uid, key=token, rank=Rank.SHOWN, run=partial(AutoExposure.inverted, identity, request, token)),)

        def wanted(located: tuple[Located, ...]) -> Outcome[tuple[queue.Job, ...]]:
            def composited(at: Located) -> bool:
                with at.override:
                    return _COMPOSITED.holds(bpy.context)

            viewports = (msgspec.structs.replace(viewport, region=Some(region)) for viewport in located for region in viewport.area.regions if region.type == "WINDOW")
            sources = dict.fromkeys(at.window.scene for at in filter(composited, viewports))
            active = tuple((scene, entries) for scene in sources for entries in (AutoExposure.viewport_entries(identity, scene),) if entries)
            following, readings = frozenset(Handle.of(at.window.scene) for at in located), _READINGS[identity]
            seq.iter(partial(delitem, readings))(readings.keys() - following)
            sampled = frozenset(Handle.of(scene) for scene, _ in active)
            return (
                _SIGNAL[identity]
                .fired(changed=held.cleared(lambda request: request.scene not in sampled))
                .bind(
                    lambda _: accumulated(Sampling.of(config, scene, entries, Some(viewed(scene))).map(queued) for scene, entries in active).map(
                        lambda batches: tuple(job for jobs in batches for job in jobs)
                    )
                )
            )

        return AutoExposure.followed(identity, context).bind(wanted)

    # --- [VIEWPORT]

    @staticmethod
    def following(identity: Identity, _metrics: Metrics) -> Outcome[Option[_Following]]:
        """Returns enabled metering with the inverse pipeline used by this viewport."""
        config = PyOpenColorIO.GetCurrentConfig()

        def followed(scene: bpy.types.Scene, metering: Metering) -> Outcome[Option[_Following]]:
            view, composited = viewed(scene), _COMPOSITED.holds(bpy.context)
            entries = AutoExposure.viewport_entries(identity, scene) if composited else ()
            inverse = (
                Sampling.of(config, scene, entries, Some(view)).map(lambda request: _INVERSES[identity].value(scene.session_uid, request))
                if entries
                else view
                .processor(config)
                .bind(lambda built: processor(config, PyOpenColorIO.GroupTransform([built.createGroupTransform()], direction=PyOpenColorIO.TRANSFORM_DIR_INVERSE)))
                .map(lambda built: Some(built.getDefaultCPUProcessor()))
            )
            return combined(
                lambda inverse, compensation: Some(
                    _Following(inverse, compensation, scene=Handle.of(scene), meter=metering.meter, bias=metering.bias, tolerance=metering.follow.tolerance, config=config)
                ),
                inverse,
                gain(identity, scene, enabled=Enabled.PREVIEW).map(lambda stops: math.exp2(-stops)) if composited else Ok(1.0),
            )

        return (
            root_in(bpy.types.Scene, bpy.context)
            .map(lambda scene: AutoExposure.attachment.read(identity, scene).bind(lambda metering: followed(scene, metering) if metering.use_follow else Ok(NOTHING)))
            .default_value(Ok(NOTHING))
        )

    @staticmethod
    def reading(identity: Identity, state: _Following, canvas: Canvas) -> Option[float]:
        """Returns the stops metered ahead of the chain in the visible camera frame plus bias, through the composited formation's inverse with the Exposure gain divided out while the viewport composites and the view's inverse otherwise, `Nothing` outside a 3D View region."""
        reports = identity.telemetry
        match bpy.context.scene, canvas.region, bpy.context.region_data, canvas.space:
            case bpy.types.Scene() as scene, bpy.types.Region() as region, bpy.types.RegionView3D() as view, bpy.types.SpaceView3D() as space:
                rect = camera_frame(scene, region, view, canvas.extent, space=space, depsgraph=bpy.context.evaluated_depsgraph_get()) if view.view_perspective == "CAMERA" else Some(canvas.extent)
                return (
                    state.inverse
                    .bind(lambda inverse: rect.bind(reports.reported(canvas.read)).map(lambda plane: applied(inverse, plane) * numpy.array((*(state.compensation,) * 3, 1.0), numpy.float32)))
                    .bind(reports.reported(partial(state.meter.stops, state.config)))
                    .bind(lambda stops: stops)
                    .map(lambda value: value + state.bias)
                )
            case _:
                return NOTHING

    @staticmethod
    def metered(identity: Identity, step: Callable[[Handle[bpy.types.Scene], object], None], state: _Following, canvas: Canvas) -> None:
        """Holds each reading under a fresh token and defers the step toward a reading its prior agrees with, a missing reading dropping the prior."""
        readings = _READINGS[identity]
        match AutoExposure.reading(identity, state, canvas), readings.get(state.scene):
            case Some(value), (_, prior) if abs(value - prior) <= state.tolerance:
                readings[state.scene] = (token := object()), value
                step(state.scene, token)
            case Some(value), _:
                readings[state.scene] = object(), value
            case _:
                readings.pop(state.scene, None)

    # --- [REGISTRATION]

    @staticmethod
    def ticked(identity: Identity) -> Outcome[Option[float]]:
        """Redraws the viewports of followed window scenes each interval."""

        def redrawn(located: tuple[Located, ...]) -> Option[float]:
            seq.iter(lambda at: at.area.tag_redraw())(located)
            return Some(0.12)

        return AutoExposure.followed(identity, bpy.context).map(redrawn)

    @contextmanager
    def acquisitions(self, identity: Identity) -> Generator[Outcome[Acquisitions]]:
        """Holds the command, viewer read, lattice sampling, viewport following with its deferred step and redraw timer, and aligned handles over the meter region while it is on."""

        def read(context: bpy.types.Context) -> Outcome[Option[Quad]]:
            return (
                root_in(bpy.types.Scene, context)
                .map(lambda scene: self.attachment.read(identity, scene).map(lambda metering: Some(metering.meter.region).filter(lambda _: metering.use_region).map(Quad.of_region)))
                .default_value(Ok(NOTHING))
            )

        def write(context: bpy.types.Context, quad: Quad) -> Outcome[None]:
            return rooted(bpy.types.Scene, context).bind(lambda scene: _metered(identity, scene, Region.bounding(quad.samples)))

        def cleared() -> Outcome[None]:
            _READINGS[identity].clear()
            return Ok(None)

        def framed(scene: bpy.types.Scene) -> Outcome[None]:
            _READINGS[identity].pop(Handle.of(scene), None)
            return Ok(None)

        with (
            identity.scheduler.deferred(partial(self.stepped, identity)) as step,
            Latest.invalidating(identity, _INVERSES, lambda request, _scene: not request.cached, _SIGNAL[identity].fired) as lifecycle,
        ):
            yield Ok((
                *lifecycle,
                meter_exposure,
                READ,
                PreviewScene(),
                PreviewFeed(feed=self.jobs),
                Timer(body=partial(self.ticked, identity)),
                *(FileHandlerHook(handlers=event, body=lambda _: cleared()) for event in (bpy.app.handlers.undo_post, bpy.app.handlers.redo_post)),
                SceneHandler(handlers=bpy.app.handlers.frame_change_pre, body=framed),
                Overlay[_Following](
                    drawing=Drawing(
                        area=_VIEWPORTS,
                        part=DrawingPart(read=partial(self.following, identity), drawn=partial(self.metered, identity, step), draw_type="POST_VIEW"),
                        refreshes=(_SIGNAL[identity], HandlerRefresh(handlers=bpy.app.handlers.depsgraph_update_post, ids=(bpy.types.Scene,))),
                    ),
                    respect_overlays=False,
                ),
                FrameRegion(key="meter_region", read=read, write=write, bounds=Some(Region())),
            ))


# --- [OPERATIONS] -----------------------------------------------------------------------


@Operator.of(Empty, condition=Some(Job(kind="RENDER")), options=frozenset())
def meter_exposure(call: Call[Empty]) -> Outcome[Answer]:
    """Meter the Exposure entry input and write absolute stops."""
    return (
        rooted(bpy.types.Scene, call.context)
        .bind(
            lambda scene: (
                option
                .of_optional(next(exposure.entries(call.identity, scene), None))
                .to_result_with(partial(Fault.of, Reason.ABSENT, scene.compositor_effects, member=exposure.kind))
                .bind(lambda held: READ.entering(call.identity, scene, held, AutoExposure.consumed))
            )
        )
        .map(lambda _: Done(notes=(("INFO", "Metering exposure entry input"),)))
    )


def pick_meter_region(call: Call[Picked], region: Region) -> Outcome[Answer]:
    """Meter the next frame over the picked square."""
    return rooted(bpy.types.Scene, call.context).bind(lambda scene: _metered(call.identity, scene, region)).map(lambda _: Done(notes=(("INFO", "Metering picked region"),)))


def _metered(identity: Identity, scene: bpy.types.Scene, region: Region) -> Outcome[None]:
    """Writes a region into the scene meter with the region on."""
    return AutoExposure.attachment.read(identity, scene).bind(lambda metering: assigned(metering, {("use_region",): True, ("region",): (region.left, region.bottom, region.right, region.top)}))


# --- [COMPOSITION] ----------------------------------------------------------------------

_meter_pick: Final = picking("CROSSHAIR", Picked, pick_meter_region)
meter: Final = Section(
    key=AutoExposure.attachment.key,
    title=Some("Exposure Meter"),
    rows=(OperatorButton(target=_meter_pick), OperatorButton(target=meter_exposure)),
    store=Some(Store(attachment=AutoExposure.attachment)),
)
rows: Final = (
    AutoExposure(),
    Tools(
        space="IMAGE_EDITOR",
        mode=Some("VIEW"),
        tools=(Tool(key="meter", operator=_meter_pick, icon="ops.generic.select_box", bindings=((Chord(type=Button.SELECT), Placement(_meter_pick)),)),),
        separator=True,
    ),
    Panel(section=meter, at=Child(parent=RENDER_PT_color_management)),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["meter", "rows"]
