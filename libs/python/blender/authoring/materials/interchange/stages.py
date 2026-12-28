"""Carry materials between USD stages and editable Blender nodes while Blender's own operators read or write the stage."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from contextvars import ContextVar
from functools import cache, partial
from importlib import import_module
from posixpath import join
from typing import Final, Literal, override, Protocol

import bpy
from expression import Error, Ok
from expression.collections import seq
from MaterialX.PyMaterialXCore import createDocument, Document, Input, Node, NodeDef, NodeGraph, PortElement, SURFACE_SHADER_TYPE_STRING, ValueElement
import msgspec

from rasm.addons.addon import Addon
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.rna.values import length_scale
from rasm.datablocks.rna.writes import write
from rasm.image_data.settings import ImageSettings
from rasm.materials.interchange.materials import image_file, install_material, material_document, material_plan, MaterialPlan, THICKNESS
from rasm.materials.interchange.meshes import bound_meshes, CANDELA, mesh_charts
from rasm.materials.interchange.preview import author_preview
from rasm.materials.interchange.trees import float_values, live_tree, LiveTree
from rasm.materials.interchange.values import Frame, interchange_space, Receiver, Scene, SPACES
from rasm.materials.surfaces.fields import REFERENCE_WHITE
from rasm.nodes.settings.images import FileImage
from rasm.nodes.trees.editing import tree_of
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.textures.errors import MaterialXError, TextureReason
from rasm.textures.materialx.documents import data_library, read_document
from rasm.textures.materialx.networks import Feed, Network, Stated

ar, geom, gf, sdf, shade, usd, mtlx = map(import_module, ("pxr.Ar", "pxr.UsdGeom", "pxr.Gf", "pxr.Sdf", "pxr.UsdShade", "pxr.Usd", "pxr.UsdMtlx"))

# --- [VALUES] ---------------------------------------------------------------------------

_CONTEXT: Final = "mtlx"
_RECORD: Final = "blender"
_LOSSES: Final = "blenderLosses"
_TARGETS: Final[Mapping[str, Literal["CYCLES", "EEVEE"]]] = {"CYCLES": "CYCLES", "BLENDER_EEVEE": "EEVEE"}
_TYPES: Final = {
    "float": sdf.ValueTypeNames.Float,
    "integer": sdf.ValueTypeNames.Int,
    "boolean": sdf.ValueTypeNames.Bool,
    "string": sdf.ValueTypeNames.String,
    "filename": sdf.ValueTypeNames.Asset,
    "color3": sdf.ValueTypeNames.Color3f,
    "color4": sdf.ValueTypeNames.Color4f,
    "vector2": sdf.ValueTypeNames.Float2,
    "vector3": sdf.ValueTypeNames.Float3,
    "vector4": sdf.ValueTypeNames.Float4,
}
"""USD type of each MaterialX one, a token standing for any that shades."""
_TEXTURES: Final[ContextVar[Callable[[str], tuple[str, bool]]]] = ContextVar("materialx_texture_import")

# --- [TYPES] ----------------------------------------------------------------------------


class HookContext(Protocol):
    """What Blender gives a hook, images while it writes or reads one material and the rest after all of them."""

    def export_texture(self, image: bpy.types.Image, /) -> str:
        """Writes an image beside the stage, returning its asset path."""

    def import_texture(self, asset_path: str, /) -> tuple[str, bool]:
        """Copies an image out of its package, returning its new path and whether Blender packs it."""

    def get_stage(self) -> object:
        """Returns the stage."""

    def get_prim_map(self) -> Mapping[object, list[bpy.types.ID]]:
        """Returns the data-blocks behind each prim path."""


class PackagedImage(FileImage, frozen=True, kw_only=True):
    """Image inside a USD package that Blender's importer copies out when a node takes it."""

    @override
    def apply(self, live: bpy.types.Node, namespace: str, scope: ExitStack | None, rollback: ExitStack, /) -> Outcome[None]:
        copied = bpy_call(self.path, _TEXTURES.get(), str(self.path))
        return copied.bind(lambda file: FileImage(path=file[0], packed=file[1], settings=self.settings).reconcile(live, namespace, scope=scope, rollback=rollback)).map(lambda _: None)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [EXPORT]


def export_hook(scene: bpy.types.Scene, settings: Mapping[str, object], report: Callable[[str, Outcome[tuple[Fault, ...]]], None], /) -> type[bpy.types.USDHook]:
    """Writes each exported material as MaterialX nodes that open again as they were, with a Preview Surface beside them."""
    meters = length_scale(scene)
    held: dict[object, tuple[LiveTree, Mapping[bpy.types.Image, str], str]] = {}

    def on_material_export(context: HookContext, material: bpy.types.Material, target: object, /) -> bool:
        path = shade.Material.GetPath(target)

        def read(tree: bpy.types.ShaderNodeTree, /) -> None:
            live = live_tree(tree, _TARGETS.get(scene.render.engine, "ALL"))
            pictures = dict.fromkeys(held.node.image for held in live.nodes.values() if isinstance(held.node, bpy.types.ShaderNodeTexImage) and held.node.image is not None)
            held[path] = live, {picture: context.export_texture(picture) for picture in pictures}, material.displacement_method

        outcome = tree_of(material).bind(partial(bpy_call, path, read)).map(lambda _: tuple[Fault, ...]())
        if outcome.is_error():
            report(str(path), outcome)
        return outcome.is_ok()

    def on_export(context: HookContext, /) -> bool:
        stage = context.get_stage()
        meshes = bound_meshes(stage, context.get_prim_map(), renamed_uv=bool(settings["rename_uvmaps"]))

        def written(path: object, live: LiveTree, images: Mapping[bpy.types.Image, str], method: str, /) -> tuple[Fault, ...]:
            """Puts the nodes of a document in the place of what Blender's exporter gave a material."""
            worn, prim = meshes(path), usd.Stage.GetPrimAtPath(stage, path)
            frame = Frame(meters_per_unit=meters, scene_meters=float(geom.GetStageMetersPerUnit(stage)), white_luminance=1.0, receiver=worn, image=lambda picture: images.get(picture) or None)
            if worn.world_scale is None and ("Displacement" in live.terminals or any(isinstance(held.node, bpy.types.ShaderNodeBump) for held in live.nodes.values())):
                frame.told(prim.GetName(), "the depth of its relief", "The objects that wear it differ in scale")
            document = material_document(prim.GetName(), live, frame, method=method)
            seq.iter(prim.RemoveProperty)([output.GetFullName() for output in shade.Material(prim).GetOutputs()])
            seq.iter(prim.GetStage().RemovePrim)([child.GetPath() for child in prim.GetAllChildren()])
            if settings["generate_preview_surface"]:
                author_preview(prim, document, worn, partial(frame.told, f"The Preview Surface of {prim.GetName()}"))
            if settings["generate_materialx_network"]:
                author_document(prim, document)
            kept = tuple(dict.fromkeys(frame.losses))
            rows = tuple((fault.reason.name, fault.subject, fault.member, None if fault.cause is None else str(fault.cause)) for fault in kept if isinstance(fault.reason, TextureReason))
            prim.SetCustomDataByKey(_LOSSES, msgspec.json.encode(rows).decode())
            return kept

        outcomes = {path: bpy_call(path, written, path, *material) for path, material in held.items()}
        seq.iter(lambda path: report(str(path), outcomes[path]))(outcomes)
        return all(outcome.is_ok() for outcome in outcomes.values())

    return _hook("materialx_export", "MaterialX Export", on_material_export=on_material_export, on_export=on_export)


def _hook(
    name: str, label: str, /, **members: Callable[[HookContext], bool] | Callable[[HookContext, object], bool] | Callable[[HookContext, bpy.types.Material, object], bool]
) -> type[bpy.types.USDHook]:
    return type(name, (bpy.types.USDHook,), {"bl_idname": name, "bl_label": label, **{member: staticmethod(function) for member, function in members.items()}})


def author_document(prim: object, document: Document, /) -> None:
    """Authors the nodes of a document under a material prim, a definition of its own as a node graph."""
    stage, material, folder = usd.Prim.GetStage(prim), shade.Material(prim), usd.Prim.GetPath(prim).AppendChild("MaterialX")
    usd.ColorSpaceAPI.Apply(prim).CreateColorSpaceNameAttr().Set(gf.ColorSpaceNames.LinearRec709)
    mtlx.MaterialXConfigAPI.Apply(prim).CreateConfigMtlxVersionAttr().Set(document.getVersionString())
    shade.NodeGraph.Define(stage, folder)

    def wired(port: object, source: object, reading: PortElement, /) -> None:
        output = shade.ConnectableAPI(source).CreateOutput(reading.getOutputString() or "out", _TYPES.get(reading.getType(), sdf.ValueTypeNames.Token))
        if not shade.ConnectableAPI.ConnectToSource(port, output):
            raise MaterialXError(reading.getNamePath(), "refused shader connection")

    def nodes(graph: Document | NodeGraph, parent: object, interface: object | None, /) -> Callable[[str], object]:
        """Authors the nodes of one graph beneath a prim, each once."""

        @cache
        def authored(name: str, /) -> object:
            if (node := graph.getNode(name)) is None or (definition := node.getNodeDef()) is None:
                raise MaterialXError(name, "missing MaterialX node definition")
            path, body = sdf.Path.AppendChild(parent, name), definition.getImplementation() if definition.getDocument().getDataLibrary() is not None else None
            built = shade.ConnectableAPI((shade.NodeGraph if isinstance(body, NodeGraph) else shade.Shader).Define(stage, path))
            for reading in node.getInputs():
                supplied(built.CreateInput(reading.getName(), _TYPES.get(reading.getType(), sdf.ValueTypeNames.Token)), reading)
            if isinstance(body, NodeGraph):
                inside = nodes(body, path, built)
                for output in body.getOutputs():
                    wired(built.CreateOutput(output.getName(), _TYPES[output.getType()]), inside(output.getNodeName()), output)
            else:
                shade.Shader(built).CreateIdAttr(definition.getName())
            if title := node.getAttribute(ValueElement.UI_NAME_ATTRIBUTE):
                built.GetPrim().SetDisplayName(title)
            if record := {key: held.getAttribute(key) for held in (definition, node) for key in held.getAttributeNames() if key.startswith("blender_")}:
                built.GetPrim().SetCustomDataByKey(_RECORD, record)
            return built

        def supplied(port: object, reading: Input, /) -> None:
            attribute, value = shade.Input.GetAttr(port), reading.getValue()
            if (name := reading.getInterfaceName()) and interface is not None:
                shade.ConnectableAPI.ConnectToSource(port, shade.ConnectableAPI(interface).GetInput(name))
            elif name := reading.getNodeName():
                wired(port, authored(name), reading)
            else:
                attribute.Set(value if isinstance(value, bool | int | float | str) else float_values(value))
            if space := interchange_space(reading.getColorSpace()) if reading.getColorSpace() != "none" else "data":
                attribute.SetColorSpace(space)
            if unit := reading.getUnit():
                attribute.SetCustomDataByKey("unit", unit)
            if reading.getName() == "emission_luminance":
                attribute.SetCustomDataByKey(CANDELA, REFERENCE_WHITE)

        return authored

    authored = nodes(document, folder, None)
    for worn in document.getMaterialNodes():
        for port in worn.getInputs():
            wired(material.CreateOutput(f"{_CONTEXT}:{port.getName().removesuffix('shader')}", sdf.ValueTypeNames.Token), authored(port.getNodeName()), port)
        if method := worn.getAttribute("blender_displacement_method"):
            usd.Prim.SetCustomDataByKey(prim, _RECORD, {"blender_displacement_method": method})
    if (thickness := document.getOutput(THICKNESS)) is not None:
        port = material.CreateOutput(f"{_RECORD}:{THICKNESS}", sdf.ValueTypeNames.Float)
        if name := thickness.getNodeName():
            wired(port, authored(name), thickness)
        else:
            port.Set(thickness.getValue())


# --- [IMPORT]


def import_hook(addon: Addon, scene: bpy.types.Scene, settings: Mapping[str, object], report: Callable[[str, Outcome[tuple[Fault, ...]]], None], /) -> type[bpy.types.USDHook]:
    """Opens the MaterialX network of each imported material as editable nodes, and reports what it lost here or on its way into the file."""
    meters = length_scale(scene)

    def loaded(path: str, reading: ImageSettings, /) -> FileImage:
        packaged = ar.IsPackageRelativePath(path)
        if packaged and settings["import_textures_mode"] == "IMPORT_NONE":
            raise MaterialXError(path, "Blender leaves the images of this package where they are")
        return PackagedImage(path=path, settings=reading) if packaged else image_file(path, reading)

    worn = cache(lambda stage: Receiver(charts=mesh_charts(stage)))

    @cache
    def planned(material: object, /) -> Outcome[MaterialPlan]:
        prim = shade.Material.GetPrim(material)

        def read() -> Outcome[MaterialPlan]:
            (document, native), stage = stage_document(material), prim.GetStage()
            size = float(geom.GetStageMetersPerUnit(stage))
            scene = Scene(meters_per_unit=meters, scene_meters=size, white_luminance=1.0, receiver=worn(stage), lengths=size if native else None, load=loaded)
            return material_plan(document, document.getMaterialNodes()[0], scene)

        return bpy_call(prim.GetPath(), read).bind(lambda plan: plan)

    installed: dict[object, Outcome[tuple[Fault, ...]]] = {}

    def poll(_context: HookContext, material: object, /) -> bool:
        return planned(material).is_ok()

    def install(context: HookContext, material: bpy.types.Material, source: object, /) -> bool:
        token = _TEXTURES.set(cache(context.import_texture))
        try:
            result = planned(source).bind(lambda plan: install_material(material, plan, addon.manifest.id).map(lambda _: (*told(source), *plan.losses)))
        finally:
            _TEXTURES.reset(token)
        installed[shade.Material.GetPath(source)] = result
        return result.is_ok()

    def told(source: object, /) -> tuple[Fault, ...]:
        """Reads what the material lost when it was written."""
        rows = msgspec.json.decode(shade.Material.GetPrim(source).GetCustomDataByKey(_LOSSES) or "[]", type=tuple[tuple[str, str, str | None, str | None], ...])
        return tuple(fault for name, subject, member, cause in rows if name in TextureReason.__members__ for fault in Fault.of(TextureReason[name], subject, cause, member=member))

    def completed(context: HookContext, /) -> bool:
        stage = context.get_stage()
        created = {path: held for path, blocks in context.get_prim_map().items() if (held := tuple(block for block in blocks if isinstance(block, bpy.types.Material)))}

        def outcome(path: object, /) -> Outcome[tuple[Fault, ...]]:
            if (held := installed.get(path)) is not None:
                return held
            read = planned(shade.Material(usd.Stage.GetPrimAtPath(stage, path)))
            skipped: Outcome[tuple[Fault, ...]] = read.bind(lambda _: Error(Fault.of(Reason.FAILED, str(path), "Blender kept its own reading of this material")))
            return combined(accumulated(relit(path, material) for material in created[path]), skipped).map(lambda _, kept: kept)

        def relit(path: object, material: bpy.types.Material, /) -> Outcome[None]:
            """Restates the light of a Preview Surface Blender read itself, where the file states what 1 stands for."""
            surface, *_ = shade.Material(usd.Stage.GetPrimAtPath(stage, path)).ComputeSurfaceSource()
            light, strength = surface.GetInput("emissiveColor") if surface else None, 'inputs["Emission Strength"].default_value'
            match light.GetAttr().GetCustomDataByKey(CANDELA) if light else None, material.node_tree:
                case (int() | float()) as candela, bpy.types.ShaderNodeTree() as tree:
                    shaders = (node for node in tree.nodes if isinstance(node, bpy.types.ShaderNodeBsdfPrincipled))
                    return accumulated(write(node, {strength: float_values(node.path_resolve(strength))[0] * candela / REFERENCE_WHITE}) for node in shaders).map(lambda _: None)
                case _:
                    return Ok(None)

        seq.iter(lambda path: report(str(path), outcome(path)))(created.keys() | installed.keys())
        return True

    return _hook(addon.name(bpy.types.USDHook, "materialx_import"), "MaterialX Import", material_import_poll=poll, on_material_import=install, on_import=completed)


def stage_document(material: object, /) -> tuple[Document, bool]:
    """Restates the MaterialX network of a composed material as a document, connections through plain node graphs made direct and light counted as Blender does.

    Returns:
        The document, and whether Blender's own exporter wrote it, which counts every length in scene units.

    Raises:
        MaterialXError: The material has no such network, or one that varies in time or names a missing definition.
    """
    prim, connected = shade.Material.GetPrim(material), shade.ConnectableAPI(material)
    document = createDocument()
    document.setDataLibrary(data_library())
    native, kinds = list[bool](), {held: kind for kind, held in _TYPES.items()}

    def source(attribute: object, /) -> tuple[object, str | None]:
        """Follows a port to the shader or recorded graph that feeds it and its output, or to the attribute that holds its value."""
        infos, _ = shade.ConnectableAPI.GetConnectedSources(attribute)
        match infos:
            case []:
                return attribute, None
            case [info]:
                holder = info.source.GetPrim()
                if holder.IsA(shade.Shader) or (holder.GetCustomDataByKey(_RECORD) and holder != prim):
                    return holder, str(info.sourceName)
                return source(holder.GetAttribute(shade.Utils.GetFullName(info.sourceName, info.sourceType)))
            case _:
                raise MaterialXError(usd.Attribute.GetPath(attribute), "several shaders feed one input")

    def graph(scope: Document | NodeGraph, interface: object | None, /) -> Callable[[object], Node]:
        network = Network(scope)

        @cache
        def placed(holder: object, /) -> Node:
            definition, ports = defined(holder), shade.ConnectableAPI(holder)
            outputs = definition.getActiveOutputs()
            node = scope.addNode(definition.getNodeString(), scope.createValidChildName(usd.Prim.GetName(holder)), outputs[0].getType() if len(outputs) == 1 else "multioutput")
            node.setNodeDefString(definition.getName())
            for name, text in ({ValueElement.UI_NAME_ATTRIBUTE: usd.Prim.GetDisplayName(holder)} | (usd.Prim.GetCustomDataByKey(holder, _RECORD) or {})).items():
                if text:
                    node.setAttribute(name, text)
            for port in definition.getActiveInputs():
                if held := ports.GetInput(port.getName()):
                    linked(node, port, held.GetAttr(), _candela(held.GetAttr()) / REFERENCE_WHITE if port.getName() == "emission_luminance" else 1.0)
            return node

        def linked(node: Node, port: Input, attribute: object, gain: float = 1.0, /) -> None:
            infos, _ = shade.ConnectableAPI.GetConnectedSources(attribute)
            if interface is not None and infos and infos[0].source.GetPrim() == interface and infos[0].sourceType == shade.AttributeType.Input:
                node.addInput(port.getName(), port.getType()).setInterfaceName(str(infos[0].sourceName))
                return
            unit = usd.Attribute.GetCustomDataByKey(attribute, "unit") or ""
            match source(attribute):
                case _, str() if gain != 1.0:
                    dimmed = network.node("multiply", "float", in2=gain)
                    linked(dimmed, network.definition("multiply", "float").getActiveInputs()[0], attribute)
                    network.connect(node, port, Stated(dimmed, unit=unit))
                case holder, str(name):
                    network.connect(node, port, Stated(placed(holder), unit=unit, output=name if len(defined(holder).getActiveOutputs()) > 1 else ""))
                case stated, _ if (value := literal(stated)) is not None:
                    space = _space(stated)
                    network.connect(node, port, Stated(value * gain if isinstance(value, float) and gain != 1.0 else value, unit=unit, space=SPACES.get(space, space)))
                    native.append(_written_by_blender(stated))
                case _:
                    pass

        return placed

    def literal(attribute: object, /) -> Feed | None:
        place = usd.Attribute.GetPath(attribute)
        if usd.Attribute.GetNumTimeSamples(attribute):
            raise MaterialXError(place, "Blender reads one value where this input varies in time")
        match usd.Attribute.Get(attribute):
            case sdf.AssetPath(path=path, resolvedPath=resolved):
                layer = _layer(attribute)
                return (
                    resolved
                    or (shade.UdimUtils.ResolveUdimPath(path, layer) if shade.UdimUtils.IsUdimIdentifier(path) else "")
                    or (path and sdf.ComputeAssetPathRelativeToLayer(layer, join(".", path)))
                )
            case None | bool() | int() | float() | str() as value:
                return value
            case value:
                return float_values(value)

    def defined(holder: object, /) -> NodeDef:
        """Finds the definition of a shader in the library or the file it names, or writes the one a recorded graph holds."""
        if usd.Prim.IsA(holder, shade.NodeGraph):
            return recorded(holder)
        shader = shade.Shader(holder)
        asset, identifier = shader.GetSourceAsset(_CONTEXT), shader.GetSourceAssetSubIdentifier(_CONTEXT)
        if asset and identifier and document.getNodeDef(identifier) is None:
            document.importLibrary(read_document(asset.resolvedPath))
        named = str(identifier if asset and identifier else shader.GetShaderId() or "")
        if not named or (definition := document.getNodeDef(named)) is None:
            raise MaterialXError(usd.Prim.GetPath(holder), "names no MaterialX definition", named)
        return definition

    @cache
    def recorded(holder: object, /) -> NodeDef:
        shader, name = shade.NodeGraph(holder), document.createValidChildName(usd.Prim.GetName(holder))
        (output,) = shader.GetOutputs()
        made = document.addNodeDef(f"ND_{name}", kinds[output.GetTypeName()], name)
        for key, text in usd.Prim.GetCustomDataByKey(holder, _RECORD).items():
            made.setAttribute(key, text)
        for port in shader.GetInputs():
            made.addInput(port.GetBaseName(), kinds[port.GetTypeName()])
        body = document.addNodeGraph(f"NG_{name}")
        body.setNodeDefString(made.getName())
        inner, _ = source(output.GetAttr())
        body.addOutput("out", made.getType()).setConnectedNode(graph(body, holder)(inner))
        return made

    worn, placed = document.addMaterialNode(document.createValidChildName(prim.GetName())), graph(document, None)
    for name in ("surface", "displacement", "volume"):
        if (port := connected.GetOutput(f"{_CONTEXT}:{name}")) and (found := source(port.GetAttr()))[1] is not None:
            owner = worn if name != "volume" else document.addNode("volumematerial", f"{worn.getName()}_volume", "material")
            owner.setConnectedNode(f"{name}shader", placed(found[0]))
    if not worn.getInputs() and len(document.getMaterialNodes()) == 1:
        raise MaterialXError(prim.GetPath(), f"has no {SURFACE_SHADER_TYPE_STRING} for MaterialX")
    if port := connected.GetOutput(f"{_RECORD}:{THICKNESS}"):
        output, (held, feed) = document.addOutput(THICKNESS, "float"), source(port.GetAttr())
        if feed is None:
            output.setValue(float(usd.Attribute.Get(held)))
        else:
            output.setConnectedNode(placed(held))
    worn.setAttribute("blender_displacement_method", (prim.GetCustomDataByKey(_RECORD) or {}).get("blender_displacement_method", ""))
    return document, any(native) and not prim.GetCustomDataByKey(_LOSSES)


def _layer(attribute: object, /) -> object:
    """Finds the layer that states a value, which anchors its relative paths."""
    specs = tuple(usd.Attribute.GetPropertyStack(attribute))
    return next((spec.layer for spec in specs if spec.HasDefaultValue()), usd.Attribute.GetPrim(attribute).GetStage().GetRootLayer())


def _written_by_blender(attribute: object, /) -> bool:
    """Whether Blender's exporter stated an attribute first, whatever a layer above it says now."""
    return any(str(spec.layer.documentation).startswith("Blender v") for spec in usd.Attribute.GetPropertyStack(attribute))


def _candela(attribute: object, /) -> float:
    """Light in cd/m² that a luminance of 1 stands for: what the file states, Blender's own white where Blender wrote it, and 1 as OpenPBR defines it."""
    return float(usd.Attribute.GetCustomDataByKey(attribute, CANDELA) or (REFERENCE_WHITE if _written_by_blender(attribute) else 1.0))


def _space(attribute: object, /) -> str:
    """Reads the color space of a value: its shader's own token, its attribute's, then that of its prim or layer."""
    stated = shade.ConnectableAPI(usd.Attribute.GetPrim(attribute)).GetInput("sourceColorSpace")
    token = stated.Get() if stated else ""
    inherited = usd.ColorSpaceAPI.ComputeColorSpaceName(attribute, None) or sdf.Layer.customLayerData.__get__(_layer(attribute)).get("colorSpace", "")
    return next((name for held in (token, usd.Attribute.GetColorSpace(attribute), inherited) if (name := interchange_space(str(held or "")))), "")


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["export_hook", "import_hook"]
