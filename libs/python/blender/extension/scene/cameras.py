"""Camera framing, render camera requirements, and the camera display and multi-view sections."""

from functools import partial
from itertools import accumulate, chain
from typing import Final

from bl_ui.properties_data_camera import CAMERA_PT_presets, DATA_PT_camera_display_composition_guides
from bl_ui.space_view3d import VIEW3D_MT_object_context_menu
import bpy
from bpy_extras.view3d_utils import location_3d_to_region_2d
from expression import NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import seq
from expression.extra.result import catch
from mathutils import Matrix, Vector
import numpy
from numpy.typing import NDArray

from rasm.records import accumulated, Fault, joined, Outcome, paired, Reason, typed

from ..commands.operators import PopupKind, PopupTarget
from ..data._lifecycle.identity import Identity
from ..data._lifecycle.reports import Refusal
from ..data._rna.conditions import Setting
from ..data._rna.descriptors import Descriptor, Value
from ..data._rna.paths import RnaPath, Struct
from ..data._rna.snapshots import Snapshot
from ..settings._attachments import Recovery
from ..ui._drawing.canvas import Rect
from ..ui._elements.menus import Append
from ..ui._layout.members import Member
from ..ui._layout.rows import Layout, Opens, Property
from ..ui._layout.sections import Section
from ..ui._screens.projection import viewport_camera

# --- [CONSTANTS] ------------------------------------------------------------------------

_SCENE_CAMERA: Final = Setting(descriptor=Descriptor(root=bpy.types.Scene, owner=("camera",), prop=bpy.types.Object.bl_rna.properties["type"]), accepted=("CAMERA",))
_MULTIVIEW: Final = Setting(descriptor=Descriptor(root=bpy.types.Scene, owner=("render",), prop=bpy.types.RenderSettings.bl_rna.properties["use_multiview"]))
_PRIORS: Final = "camera_prior"

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [FRAMING]


def render_views(render: bpy.types.RenderSettings) -> tuple[bpy.types.SceneRenderView, ...]:
    """Returns enabled native views in render order, stereo views alone in stereo mode, empty when multiview is off."""
    return tuple(view for view in (render.views if render.views_format == "MULTIVIEW" else render.stereo_views) if view.use) if render.use_multiview else ()


def view_cameras(scene: bpy.types.Scene, cameras: tuple[bpy.types.Object, ...]) -> Outcome[dict[tuple[bpy.types.Object, bpy.types.SceneRenderView], bpy.types.Object]]:
    """Returns native cameras keyed by supplied camera and active view, refreshing searched layers once, or their native update faults."""
    views = render_views(scene.render) if cameras else ()
    match views:
        case (_, *_) if scene.render.views_format == "MULTIVIEW":
            capacity = Descriptor.of(bpy.types.SceneRenderView, ("camera_suffix",), bpy.types.StringProperty).prop.length_max
            suffixes = tuple(view.camera_suffix for view in scene.render.views)
            requests = tuple(
                (camera, view, prefix.map(lambda prefix: (prefix + view.camera_suffix).encode()[: capacity - 1]))
                for camera in cameras
                for name in (camera.name,)
                for prefix in (option.of_optional(max((suffix for suffix in suffixes if name.endswith(suffix)), key=len, default=None)).map(name.removesuffix),)
                for view in views
            )
            wanted = frozenset(key for _, _, request in requests for key in request.to_list() if key)
            initial: tuple[bool, Outcome[dict[bytes, bpy.types.Object]]] = (not wanted, Ok({}))

            def searched(state: tuple[bool, Outcome[dict[bytes, bpy.types.Object]]], layer: bpy.types.ViewLayer | None) -> tuple[bool, Outcome[dict[bytes, bpy.types.Object]]]:
                match layer:
                    case None:
                        return True, state[1]
                    case _:

                        def matches(found: dict[bytes, bpy.types.Object]) -> dict[bytes, bpy.types.Object]:
                            return dict(reversed(tuple((key, item) for item in layer.objects if (key := item.name.encode()) in wanted and key not in found))) | found

                        result = catch(layer.update, exception=RuntimeError)().map_error(partial(Fault.of, Refusal.REFUSED, layer)).bind(lambda _: state[1].map(matches))
                        return result.map(wanted.issubset).default_value(value=True), result

            found = next(result for done, result in accumulate(chain(scene.view_layers if wanted else (), (None,)), searched, initial=initial) if done)
            return found.map(lambda matches: {(camera, view): request.map(lambda key: matches.get(key, camera)).default_value(camera) for camera, view, request in requests})
        case _:
            return Ok({(camera, view): camera for camera in cameras for view in views})


def render_cameras(scene: bpy.types.Scene) -> Outcome[tuple[bpy.types.Camera, ...]]:
    """Returns scene and frame-ordered marker camera data, their active view cameras included once each, or native layer update faults."""
    bases = tuple(dict.fromkeys(item for item in (scene.camera, *(marker.camera for marker in sorted(scene.timeline_markers, key=lambda marker: marker.frame))) if item is not None))
    return view_cameras(scene, bases).map(lambda views: tuple(dict.fromkeys(camera for item in (*bases, *views.values()) for camera in (item.data,) if isinstance(camera, bpy.types.Camera))))


def widened(camera: bpy.types.Camera, factor: float) -> Option[Snapshot]:
    """Returns a wider camera snapshot preserving field center and stereo convergence, `Nothing` for panoramic and custom cameras."""
    values: dict[RnaPath, Value]
    match camera.type:
        case "ORTHO":
            values = {("ortho_scale",): camera.ortho_scale * factor}
        case "PERSP":
            values = {("sensor_width",): camera.sensor_width * factor, **({("sensor_height",): camera.sensor_height * factor} if camera.sensor_fit == "VERTICAL" else {})}
        case _:
            return NOTHING
    return Some(Snapshot.of(bpy.types.Camera, {**values, ("shift_x",): camera.shift_x / factor, ("shift_y",): camera.shift_y / factor}))


def framed(item: bpy.types.Object, coordinates: NDArray[numpy.float32], depsgraph: bpy.types.Depsgraph) -> Outcome[None]:
    """Fits camera and clip planes to at least two finite world points, returning coordinate, native range, or host refusal faults."""
    matrix = item.matrix_world.copy()
    frame = matrix.normalized()
    clips = tuple(Descriptor.of(bpy.types.Camera, (name,), bpy.types.FloatProperty).prop for name in ("clip_start", "clip_end"))

    @catch(exception=RuntimeError)
    @catch(exception=ValueError)
    def applied() -> Matrix:
        item.matrix_world = matrix
        depsgraph.update()
        return item.evaluated_get(depsgraph).matrix_world.normalized().inverted()

    def clipped(camera: bpy.types.Camera, points: tuple[Vector, ...], scale: float, view: Matrix) -> Outcome[None]:
        depths = tuple(-(view @ point).z for point in points)
        span = min(depths), max(depths)
        ortho = Descriptor.of(bpy.types.Camera, ("ortho_scale",), bpy.types.FloatProperty).prop
        scaled = camera.type == "ORTHO"

        def wrote() -> None:
            camera.clip_start, camera.clip_end = (
                float(numpy.nextafter(numpy.float32(span[0]), numpy.float32(clips[0].hard_min))),
                float(numpy.nextafter(numpy.float32(span[1]), numpy.float32(clips[1].hard_max))),
            )
            match scaled:
                case True:
                    camera.ortho_scale = scale
                case False:
                    pass

        return paired(
            Ok(span).filter_with(
                lambda values: all(clip.hard_min <= value <= clip.hard_max for clip, value in zip(clips, values)),
                lambda values: Fault.of(Reason.OUTSIDE, f"{item!r} clipping", values, member="native camera clip ranges"),
            ),
            Ok(scale).filter_with(lambda value: not scaled or value <= ortho.hard_max, lambda value: Fault.of(Reason.OUTSIDE, f"{item!r} framing", value, member=ortho.name)),
        ).bind(lambda _: catch(wrote, exception=RuntimeError)().map_error(partial(Fault.of, Refusal.REFUSED, item)))

    def shifted(camera: bpy.types.Camera, points: tuple[Vector, ...], scale: float, view: Matrix) -> Outcome[None]:
        axis = numpy.asarray(view, numpy.float64)[2, :3]
        backward = numpy.asarray(frame)[:3, 2].astype(numpy.float64)
        clearance = float(numpy.nextafter(numpy.float32(clips[0].hard_min), numpy.float32(numpy.inf)))
        match max(0.0, clearance - min(-(view @ point).z for point in points)) / float(axis @ backward):
            case 0.0:
                pass
            case displacement:
                translated = numpy.asarray(matrix.translation, numpy.float64) + backward * displacement
                matrix.translation = Vector(
                    numpy.where(axis == 0.0, translated, numpy.nextafter(translated.astype(numpy.float32), numpy.copysign(numpy.float32(numpy.inf), axis).astype(numpy.float32))).tolist()
                )
        return applied().map_error(partial(Fault.of, Refusal.REFUSED, item)).bind(lambda evaluated: clipped(camera, points, scale, evaluated))

    def fitted(camera: bpy.types.Camera, points: NDArray[numpy.float32], fit: tuple[Vector, float]) -> Outcome[None]:
        location, scale = fit
        matrix.translation = location
        return (
            catch(matrix.normalized().inverted, exception=ValueError)()
            .map_error(partial(Fault.of, Refusal.REFUSED, item))
            .bind(lambda view: shifted(camera, tuple(Vector(point) for point in points), scale, view))
        )

    points = (
        catch(coordinates.reshape, exception=ValueError)(-1, 3)
        .map_error(partial(Fault.of, Reason.OUTSIDE, f"{item!r} framing", member="triples of world coordinates"))
        .filter_with(lambda points: len(points) > 1 and bool(numpy.isfinite(points).all()), lambda points: Fault.of(Reason.OUTSIDE, f"{item!r} framing", points, member="two or more finite points"))
    )
    return joined(
        lambda camera, points: (
            catch(item.camera_fit_coords, exception=RuntimeError)(depsgraph, points.ravel().tolist()).map_error(partial(Fault.of, Refusal.REFUSED, item)).bind(lambda fit: fitted(camera, points, fit))
        ),
        typed(bpy.types.Camera, f"{item!r}.data", item.data),
        points,
    )


def camera_frame(
    scene: bpy.types.Scene, region: bpy.types.Region, view: bpy.types.RegionView3D, bounds: Rect, /, *, space: bpy.types.SpaceView3D | None = None, depsgraph: bpy.types.Depsgraph | None = None
) -> Option[Rect]:
    """Returns the region pixels the scene camera's frame covers inside `bounds`, `Nothing` without a scene camera, for a corner behind the view, or for a frame outside the bounds."""
    camera = viewport_camera(scene, space) if space is not None else option.of_optional(scene.camera)

    def projected(item: bpy.types.Object) -> Option[Rect]:
        evaluated = item.evaluated_get(depsgraph) if depsgraph is not None else item
        match evaluated.data:
            case bpy.types.Camera() as lens:
                pose = evaluated.matrix_world.normalized()
                corners = tuple(location_3d_to_region_2d(region, view, pose @ corner) for corner in lens.view_frame(scene=scene))
                points = tuple(corner for corner in corners if corner is not None)
                if not points or len(points) != len(corners):
                    return NOTHING
                x, y = min(point.x for point in points), min(point.y for point in points)
                rect = Rect(x=x, y=y, width=max(point.x for point in points) - x, height=max(point.y for point in points) - y).intersection(bounds)
                return Some(rect).filter(lambda held: held.width > 0.0 and held.height > 0.0)
            case _:
                return NOTHING

    return camera.bind(projected)


# --- [REQUIREMENTS]


def camera_type(*accepted: str) -> Setting:
    """Returns condition on scene camera type."""
    return _on_camera(bpy.types.Camera.bl_rna.properties["type"], accepted=accepted)


def _on_camera(prop: bpy.types.Property, *, accepted: tuple[Value, ...]) -> Setting:
    return Setting(descriptor=Descriptor(root=bpy.types.Scene, owner=("camera", "data"), prop=prop), accepted=accepted)


def required(values: Snapshot, scene: bpy.types.Scene, identity: Identity) -> Outcome[None]:
    """Applies requirements to render cameras, recording earliest prior and final values."""
    recovery = Recovery.before_after(identity, _PRIORS)
    return render_cameras(scene).bind(lambda cameras: accumulated(recovery.recorded(camera, ((camera, values),), lambda ends: ends) for camera in cameras)).map(lambda _: None)


def released(identity: Identity) -> Outcome[None]:
    """Restores prior camera values unless later edits changed them."""
    return accumulated(map(Recovery.before_after(identity, _PRIORS).reverted, bpy.data.cameras)).map(lambda _: None)


# --- [DISPLAY]


def _camera(context: bpy.types.Context) -> Option[bpy.types.Camera]:
    return option.of_optional(context.scene).bind(lambda scene: option.of_optional(scene.camera)).bind(lambda item: option.of_optional(try_downcast(bpy.types.Camera, item.data)))


def _camera_row(member: str, switch: Option[str] = NOTHING, *, under: RnaPath = ()) -> Property:
    return Property(
        target=Member(root=bpy.types.Camera, path=(*under, member), reach=Some(_camera)), condition=switch.map(lambda name: _on_camera(bpy.types.Camera.bl_rna.properties[name], accepted=(True,)))
    )


def _guides(layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
    """Draws the scene camera's composition guides through the stock panel's drawing."""
    seq.iter(lambda camera: DATA_PT_camera_display_composition_guides.draw_panel(layout.column(), camera))(_camera(context).to_list())


# --- [COMPOSITION] ----------------------------------------------------------------------

_PASSEPARTOUT: Final = (_camera_row("show_passepartout"), _camera_row("passepartout_alpha", Some("show_passepartout")))
camera_menu: Final = Append(
    target=VIEW3D_MT_object_context_menu,
    rows=_PASSEPARTOUT,
    condition=Some(Setting(descriptor=Descriptor(root=bpy.types.RegionView3D, prop=bpy.types.RegionView3D.bl_rna.properties["view_perspective"]), accepted=("CAMERA",)) & _SCENE_CAMERA),
)
camera_display: Final = Section(
    key="camera_display",
    rows=(
        *map(_camera_row, ("lens", "lens_unit")),
        *_PASSEPARTOUT,
        _camera_row("show_safe_areas"),
        _camera_row("show_safe_center", Some("show_safe_areas")),
        Layout(rows=(_guides,), container=Some(lambda layout: layout.column(heading="Composition Guides"))),
        *map(_camera_row, ("show_name", "show_sensor", "show_limits", "show_mist")),
    ),
    header=(Opens(target=PopupTarget(CAMERA_PT_presets, PopupKind.PANEL)),),
    condition=Some(_SCENE_CAMERA),
)
camera_views: Final = Section(
    key="render_views",
    rows=(
        Property(target=Member(root=bpy.types.Scene, path=("render", "use_multiview"))),
        Property(target=Member(root=bpy.types.Scene, path=("render", "views_format")), condition=Some(_MULTIVIEW)),
        Layout(
            rows=tuple(_camera_row(prop.identifier, under=("stereo",)) for prop in bpy.types.CameraStereoData.bl_rna.properties if not prop.is_hidden),
            container=Some(lambda layout: layout.column(heading="Stereo")),
            condition=Some(_MULTIVIEW),
        ),
    ),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["camera_display", "camera_frame", "camera_menu", "camera_type", "camera_views", "framed", "released", "render_cameras", "render_views", "required", "view_cameras", "widened"]
