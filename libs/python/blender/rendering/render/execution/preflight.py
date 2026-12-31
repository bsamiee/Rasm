"""Render preflight for Blender files, scene settings, and output paths."""

from functools import cache, partial, reduce
from math import prod
from typing import Annotated, ClassVar, Final

import bpy
from expression import Error, Ok, option
from expression.extra.result import catch
import gpu
import msgspec

from rasm.addons.drawing.textures import ensure_gpu
from rasm.addons.layout.buttons import Button
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.panels import Panel
from rasm.blend_files.paths import absolute_path, missing_data
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.evaluation.depsgraph import evaluated_depsgraph
from rasm.datablocks.ids.references import node_trees
from rasm.datablocks.rna import conditions
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import bpy_type, context_member, rna_definition
from rasm.image_data.images import awaited_files
from rasm.nodes.trees.links import nested
from rasm.records.faults import accumulated, combined, Fault, Outcome, present, Reason
from rasm.render.compositor_effects import render_effects
from rasm.render.errors import RenderReason
from rasm.render.paths.templates import OutputPath, SAVED_FILE
from rasm.render.resolution.framing import Framing
from rasm.render.view_layers.selection import rendered_layers
from rasm.render_jobs.outputs import NumberKey, Output, TextKey
from rasm.render_jobs.queues.jobs import Frames
from rasm.render_jobs.workers.processes import spawn

# --- [VALUES] ---------------------------------------------------------------------------

INTERACTIVE_GPU_LIMIT: Final = 8192

HDR_CODECS: Final = frozenset({"H265", "AV1"})
HDR_DEPTHS: Final = frozenset({"10", "12"})

# --- [TYPES] ----------------------------------------------------------------------------


class ShaderChoice(bpy.types.PropertyGroup):
    """Shader node class to list material users of."""

    kind: Annotated[str, bpy.props.EnumProperty(name="Shader", description="Shader node class to find", items=lambda _owner, _context: shader_rows(shader_kinds()))]


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [AUDIT]


@Operator.of(icon="CHECKMARK", options=frozenset())
def audit_file(call: Call) -> Outcome[OperatorResult]:
    """Report missing assets, empty slots and render settings incompatible with the current host."""
    scene_check = option.of_optional(call.context.scene).map(preflight).default_value(Ok(None))
    return Ok(Finished(skipped=combined(file_audit(), scene_check).outcome.swap().default_value(())))


@Operator.of(options=frozenset())
def list_users(call: Call) -> Outcome[OperatorResult]:
    """Reports the data-blocks using the active data-block."""
    return active_id(call.context).map(lambda block: Finished(reports=tuple(("INFO", repr(user)) for user in bpy.data.user_map(subset=(block,))[block])))


@Operator.of(ShaderChoice, invoke=Popup[ShaderChoice].search(), options=frozenset(), primary="kind")
def list_shader_users(call: Call[ShaderChoice]) -> Outcome[OperatorResult]:
    """Reports the materials using a shader node, groups included."""

    def users(shader: type[bpy.types.ShaderNode]) -> Finished:
        found = (repr(material) for material in bpy.data.materials if (root := material.node_tree) is not None and any(isinstance(node, shader) for tree in nested((root,)) for node in tree.nodes))
        return Finished(reports=tuple(("INFO", material) for material in found))

    return bpy_type(bpy.types.ShaderNode, call.properties.kind).map(users)


@Operator.of(options=frozenset())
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


@Operator.of(icon="FILE_BLEND", options=frozenset())
def open_library(call: Call) -> Outcome[OperatorResult]:
    """Opens the library of the active data-block in a new Blender process."""

    def opened(block: bpy.types.ID) -> Outcome[OperatorResult]:
        return present(block, "library", block if isinstance(block, bpy.types.Library) else block.library).bind(
            lambda library: spawn((bpy.app.binary_path, str(absolute_path(library, library.filepath))), detached=True).map(lambda _: Finished())
        )

    return active_id(call.context).bind(opened)


def active_id(context: bpy.types.Context) -> Outcome[bpy.types.ID]:
    """Reads editor `context.id`, absent when unset."""
    absent = partial(Fault.of, Reason.ABSENT, "bpy.context", member="id")
    return catch(lambda: context.id, exception=AttributeError)().map_error(absent).bind(lambda value: option.of_optional(value).to_result_with(absent))


def file_audit() -> Outcome[None]:
    """Accumulates what the file refers to and lacks, empty material slots, group nodes with no group tree, and image texture nodes with no image."""

    def absent(owner: object, key: str) -> Outcome[None]:
        """Returns absent fault naming owner and key."""
        return Error(Fault.of(Reason.ABSENT, owner, member=key))

    nodes = tuple(node for tree in node_trees(bpy.data) for node in tree.nodes)
    return accumulated((
        *(Error((fault,)) for fault in missing_data(optional=awaited_files().__contains__)),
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


# --- [RENDER]


def preflight(scene: bpy.types.Scene, /, *, framing: Framing | None = None, interactive: bool = False) -> Outcome[None]:
    """Checks what would stop a render of a scene, or leave its picture wrong, before it starts.

    Args:
        scene: Scene to render.
        framing: Framing it will have, its own without one.
        interactive: Whether Blender's own Render commands start it, whose GPU compositor takes smaller pictures than one a script or an add-on starts.

    Returns:
        Nothing, or every fault of the color configuration, the movie format and the size.
    """

    def canvas(framed: Framing) -> Outcome[None]:
        return _canvas(scene, framed.size if interactive else framed.picture_size, interactive=interactive) if render_effects(scene) else Ok(None)

    return accumulated((preflight_ocio(), _movie(scene), (framing or Framing.of(scene.render)).rendered().bind(canvas))).map(lambda _: None)


def preflight_ocio() -> Outcome[None]:
    """Read the active OCIO configuration status."""
    colorspace = bpy.data.colorspace
    status = ((colorspace.is_failed_opencolorio_config, "OpenColorIO configuration failed to load"), (colorspace.is_missing_opencolorio_config, "OpenColorIO colorspace, display, or view missing"))
    config = colorspace.ocio_config_path or colorspace.ocio_config_source
    return accumulated(Error(Fault.of(RenderReason.INVALID_OCIO_CONFIG, config, member=message)) for failed, message in status if failed).map(lambda _: None)


def _movie(scene: bpy.types.Scene, /) -> Outcome[None]:
    """Checks that this machine can encode the movie a scene writes, and that an HDR one keeps its range."""
    render = scene.render
    settings, encoder = render.image_settings, render.ffmpeg
    if settings.media_type != "VIDEO" and not render.is_movie_format:
        return Ok(None)
    view = settings.view_settings if settings.color_management == "OVERRIDE" else scene.view_settings
    choices = ((encoder.codec, "codec", HDR_CODECS), (settings.color_depth, "color depth", HDR_DEPTHS)) if view.is_hdr else ()
    faults = (Error(Fault.of(RenderReason.UNSUPPORTED_FORMAT, value, member=f"HDR video requires {name} in {', '.join(sorted(allowed))}")) for value, name, allowed in choices if value not in allowed)
    hardware = encoder.encoder == "HARDWARE" and not encoder.hardware_encoder_available
    available = Error(Fault.of(RenderReason.UNSUPPORTED_FORMAT, encoder, member="hardware FFmpeg encoder unavailable on this host")) if hardware else Ok(None)
    return accumulated((available, *faults)).map(lambda _: None)


def _canvas(scene: bpy.types.Scene, size: tuple[int, int], /, *, interactive: bool) -> Outcome[None]:
    """Checks that the compositor device takes a picture of this size, one of Blender's own Render commands stopping at 8192 pixels on any GPU."""
    match scene.render.compositor_device:
        case "GPU":
            device = ensure_gpu().map(lambda _: gpu.capabilities.max_texture_size_get()).to_option().filter(lambda limit: limit > 0).default_value(INTERACTIVE_GPU_LIMIT)
            bound = min(device, INTERACTIVE_GPU_LIMIT) if interactive else device
        case _:
            bound = 32768
    return Ok(None) if max(size) <= bound else Error(Fault.of(Reason.OUTSIDE, "Compositor canvas", " x ".join(map(str, size)), member=f"at most {bound} pixels per side"))


def templated(path: OutputPath, scene: bpy.types.Scene, frames: Frames, *, layer: str | None) -> Outcome[None]:
    """Accumulates output path faults and missing layer, pass, or frame template fields."""
    layers = option.of_optional(layer).map(lambda layer: (layer,)).default_with(lambda: tuple(layer.name for layer in rendered_layers(scene)))
    keys = path.name.keys
    required = (
        (TextKey.LAYER, len(layers) > 1 and TextKey.LAYER not in keys),
        (TextKey.PASS, not keys & {TextKey.PASS, TextKey.OUTPUT}),
        (NumberKey.FRAME, len(frames.numbers) > 1 and NumberKey.FRAME not in keys),
    )
    return accumulated((
        *(path.file(name, output, frames.start) for name in layers for output in Output),
        *(Error(Fault.of(BlenderReason.REQUIRED, f"{{{field}}} in output template to name one file per {field}")) for field, missing in required if missing),
    )).map(lambda _: None)


# --- [COMPOSITION] ----------------------------------------------------------------------


class Preflight(msgspec.Struct, frozen=True, kw_only=True):
    """Panel of the audit operators, and what a scene needs before a queue of it can be sent."""

    condition: ClassVar[conditions.Condition] = (
        SAVED_FILE
        & conditions.Contains(
            collection=Descriptor(root=bpy.types.Scene, prop=bpy.types.Scene.bl_rna.properties["view_layers"]),
            where=conditions.Equals(descriptor=Descriptor(root=bpy.types.ViewLayer, prop=bpy.types.ViewLayer.bl_rna.properties["use"])),
        )
        & ~conditions.JobRunning(kind="RENDER")
    )
    panel: ClassVar[Panel] = Panel(
        key="preflight", items=(*map(Button, (audit_file, list_users, list_shader_users, measure_view_layer, open_library)), Button(OperatorCall(bpy.ops.file.find_missing_files))), default_closed=True
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Preflight", "file_audit", "preflight"]
