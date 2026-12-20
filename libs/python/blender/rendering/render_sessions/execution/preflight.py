"""Render preflight for Blender files, scene settings, and output paths."""

from functools import cache, cached_property, partial, reduce
from math import prod
from typing import Annotated, ClassVar

import bpy
from expression import Error, NOTHING, Ok, option, Some
from expression.extra.result import catch
import msgspec

from rasm.addons.commands.calls import Call
from rasm.addons.commands.dialogs import Popup
from rasm.addons.commands.operators import Empty, Operator
from rasm.addons.commands.placements import Placement
from rasm.addons.commands.results import Answer, Done
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions
from rasm.blend_files.storage.paths import absolute_path, external_paths
from rasm.datablocks.errors import HostReason
from rasm.datablocks.evaluation.depsgraph import evaluated_depsgraph
from rasm.datablocks.ids.references import embedded_tree
from rasm.datablocks.rna import conditions
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import rna_definition, rooted
from rasm.editors.layout.buttons import OperatorButton
from rasm.editors.layout.sections import Section
from rasm.nodes.trees.traversal import nested
from rasm.records.faults import accumulated, Fault, Outcome, paired, Reason
from rasm.render_jobs.outputs import NumberKey, Output, TextKey
from rasm.render_jobs.queues.inventory import Frames
from rasm.render_jobs.workers.processes import reaped, spawned
from rasm.render_outputs.formats.video import validate_hdr_video
from rasm.render_outputs.framing.regions import capacity, Framing, RenderRegion
from rasm.render_outputs.paths.templates import OutputPath, Pathed
from rasm.render_outputs.view_layers.selection import used
from rasm.render_sessions.errors import SessionReason

# --- [MODELS] ---------------------------------------------------------------------------


class Shader(bpy.types.PropertyGroup):
    """Shader node class to list material users of."""

    kind: Annotated[str, bpy.props.EnumProperty(name="Shader", description="Shader node class to find", items=lambda _owner, _context: shader_rows(shader_kinds()))]


# --- [SERVICES] -------------------------------------------------------------------------


class Preflight(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Audit operators and dispatch condition."""

    # --- [CONDITIONS]

    condition: ClassVar[conditions.AllOf] = (
        Pathed.unsaved
        & conditions.Count(
            collection=Descriptor(root=bpy.types.Scene, prop=bpy.types.Scene.bl_rna.properties["view_layers"]),
            where=Some(conditions.Setting(descriptor=Descriptor(root=bpy.types.ViewLayer, prop=bpy.types.ViewLayer.bl_rna.properties["use"]))),
        )
        & conditions.Job(kind="RENDER")
    )

    # --- [COMMANDS]

    @cached_property
    def operators(self) -> tuple[Operator[Empty] | Operator[Shader], ...]:
        """Audit operators in section order."""
        return (
            Operator.of(Empty, icon=Some("CHECKMARK"), options=frozenset())(self.audit_file),
            Operator.of(Empty, options=frozenset())(self.list_users),
            Operator.of(Shader, invoke=Some(Popup[Shader].search()), options=frozenset(), primary=Some("kind"))(self.list_shader_users),
            Operator.of(Empty, options=frozenset())(self.measure_view_layer),
            Operator.of(Empty, icon=Some("FILE_BLEND"), options=frozenset())(self.open_library),
        )

    @staticmethod
    def audit_file(call: Call[Empty]) -> Outcome[Answer]:
        """Report missing assets, empty slots and render settings incompatible with the current host."""
        scene_check = option.of_optional(call.context.scene).map(preflight_scene).default_value(Ok(None))
        return Ok(Done(skipped=paired(file_audit(), scene_check).swap().default_value(())))

    @staticmethod
    def list_users(call: Call[Empty]) -> Outcome[Answer]:
        """Reports the data-blocks using the active data-block."""
        return active_id(call.context).map(lambda block: Done(notes=tuple(("INFO", repr(user)) for user in bpy.data.user_map(subset=(block,))[block])))

    @staticmethod
    def list_shader_users(call: Call[Shader]) -> Outcome[Answer]:
        """Reports the materials using a shader node, groups included."""
        kind = call.properties.kind
        match getattr(bpy.types, kind, None):
            case type() as shader if issubclass(shader, bpy.types.ShaderNode) and shader is not bpy.types.ShaderNode:
                return Ok(
                    Done(
                        notes=tuple(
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
    def measure_view_layer(call: Call[Empty]) -> Outcome[Answer]:
        """Reports the evaluated instance geometry and loaded image memory of the view layer."""

        def counted(depsgraph: bpy.types.Depsgraph) -> Answer:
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
            return Done(notes=(*(("INFO", f"{name} {count:,}") for name, count in geometry), ("INFO", f"Images {len(images):,} ({sum(images) / 2**20:,.1f} MiB)")))

        return rooted(bpy.types.ViewLayer, call.context).bind(evaluated_depsgraph).map(counted)

    @staticmethod
    def open_library(call: Call[Empty]) -> Outcome[Answer]:
        """Opens the library of the active data-block in a new Blender process."""

        def opened(block: bpy.types.ID) -> Outcome[Answer]:
            match block if isinstance(block, bpy.types.Library) else block.library:
                case bpy.types.Library() as library:
                    return spawned((bpy.app.binary_path, str(absolute_path(library, library.filepath))), detached=True).map(partial(reaped, Done()))
                case None:
                    return Error(Fault.of(Reason.ABSENT, block, member="library"))

        return active_id(call.context).bind(opened)

    # --- [REGISTRATION]

    def acquisitions(self, _identity: Identity, /) -> Acquisitions:
        """Returns audit operators for registration."""
        return self.operators

    # --- [SECTIONS]

    @cached_property
    def section(self) -> Section:
        """Audit buttons and Find Missing Files."""
        return Section(key="preflight", rows=(*(OperatorButton(target=row) for row in self.operators), OperatorButton(target=Placement(bpy.ops.file.find_missing_files))))


# --- [OPERATIONS] -----------------------------------------------------------------------


def preflight_ocio() -> Outcome[None]:
    """Read the active OCIO configuration status."""
    colorspace = bpy.data.colorspace
    status = ((colorspace.is_failed_opencolorio_config, "OpenColorIO configuration failed to load"), (colorspace.is_missing_opencolorio_config, "OpenColorIO colorspace, display, or view missing"))
    config = colorspace.ocio_config_path or colorspace.ocio_config_source
    return accumulated(Error(Fault.of(SessionReason.INVALID_OCIO_CONFIG, config, member=message)) for failed, message in status if failed).map(lambda _: None)


def preflight_scene(scene: bpy.types.Scene, *, framing: Framing | None = None, require_lock_interface: bool = False) -> Outcome[None]:
    """Report color, video, compositor and interface constraints on the requested render."""
    has_effects = scene.render.use_compositing and any(entry.enable_for_render for entry in scene.compositor_effects)
    lock_check: Outcome[None] = (
        Error(Fault.of(Reason.UNMET, scene.render, member="use_lock_interface required when mutating SceneCompositorEffect during render"))
        if require_lock_interface and has_effects and not scene.render.use_lock_interface
        else Ok(None)
    )

    def canvas(formed: tuple[Framing, tuple[int, int]]) -> Outcome[None]:
        framed, pixels = formed
        size = framed.size if isinstance(framed.extent, RenderRegion) and not framed.extent.crop else pixels
        return capacity(scene, size) if scene.render.use_compositing else Ok(None)

    return accumulated((preflight_ocio(), validate_hdr_video(scene), (framing or Framing.of(scene.render)).rendered().bind(canvas), lock_check)).map(lambda _: None)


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
        *(Error(Fault.of(HostReason.REQUIRED, f"{{{field}}} in output template to name one file per {field}")) for field, missing in required if missing),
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

    paths = dict.fromkeys((entry.owner, entry.path) for entry in external_paths(caches=True))
    nodes = tuple(node for tree in (*(tree for block in bpy.data.all_ids for tree in embedded_tree(block).to_list()), *bpy.data.node_groups) for node in tree.nodes)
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

__all__ = ["Preflight", "file_audit", "preflight_ocio", "preflight_scene", "templated"]
