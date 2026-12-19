"""Compositor output discovery from view layer settings and existing nodes."""

from collections.abc import Mapping
from functools import cache, partial
import itertools
from types import MappingProxyType
from typing import Final

import bpy
from expression import Ok, option

from rasm.records.faults import accumulated, Fault, Outcome, Reason

from ...data.lifecycle.identity import Identity, Key
from ...data.rna.paths import RnaPath, Struct, struct_at, subclass
from ...nodes.addressing import owned
from ..layers.passes import CryptomatteKind, CYCLES_DENOISING_MOTION_PASSES, denoising_passes, PassFlags
from ..layers.recombination import Recombined
from .layers import Adjustment, LayerStack, NodeSource, RenderPass, StackLayer

EEVEE_PASS_NAMES: Final[Mapping[str, str]] = MappingProxyType({
    "use_pass_diffuse_direct": "Diffuse Direct",
    "use_pass_glossy_direct": "Glossy Direct",
    "use_pass_transmission_direct": "Transmission Direct",
    "use_pass_volume_direct": "Volume Direct",
    "use_pass_transparent": "Transparent",
})
WORKBENCH_PASS_FLAGS: Final = frozenset({"use_pass_combined", "use_pass_z", "use_pass_grease_pencil"})
EEVEE_EXCLUDED_FLAGS: Final = frozenset({
    "use_pass_uv",
    "use_pass_object_index",
    "use_pass_material_index",
    "use_pass_diffuse_indirect",
    "use_pass_glossy_indirect",
    "use_pass_transmission_indirect",
    "use_pass_subsurface_direct",
    "use_pass_subsurface_indirect",
    "use_pass_subsurface_color",
    "use_pass_bloom",
})
CYCLES_EXCLUDED_FLAGS: Final = frozenset({"use_pass_shadow"})
VIEW_LAYER_OUTPUTS: Final[Mapping[str, tuple[str, ...]]] = MappingProxyType({
    "use_pass_combined": ("Image", "Alpha"),
    "use_pass_z": ("Depth",),
    "use_pass_emit": ("Emission",),
    "use_pass_cryptomatte_accurate": (),
})


def enabled_outputs(node: bpy.types.Node) -> dict[str, str]:
    return {socket.name: socket.identifier for socket in node.outputs if socket.enabled}


def sources(identity: Identity, flags: PassFlags, scene: bpy.types.Scene, record: LayerStack, tree: bpy.types.NodeTree) -> Outcome[dict[Key, dict[str, str]]]:
    """Derives enabled outputs for `RenderPass`/`Recombined` layers from `ViewLayer` flags, AOVs, and lightgroups, and inspects `NodeSource` outputs directly on `owned(tree, identity)` with zero scratch `bpy.data.node_groups`."""
    live_nodes = owned(tree, identity)

    @cache
    def passes(name: str) -> Outcome[dict[str, str]]:
        return (
            option
            .of_optional(scene.view_layers.get(name))
            .to_result_with(partial(Fault.of, Reason.ABSENT, scene.view_layers, member=name))
            .map(lambda view_layer: derived_view_layer_outputs(scene, view_layer, flags))
        )

    def layer_outputs(layer: StackLayer) -> Outcome[tuple[tuple[Key, dict[str, str]], ...]]:
        live = live_nodes.get(layer.node)
        match layer.source:
            case RenderPass(layer=name) | Recombined(layer=name):
                outputs = enabled_outputs(live) if isinstance(live, bpy.types.CompositorNodeRLayers) and live.scene == scene and live.layer == name else {}
                return passes(name).map(lambda declared: ((layer.node, declared | outputs),))
            case NodeSource(node=identifier, output=output):
                return Ok(((layer.node, enabled_outputs(live)),)) if live is not None else subclass(bpy.types.Node, identifier).map(lambda kind: ((layer.node, template_outputs(kind, output)),))
            case Adjustment():
                return Ok(())

    return accumulated(map(layer_outputs, record.layers)).map(lambda layers: dict(itertools.chain.from_iterable(layers)))


def derived_view_layer_outputs(scene: bpy.types.Scene, view_layer: bpy.types.ViewLayer, flags: PassFlags) -> dict[str, str]:
    """Derives enabled Render Layers output names purely from `ViewLayer` pass flags, AOVs, lightgroups, and active engine without creating scratch datablocks."""
    engine = str(scene.render.engine)
    crypto_depth = (min(16, view_layer.pass_cryptomatte_depth) + 1) // 2
    crypto_names = {kind.flag.prop.identifier: kind.pass_name for kind in CryptomatteKind}

    def flag_active(owner: type[Struct], descriptor_owner: RnaPath, identifier: str) -> bool:
        scope = None if owner is bpy.types.ViewLayer else next(iter(descriptor_owner), None)
        match engine, scope:
            case "BLENDER_WORKBENCH", _:
                return scope is None and identifier in WORKBENCH_PASS_FLAGS
            case "BLENDER_EEVEE", None | "eevee":
                return identifier not in EEVEE_EXCLUDED_FLAGS
            case "CYCLES", None | "cycles":
                return identifier not in CYCLES_EXCLUDED_FLAGS
            case _, "eevee" | "cycles":
                return False
            case _:
                return True

    cycles_layer = struct_at(view_layer, ("cycles",)).to_optional() if engine == "CYCLES" else None
    cycles_scene = struct_at(scene, ("cycles",)).to_optional() if engine == "CYCLES" else None
    cycles_store = cycles_layer is not None and bool(getattr(cycles_layer, "denoising_store_passes", False))
    cycles_motion = cycles_store and bool(getattr(cycles_layer, "denoising_store_motion_passes", False)) and not (scene.render.use_motion_blur and view_layer.use_motion_blur)
    cycles_denoises = cycles_scene is not None and cycles_layer is not None and bool(getattr(cycles_scene, "use_denoising", False)) and bool(getattr(cycles_layer, "use_denoising", False))

    def pass_names(identifier: str, prop_name: str) -> tuple[str, ...]:
        match identifier, crypto_names.get(identifier):
            case _, str(prefix):
                return tuple(f"{prefix}{index:02d}" for index in range(crypto_depth))
            case "denoising_store_passes", _:
                return denoising_passes(engine)
            case "denoising_store_motion_passes", _:
                return CYCLES_DENOISING_MOTION_PASSES if cycles_motion else ()
            case _:
                name = EEVEE_PASS_NAMES.get(identifier, prop_name) if engine == "BLENDER_EEVEE" else prop_name
                return VIEW_LAYER_OUTPUTS.get(identifier, (name,))

    flag_outputs = tuple(
        name
        for owner, flag in flags.every
        if flag_active(owner, flag.owner, flag.prop.identifier)
        for held in flag.owner_of(view_layer).to_list()
        if flag.read(held) is True
        for name in pass_names(flag.prop.identifier, flag.prop.name)
    )
    eevee_denoising = denoising_passes("BLENDER_EEVEE") if engine == "BLENDER_EEVEE" and view_layer.eevee.denoising_store_passes else ()
    cycles_denoising = (
        *(("Noisy Image",) if cycles_denoises else ()),
        *(("Noisy Shadow Catcher",) if cycles_denoises and bool(getattr(cycles_layer, "use_pass_shadow_catcher", False)) else ()),
        *(denoising_passes("CYCLES", motion=cycles_motion) if cycles_store else ()),
    )
    aov_outputs = () if engine == "BLENDER_WORKBENCH" else tuple(aov.name for aov in view_layer.aovs if aov.is_valid and aov.name)
    lightgroup_outputs = () if engine == "BLENDER_WORKBENCH" else tuple(f"Combined_{group.name}" for group in view_layer.lightgroups if group.name)
    return {name: name for name in (*flag_outputs, *eevee_denoising, *cycles_denoising, *aov_outputs, *lightgroup_outputs)}


def template_outputs(kind: type[bpy.types.Node], requested_output: str) -> dict[str, str]:
    """Reads static `output_template(index)` sockets on a node class without allocating any datablock."""
    template_fn = getattr(kind, "output_template", None)
    indices = itertools.count()
    templates = iter(lambda: template_fn(next(indices)), None) if callable(template_fn) else ()
    return {template.name: template.identifier for template in templates if isinstance(template, bpy.types.NodeInternalSocketTemplate) and template.name} or {requested_output: requested_output}


__all__ = ["sources"]
