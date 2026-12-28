"""Render preflight for Blender files, scene settings, and output paths."""

from functools import cache, cached_property, partial, reduce
from math import prod
from typing import Annotated, ClassVar, Final

import bpy
from expression import Error, NOTHING, Ok, option, Some
from expression.extra.result import catch
import gpu
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.drawing.textures import ensure_gpu
from rasm.addons.layout.buttons import Button
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.panels import Panel
from rasm.addons.registration.declarations import Declarations
from rasm.blend_files.paths import absolute_path, external_files
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.evaluation.depsgraph import evaluated_depsgraph
from rasm.datablocks.ids.references import node_trees
from rasm.datablocks.rna import conditions
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import context_member, rna_definition
from rasm.nodes.trees.traversal import nested
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.render.errors import OutputReason
from rasm.render.paths.templates import OutputPath, Pathed
from rasm.render.resolution.regions import Framing
from rasm.render.session_errors import SessionReason
from rasm.render.view_layers.selection import used
from rasm.render_jobs.outputs import NumberKey, Output, TextKey
from rasm.render_jobs.queues.inventory import Frames
from rasm.render_jobs.workers.processes import reap, spawn

# --- [VALUES] ---------------------------------------------------------------------------

INTERACTIVE_GPU_LIMIT: Final = 8192
HDR_CODECS: Final = frozenset({"H265", "AV1"})
HDR_DEPTHS: Final = frozenset({"10", "12"})

# --- [TYPES] ----------------------------------------------------------------------------


class ShaderChoice(bpy.types.PropertyGroup):
    """Shader node class to list material users of."""

    kind: Annotated[str, bpy.props.EnumProperty(name="Shader", description="Shader node class to find", items=lambda _owner, _context: shader_rows(shader_kinds()))]


class Preflight(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Audit operators and dispatch condition."""

    condition: ClassVar[conditions.AllOf] = (
        Pathed.unsaved
        & conditions.Count(
            collection=Descriptor(root=bpy.types.Scene, prop=bpy.types.Scene.bl_rna.properties["view_layers"]),
            where=Some(conditions.Equals(descriptor=Descriptor(root=bpy.types.ViewLayer, prop=bpy.types.ViewLayer.bl_rna.properties["use"]))),
        )
        & ~conditions.JobRunning(kind="RENDER")
    )

    @cached_property
    def operators(self) -> tuple[Operator | Operator[ShaderChoice], ...]:
        """Audit operators in panel order."""
        return (
            Operator.of(icon="CHECKMARK", options=frozenset())(self.audit_file),
            Operator.of(options=frozenset())(self.list_users),
            Operator.of(ShaderChoice, invoke=Popup[ShaderChoice].search(), options=frozenset(), primary="kind")(self.list_shader_users),
            Operator.of(options=frozenset())(self.measure_view_layer),
            Operator.of(icon="FILE_BLEND", options=frozenset())(self.open_library),
        )

    @staticmethod
    def audit_file(call: Call) -> Outcome[OperatorResult]:
        """Report missing assets, empty slots and render settings incompatible with the current host."""
        scene_check = option.of_optional(call.context.scene).map(preflight).default_value(Ok(None))
        return Ok(Finished(skipped=combined(file_audit(), scene_check).outcome.swap().default_value(())))

    @staticmethod
    def list_users(call: Call) -> Outcome[OperatorResult]:
        """Reports the data-blocks using the active data-block."""
        return active_id(call.context).map(lambda block: Finished(reports=tuple(("INFO", repr(user)) for user in bpy.data.user_map(subset=(block,))[block])))

    @staticmethod
    def list_shader_users(call: Call[ShaderChoice]) -> Outcome[OperatorResult]:
        """Reports the materials using a shader node, groups included."""
        kind = call.properties.kind
        match getattr(bpy.types, kind, None):
            case type() as shader if issubclass(shader, bpy.types.ShaderNode) and shader is not bpy.types.ShaderNode:
                return Ok(
                    Finished(
                        reports=tuple(
                            ("INFO", repr(material))
                            for material in bpy.data.materials
                            for tree in option.of_optional(material.node_tree).to_list()
                            if any(isinstance(node, shader) for held in nested((tree,)) for node in held.nodes)
                        )
                    )
                )
            case _:
                return Error(Fault.of(Reason.ABSENT, "bpy.types", member=kind))

    @staticmethod
    def measure_view_layer(call: Call) -> Outcome[OperatorResult]:
        """Reports the evaluated instance geometry and loaded image memory of the view layer."""

        def counted(depsgraph: bpy.types.Depsgraph) -> OperatorResult:
            def measured(counts: tuple[int, int, int, int], instance: bpy.types.DepsgraphObjectInstance) -> tuple[int, int, int, int]:
                objects, vertices, faces, triangles = counts
                match instance.object:
                    case bpy.types.Object(data=bpy.types.Mesh() as mesh):
                        return objects + 1, vertices + len(mesh.vertices), faces + len(mesh.polygons), triangles + len(mesh.loop_triangles)
                    case bpy.types.Object():
                        return objects + 1, vertices, faces, triangles
                    case _:
                        return counts

            counts = reduce(measured, depsgraph.object_instances, (0, 0, 0, 0))
            images = tuple(prod(image.size) * image.channels * (4 if image.is_float else 1) for block in depsgraph.ids if isinstance(image := block.original, bpy.types.Image))
            geometry = zip(("Objects", "Vertices", "Faces", "Triangles"), counts, strict=True)
            return Finished(reports=(*(("INFO", f"{name} {count:,}") for name, count in geometry), ("INFO", f"Images {len(images):,} ({sum(images) / 2**20:,.1f} MiB)")))

        return context_member(call.context, bpy.types.ViewLayer).bind(evaluated_depsgraph).map(counted)

    @staticmethod
    def open_library(call: Call) -> Outcome[OperatorResult]:
        """Opens the library of the active data-block in a new Blender process."""

        def opened(block: bpy.types.ID) -> Outcome[OperatorResult]:
            match block if isinstance(block, bpy.types.Library) else block.library:
                case bpy.types.Library() as library:
                    return spawn((bpy.app.binary_path, str(absolute_path(library, library.filepath))), detached=True).map(partial(reap, Finished()))
                case None:
                    return Error(Fault.of(Reason.ABSENT, block, member="library"))

        return active_id(call.context).bind(opened)

    def declarations(self, _addon: Addon, /) -> Declarations:
        """Returns audit operators for registration."""
        return self.operators

    @cached_property
    def panel(self) -> Panel:
        """Audit buttons and Find Missing Files."""
        return Panel(key="preflight", items=(*(Button(row) for row in self.operators), Button(OperatorCall(bpy.ops.file.find_missing_files))), default_closed=True)


# --- [OPERATIONS] -----------------------------------------------------------------------


def preflight_ocio() -> Outcome[None]:
    """Read the active OCIO configuration status."""
    colorspace = bpy.data.colorspace
    status = ((colorspace.is_failed_opencolorio_config, "OpenColorIO configuration failed to load"), (colorspace.is_missing_opencolorio_config, "OpenColorIO colorspace, display, or view missing"))
    config = colorspace.ocio_config_path or colorspace.ocio_config_source
    return accumulated(Error(Fault.of(SessionReason.INVALID_OCIO_CONFIG, config, member=message)) for failed, message in status if failed).map(lambda _: None)


def _movie(scene: bpy.types.Scene, /) -> Outcome[None]:
    """Checks that this machine can encode the movie a scene writes, and that an HDR one keeps its range."""
    render = scene.render
    settings, encoder = render.image_settings, render.ffmpeg
    view = settings.view_settings if settings.color_management == "OVERRIDE" else scene.view_settings
    match settings.media_type == "VIDEO" or render.is_movie_format, encoder.encoder, view.is_hdr:
        case False, _, _:
            return Ok(None)
        case True, "HARDWARE", _ if not encoder.hardware_encoder_available:
            return Error(Fault.of(OutputReason.UNSUPPORTED_FORMAT, encoder, member="hardware FFmpeg encoder unavailable on this host"))
        case True, _, True if encoder.codec not in HDR_CODECS:
            return Error(Fault.of(OutputReason.UNSUPPORTED_FORMAT, encoder.codec, member=f"HDR video requires codec in {', '.join(sorted(HDR_CODECS))}"))
        case True, _, True if settings.color_depth not in HDR_DEPTHS:
            return Error(Fault.of(OutputReason.UNSUPPORTED_FORMAT, settings.color_depth, member=f"HDR video requires color depth in {', '.join(sorted(HDR_DEPTHS))}"))
        case _:
            return Ok(None)


def _canvas(scene: bpy.types.Scene, size: tuple[int, int], /, *, interactive: bool) -> Outcome[None]:
    """Checks that the compositor device takes a picture of this size, a render started in the interface stopping at 8192 pixels on any GPU."""
    match scene.render.compositor_device:
        case "GPU":
            device = ensure_gpu().map(lambda _: gpu.capabilities.max_texture_size_get()).to_option().filter(lambda limit: limit > 0).default_value(INTERACTIVE_GPU_LIMIT)
            bound = min(device, INTERACTIVE_GPU_LIMIT) if interactive else device
        case _:
            bound = 32768
    return Ok(None) if max(size) <= bound else Error(Fault.of(Reason.OUTSIDE, "Compositor canvas", " x ".join(map(str, size)), member=f"at most {bound} pixels per side"))


def preflight(scene: bpy.types.Scene, /, *, framing: Framing | None = None, interactive: bool = False, require_lock_interface: bool = False) -> Outcome[None]:
    """Checks what would stop a render of a scene, or leave its picture wrong, before it starts.

    Args:
        scene: Scene to render.
        framing: Framing it will have, its own without one.
        interactive: Whether the render starts in Blender's interface, where the GPU takes smaller pictures.
        require_lock_interface: Whether handlers change its effects while it renders, for which the interface has to be locked.

    Returns:
        Nothing, or every fault of the color configuration, the movie format, the size and the interface.
    """
    has_effects = scene.render.use_compositing and any(entry.enable_for_render for entry in scene.compositor_effects)
    lock_check: Outcome[None] = (
        Error(Fault.of(Reason.UNMET, scene.render, member="use_lock_interface required when mutating SceneCompositorEffect during render"))
        if require_lock_interface and has_effects and not scene.render.use_lock_interface
        else Ok(None)
    )

    def canvas(framed: Framing) -> Outcome[None]:
        return _canvas(scene, framed.size if interactive else framed.picture_size, interactive=interactive) if scene.render.use_compositing else Ok(None)

    return accumulated((preflight_ocio(), _movie(scene), (framing or Framing.of(scene.render)).rendered().bind(canvas), lock_check)).map(lambda _: None)


def templated(path: OutputPath, scene: bpy.types.Scene, frames: Frames, *, layer: str | None) -> Outcome[None]:
    """Accumulates output path faults and missing layer, pass, or frame template fields."""
    layers = option.of_optional(layer).map(lambda layer: (layer,)).default_with(lambda: tuple(layer.name for layer in used(scene)))
    keys = path.name.keys
    required = (
        (TextKey.LAYER, len(layers) > 1 and TextKey.LAYER not in keys),
        (TextKey.PASS, not keys & {TextKey.PASS, TextKey.OUTPUT}),
        (NumberKey.FRAME, len(frames.numbers) > 1 and NumberKey.FRAME not in keys),
    )
    return accumulated((
        *(path.literal(name, output, NOTHING, frames.start) for name in layers for output in Output),
        *(Error(Fault.of(BlenderReason.REQUIRED, f"{{{field}}} in output template to name one file per {field}")) for field, missing in required if missing),
    )).map(lambda _: None)


def active_id(context: bpy.types.Context) -> Outcome[bpy.types.ID]:
    """Reads editor `context.id`, absent when unset."""
    absent = partial(Fault.of, Reason.ABSENT, "bpy.context", member="id")
    return catch(lambda: context.id, exception=AttributeError)().map_error(absent).bind(lambda value: option.of_optional(value).to_result_with(absent))


def file_audit() -> Outcome[None]:
    """Accumulates missing files, empty material slots, group nodes with no group tree, and image texture nodes with no image."""

    def absent(owner: object, key: str) -> Outcome[None]:
        """Returns absent fault naming owner and key."""
        return Error(Fault.of(Reason.ABSENT, owner, member=key))

    paths = dict.fromkeys((entry.owner, entry.path) for entry in external_files(caches=True))
    nodes = tuple(node for tree in node_trees(bpy.data) for node in tree.nodes)
    return accumulated((
        *(absent(owner, str(path)) for owner, path in paths if not path.exists()),
        *(absent(item, str(index)) for item in bpy.data.objects for index, slot in enumerate(item.material_slots) if slot.material is None),
        *(
            absent(node, "node_tree")
            for node in nodes
            if isinstance(node, bpy.types.ShaderNodeGroup | bpy.types.CompositorNodeGroup | bpy.types.GeometryNodeGroup | bpy.types.TextureNodeGroup | bpy.types.NodeCustomGroup)
            and node.node_tree is None
        ),
        *(absent(node, "image") for node in nodes if isinstance(node, bpy.types.ShaderNodeTexImage | bpy.types.ShaderNodeTexEnvironment) and node.image is None),
    )).map(lambda _: None)


def shader_kinds() -> tuple[type[bpy.types.ShaderNode], ...]:
    """Returns every registered `ShaderNode` subclass in `bpy.types`."""
    return tuple(kind for kind in map(partial(getattr, bpy.types), dir(bpy.types)) if isinstance(kind, type) and issubclass(kind, bpy.types.ShaderNode) and kind is not bpy.types.ShaderNode)


@cache
def shader_rows(kinds: tuple[type[bpy.types.ShaderNode], ...]) -> tuple[tuple[str, str, str], ...]:
    """Returns enum rows of shader classes, cached so the host's dynamic enum reads keep their strings."""
    return tuple((kind.__name__, rna.name, rna.description) for kind in kinds for rna in (rna_definition(kind),))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Preflight", "preflight"]
