"""Carry materials between USD stages and editable Blender nodes while Blender's own operators read or write the stage."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from contextvars import ContextVar
from functools import cache, partial
from importlib import import_module
from typing import Final, Literal, override, Protocol

import bpy
from expression import Error, Ok
from expression.collections import seq
from MaterialX.PyMaterialXCore import createDocument, Document, Input, Node, NodeDef, NodeGraph, PortElement, SURFACE_SHADER_TYPE_STRING
import msgspec

from rasm.addons.addon import Addon
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.rna.values import length_scale
from rasm.image_data.settings import ImageSettings
from rasm.materials.interchange.materials import install_material, material_document, material_plan, MaterialPlan, THICKNESS
from rasm.materials.interchange.meshes import bound_meshes, CANDELA, mesh_charts
from rasm.materials.interchange.preview import author_preview
from rasm.materials.interchange.trees import live_tree, LiveTree
from rasm.materials.interchange.values import Frame, interchange_space, materialx_space, Scene
from rasm.materials.surfaces.fields import REFERENCE_WHITE
from rasm.nodes.settings.images import FileImage
from rasm.nodes.trees.editing import tree_of
from rasm.records.faults import Fault, Outcome, Reason
from rasm.textures.errors import MaterialXError, TextureReason
from rasm.textures.materialx.documents import data_library, read_document
from rasm.textures.materialx.networks import Network, Operand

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
    meters = length_scale(scene.unit_settings)
    held: dict[object, tuple[LiveTree, Mapping[bpy.types.Image, str], str]] = {}

    def on_material_export(context: HookContext, material: bpy.types.Material, target: object, /) -> bool:
        path = shade.Material.GetPath(target)

        def read(tree: bpy.types.ShaderNodeTree, /) -> None:
            live = live_tree(tree, _TARGETS.get(scene.render.engine, "ALL"))
            pictures = dict.fromkeys(node.image for node in live.nodes.values() if isinstance(node, bpy.types.ShaderNodeTexImage) and node.image is not None)
            held[path] = live, {picture: context.export_texture(picture) for picture in pictures}, material.displacement_method

        match tree_of(material).bind(partial(bpy_call, path, read)):
            case Ok():
                return True
            case Error(faults):
                report(str(path), Error(faults))
                return False

    def on_export(context: HookContext, /) -> bool:
        stage = context.get_stage()
        meshes = bound_meshes(stage, context.get_prim_map(), renamed_uv=bool(settings["rename_uvmaps"]))

        def written(path: object, live: LiveTree, images: Mapping[bpy.types.Image, str], method: str, /) -> tuple[Fault, ...]:
            losses: list[Fault] = []
            worn, prim = meshes(path), usd.Stage.GetPrimAtPath(stage, path)
            if (size := worn.world_scale()) is None and ("Displacement" in live.terminals or any(isinstance(node, bpy.types.ShaderNodeBump) for node in live.nodes.values())):
                losses.extend(Fault.of(TextureReason.APPROXIMATED, prim.GetName(), "The objects that wear it differ in scale", member="the depth of its relief"))
            frame = Frame(
                meters_per_unit=meters,
                scene_meters=float(geom.GetStageMetersPerUnit(stage)),
                white_luminance=1.0,
                world_scale=size or 1.0,
                charts=worn.names,
                primary=worn.primary,
                densities=worn.densities,
                bounds=worn.bounds,
                image=lambda picture: images.get(picture) or None,
                tangents=worn.tangent_frame,
            )
            document = material_document(prim.GetName(), live, frame, losses.extend, method=method)
            clear_material(prim)
            if settings["generate_preview_surface"]:
                losses.extend(author_preview(prim, document, worn))
            if settings["generate_materialx_network"]:
                author_document(prim, document)
            kept = tuple(dict.fromkeys(losses))
            prim.SetCustomDataByKey(
                _LOSSES,
                msgspec.json.encode([(TextureReason(fault.reason).name, *map(str, (fault.subject, fault.member, fault.cause))) for fault in kept if isinstance(fault.reason, TextureReason)]).decode(),
            )
            return kept

        outcomes = {path: bpy_call(path, written, path, *material) for path, material in held.items()}
        seq.iter(lambda path: report(str(path), outcomes[path]))(outcomes)
        return all(outcome.is_ok() for outcome in outcomes.values())

    return _hook("materialx_export", "MaterialX Export", on_material_export=on_material_export, on_export=on_export)


def _hook(name: str, label: str, /, **members: Callable[..., bool]) -> type[bpy.types.USDHook]:
    return type(name, (bpy.types.USDHook,), {"bl_idname": name, "bl_label": label, **{member: staticmethod(function) for member, function in members.items()}})


def clear_material(prim: object, /) -> None:
    """Removes the networks another writer gave a material."""
    seq.iter(prim.RemoveProperty)([output.GetFullName() for output in shade.Material(prim).GetOutputs()])
    seq.iter(usd.Prim.GetStage(prim).RemovePrim)([child.GetPath() for child in prim.GetAllChildren()])


def author_document(prim: object, document: Document, /) -> None:
    """Authors the nodes of a document under a material prim, a definition of its own as a node graph."""
    stage, material, folder = usd.Prim.GetStage(prim), shade.Material(prim), usd.Prim.GetPath(prim).AppendChild("MaterialX")
    usd.ColorSpaceAPI.Apply(prim).CreateColorSpaceNameAttr().Set(gf.ColorSpaceNames.LinearRec709)
    mtlx.MaterialXConfigAPI.Apply(prim).CreateConfigMtlxVersionAttr().Set(document.getVersionString())
    shade.NodeGraph.Define(stage, folder)

    def wired(port: object, source: object, reading: PortElement, /) -> None:
        name = reading.getOutputString() or "out"
        kind = _TYPES.get(reading.getType(), sdf.ValueTypeNames.Token)
        if not port.ConnectToSource(source.GetOutput(name) or source.CreateOutput(name, kind)):
            raise MaterialXError(reading.getNamePath(), "refused shader connection")

    def nodes(graph: Document | NodeGraph, parent: object, interface: object | None, /) -> Callable[[str], object]:
        """Authors the nodes of one graph beneath a prim, each once."""

        @cache
        def authored(name: str, /) -> object:
            node = graph.getNode(name)
            definition = None if node is None else node.getNodeDef()
            if definition is None:
                raise MaterialXError(name, "missing MaterialX node definition")
            path, body = parent.AppendChild(name), definition.getImplementation() if definition.getDocument().getDataLibrary() is not None else None
            built = shade.NodeGraph.Define(stage, path) if isinstance(body, NodeGraph) else shade.Shader.Define(stage, path)
            for port in node.getInputs():
                supplied(built.CreateInput(port.getName(), _TYPES.get(port.getType(), sdf.ValueTypeNames.Token)), port)
            if isinstance(body, NodeGraph):
                inside = nodes(body, path, built)
                for output in body.getOutputs():
                    wired(built.CreateOutput(output.getName(), _TYPES[output.getType()]), inside(output.getNodeName()), output)
            else:
                built.CreateIdAttr(definition.getName())
            if record := {name: held.getAttribute(name) for held in (definition, node) for name in held.getAttributeNames() if name.startswith("blender_")}:
                built.GetPrim().SetCustomDataByKey(_RECORD, record)
            return built

        def supplied(port: object, reading: Input, /) -> None:
            if (name := reading.getInterfaceName()) and interface is not None:
                port.ConnectToSource(interface.GetInput(name))
            elif name := reading.getNodeName():
                wired(port, authored(name), reading)
            else:
                value = reading.getValue()
                port.Set(sdf.AssetPath(value) if reading.getType() == "filename" else value if isinstance(value, bool | int | float | str) else getattr(gf, f"Vec{len(tuple(value))}f")(*value))
            if space := interchange_space(reading.getColorSpace()) if reading.getColorSpace() != "none" else "data":
                port.GetAttr().SetColorSpace(space)
            if unit := reading.getUnit():
                port.GetAttr().SetCustomDataByKey("unit", unit)
            if reading.getName() == "emission_luminance":
                port.GetAttr().SetCustomDataByKey(CANDELA, REFERENCE_WHITE)

        return authored

    authored = nodes(document, folder, None)
    for worn in document.getMaterialNodes():
        for port in worn.getInputs():
            wired(material.CreateOutput(f"{_CONTEXT}:{port.getName().removesuffix('shader')}", sdf.ValueTypeNames.Token), authored(port.getNodeName()), port)
        if method := worn.getAttribute("blender_displacement_method"):
            prim.SetCustomDataByKey(_RECORD, {"blender_displacement_method": method})
    if (thickness := document.getOutput(THICKNESS)) is not None:
        port = material.CreateOutput(f"{_RECORD}:{THICKNESS}", sdf.ValueTypeNames.Float)
        wired(port, authored(name), thickness) if (name := thickness.getNodeName()) else port.Set(thickness.getValue())


# --- [IMPORT]


def import_hook(addon: Addon, scene: bpy.types.Scene, settings: Mapping[str, object], report: Callable[[str, Outcome[tuple[Fault, ...]]], None], /) -> type[bpy.types.USDHook]:
    """Opens the MaterialX network of each imported material as editable nodes, and reports what it lost here or on its way into the file."""
    meters = length_scale(scene.unit_settings)

    def loaded(path: str, reading: ImageSettings, /) -> FileImage:
        packaged = ar.IsPackageRelativePath(path)
        if packaged and settings["import_textures_mode"] == "IMPORT_NONE":
            raise MaterialXError(path, "Blender leaves the images of this package where they are")
        return (PackagedImage if packaged else FileImage)(path=path, settings=reading)

    charts = cache(mesh_charts)

    @cache
    def planned(material: object, /) -> Outcome[MaterialPlan]:
        prim = shade.Material.GetPrim(material)

        def read() -> Outcome[MaterialPlan]:
            (document, native), stage = stage_document(material), prim.GetStage()
            size = float(geom.GetStageMetersPerUnit(stage))
            receiving = partial(Scene, meters_per_unit=meters, scene_meters=size, lengths=size if native else None, charts=charts(stage), white_luminance=1.0, load=loaded)
            return material_plan(document, document.getMaterialNodes()[0], receiving)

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
        rows = msgspec.json.decode(shade.Material.GetPrim(source).GetCustomDataByKey(_LOSSES) or "[]", type=tuple[tuple[str, str, str, str], ...])
        return tuple(fault for name, subject, member, cause in rows if name in TextureReason.__members__ for fault in Fault.of(TextureReason[name], subject, cause, member=member))

    def completed(context: HookContext, /) -> bool:
        stage = context.get_stage()
        created = {path: held for path, blocks in context.get_prim_map().items() if (held := tuple(block for block in blocks if isinstance(block, bpy.types.Material)))}

        def outcome(path: object, /) -> Outcome[tuple[Fault, ...]]:
            if (held := installed.get(path)) is not None:
                return held
            skipped = planned(shade.Material(usd.Stage.GetPrimAtPath(stage, path)))
            return skipped.bind(lambda _: Error(Fault.of(Reason.FAILED, str(path), "Blender kept its own reading of this material")))

        def relit(path: object, material: bpy.types.Material, /) -> None:
            """Restates the light of a Preview Surface Blender read itself, where the file states what 1 stands for."""
            surface, *_ = shade.Material(usd.Stage.GetPrimAtPath(stage, path)).ComputeSurfaceSource()
            light = surface.GetInput("emissiveColor") if surface else None
            candela = light.GetAttr().GetCustomDataByKey(CANDELA) if light else None
            for node in material.node_tree.nodes if candela is not None and material.node_tree is not None else ():
                if isinstance(node, bpy.types.ShaderNodeBsdfPrincipled):
                    node.inputs["Emission Strength"].default_value *= candela / REFERENCE_WHITE

        seq.iter(lambda held: relit(*held))((path, material) for path, materials in created.items() if path not in installed for material in materials)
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
    prim = shade.Material.GetPrim(material)
    document = createDocument()
    document.setDataLibrary(data_library())
    native = list[bool]()

    def source(port: object, /) -> tuple[object, str] | object:
        """Follows an input or output to the shader or recorded graph that feeds it, or to the attribute that holds its value."""
        infos, _ = port.GetConnectedSources()
        match infos:
            case []:
                return port.GetAttr()
            case [info]:
                holder = info.source.GetPrim()
                if holder.IsA(shade.Shader) or (holder.GetCustomDataByKey(_RECORD) and holder != prim):
                    return holder, str(info.sourceName)
                inner = info.source.GetInput(info.sourceName) if info.sourceType == shade.AttributeType.Input else info.source.GetOutput(info.sourceName)
                return source(inner)
            case _:
                raise MaterialXError(str(port.GetAttr().GetPath()), "several shaders feed one input")

    def graph(scope: Document | NodeGraph, interface: object | None, /) -> Callable[[object], Node]:
        network = Network(scope)

        @cache
        def placed(holder: object, /) -> Node:
            definition = defined(holder)
            outputs = definition.getActiveOutputs()
            node = scope.addNode(definition.getNodeString(), scope.createValidChildName(holder.GetName()), outputs[0].getType() if len(outputs) == 1 else "multioutput")
            node.setNodeDefString(definition.getName())
            for name, text in (holder.GetCustomDataByKey(_RECORD) or {}).items():
                node.setAttribute(name, text)
            for port in definition.getActiveInputs():
                if held := shade.ConnectableAPI(holder).GetInput(port.getName()):
                    linked(node, port, held, _candela(held.GetAttr()) / REFERENCE_WHITE if port.getName() == "emission_luminance" else 1.0)
            return node

        def linked(node: Node, port: Input, held: object, gain: float = 1.0, /) -> None:
            infos, _ = held.GetConnectedSources()
            if interface is not None and infos and infos[0].source.GetPrim() == interface and infos[0].sourceType == shade.AttributeType.Input:
                node.addInput(port.getName(), port.getType()).setInterfaceName(str(infos[0].sourceName))
                return
            match source(held):
                case (_, _) if gain != 1.0:
                    dimmed = network.node("multiply", "float", in2=gain)
                    linked(dimmed, network.definition("multiply", "float").getActiveInputs()[0], held)
                    made = network.connect(node, port, dimmed)
                case (holder, name):
                    made = network.connect(node, port, placed(holder))
                    if len(defined(holder).getActiveOutputs()) > 1:
                        made.setOutputString(name)
                case attribute:
                    if (value := literal(attribute)) is None:
                        return
                    made = network.connect(node, port, value * gain if isinstance(value, float) and gain != 1.0 else value)
                    native.append(_written_by_blender(attribute))
                    if space := _space(attribute, shade.ConnectableAPI(usd.Attribute.GetPrim(attribute))):
                        made.setColorSpace(materialx_space(space))
            if unit := held.GetAttr().GetCustomDataByKey("unit"):
                network.measure(made, unit)

        return placed

    def literal(attribute: object, /) -> Operand | None:
        if usd.Attribute.GetNumTimeSamples(attribute):
            raise MaterialXError(str(usd.Attribute.GetPath(attribute)), "Blender reads one value where this input varies in time")
        match usd.Attribute.Get(attribute):
            case sdf.AssetPath(path=path, resolvedPath=resolved):
                layer = _layer(attribute)
                found = resolved or (shade.UdimUtils.ResolveUdimPath(path, layer) if shade.UdimUtils.IsUdimIdentifier(path) else "")
                if path and not found:
                    raise MaterialXError(str(usd.Attribute.GetPath(attribute)), "missing image", path)
                return found
            case None | bool() | int() | float() | str() as value:
                return value
            case value:
                return tuple(map(float, value))

    def defined(holder: object, /) -> NodeDef:
        """Finds the definition of a shader in the library or the file it names, or writes the one a recorded graph holds."""
        if holder.IsA(shade.NodeGraph):
            return recorded(holder)
        shader = shade.Shader(holder)
        asset, identifier = shader.GetSourceAsset(_CONTEXT), shader.GetSourceAssetSubIdentifier(_CONTEXT)
        if asset and identifier and document.getNodeDef(identifier) is None:
            document.importLibrary(read_document(asset.resolvedPath))
        named = str(identifier if asset and identifier else shader.GetShaderId() or "")
        if not named or (definition := document.getNodeDef(named)) is None:
            raise MaterialXError(str(holder.GetPath()), "names no MaterialX definition", named)
        return definition

    @cache
    def recorded(holder: object, /) -> NodeDef:
        shader, record = shade.NodeGraph(holder), holder.GetCustomDataByKey(_RECORD)
        kinds = {held: kind for kind, held in _TYPES.items()}
        (output,) = shader.GetOutputs()
        name = document.createValidChildName(str(holder.GetName()))
        made = document.addNodeDef(f"ND_{name}", kinds[output.GetTypeName()], name)
        for key, text in record.items():
            made.setAttribute(key, text)
        for port in shader.GetInputs():
            made.addInput(port.GetBaseName(), kinds[port.GetTypeName()])
        body = document.addNodeGraph(f"NG_{name}")
        body.setNodeDefString(made.getName())
        match source(output):
            case (inner, _):
                body.addOutput("out", made.getType()).setConnectedNode(graph(body, holder)(inner))
            case _:
                pass
        return made

    worn = document.addMaterialNode(document.createValidChildName(prim.GetName()))
    placed = graph(document, None)
    for name in ("surface", "displacement", "volume"):
        port = material.GetOutput(f"{_CONTEXT}:{name}")
        match source(port) if port else None:
            case (holder, _):
                owner = worn if name != "volume" else document.addNode("volumematerial", f"{worn.getName()}_volume", "material")
                owner.setConnectedNode(f"{name}shader", placed(holder))
            case _:
                pass
    if not worn.getInputs() and len(document.getMaterialNodes()) == 1:
        raise MaterialXError(str(prim.GetPath()), f"has no {SURFACE_SHADER_TYPE_STRING} for MaterialX")
    if port := material.GetOutput(f"{_RECORD}:{THICKNESS}"):
        output = document.addOutput(THICKNESS, "float")
        match source(port):
            case (holder, _):
                output.setConnectedNode(placed(holder))
            case attribute:
                output.setValue(float(usd.Attribute.Get(attribute)))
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


def _space(attribute: object, shader: object, /) -> str:
    """Reads the color space of a value: its shader's own token, its attribute's, then that of its prim or layer."""
    stated = shader.GetInput("sourceColorSpace")
    token = stated.Get() if stated else ""
    inherited = usd.ColorSpaceAPI.ComputeColorSpaceName(attribute, None) or sdf.Layer.customLayerData.__get__(_layer(attribute)).get("colorSpace", "")
    return next((name for held in (token, usd.Attribute.GetColorSpace(attribute), inherited) if (name := interchange_space(str(held or "")))), "")


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["export_hook", "import_hook"]
