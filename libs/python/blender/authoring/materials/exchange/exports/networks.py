"""Author, connect and prune the shader networks of a USD material."""

from importlib import import_module
from itertools import count

from MaterialX.PyMaterialXCore import NodeDef
from msgspec import Struct

from rasm.materials.exchange.bindings import CONTEXT, sdr, shade, usd
from rasm.records.trees import reached
from rasm.textures.errors import MaterialXError
from rasm.textures.materialx.documents import materialx_library

# --- [CONSTANTS] ----------------------------------------------------------------------------

mtlx = import_module("pxr.UsdMtlx")


# --- [MODELS] -------------------------------------------------------------------------------


class ShaderNetwork(Struct, frozen=True):
    """Shaders authored directly beneath one prim.

    Attributes:
        registry: Shader registry defining every identifier.
        owner: Prim holding the new shaders.
    """

    registry: object
    owner: object

    def definition(self, identifier: str, /) -> object:
        """Finds a registered node, a MaterialX one through its MaterialX source."""
        if identifier.startswith("ND_"):
            return sdr.Registry.GetShaderNodeByIdentifierAndType(self.registry, identifier, CONTEXT)
        return sdr.Registry.GetShaderNodeByIdentifier(self.registry, identifier)

    def shader(self, identifier: str, /, **inputs: object) -> object:
        """Defines a shader under a free name, connecting each input given as a shader output."""
        stage, parent = usd.Prim.GetStage(self.owner), usd.Prim.GetPath(self.owner)
        stem = identifier.removeprefix("Usd").removeprefix("ND_")
        paths = (parent.AppendChild(f"{stem}_{index}" if index else stem) for index in count())
        built = shade.Shader.Define(stage, next(path for path in paths if not stage.GetPrimAtPath(path)))
        built.CreateIdAttr(identifier)
        definition = self.definition(identifier)
        for name, value in inputs.items():
            supply(built.CreateInput(name, property_type(sdr.ShaderNode.GetShaderInput(definition, name))), value)
        return built

    def output(self, shader: object, name: str = "", /) -> object:
        """Creates a shader's named output, or its only one for an empty name."""
        definition = self.definition(str(shade.Shader.GetIdAttr(shader).Get()))
        (port,) = (name,) if name else sdr.ShaderNode.GetShaderOutputNames(definition)
        return shade.Shader.CreateOutput(shader, port, property_type(sdr.ShaderNode.GetShaderOutput(definition, port)))

    def materialx(self, identifier: str, /, *operands: object, **inputs: object) -> object:
        """Defines a MaterialX node over operands in its declared input order, returning its output."""
        positional = dict(zip((port.getName() for port in library_node(identifier).getActiveInputs()), operands, strict=False))
        return self.output(self.shader(identifier, **(positional | inputs)))


# --- [OPERATIONS] ---------------------------------------------------------------------------


def library_node(identifier: str, /) -> NodeDef:
    """Finds a node definition of the MaterialX library."""
    declaration = materialx_library().getNodeDef(identifier)
    if declaration is None:
        raise MaterialXError(identifier, "MaterialX declaration unavailable")
    return declaration


# --- [PORTS]


def property_type(prop: object, /) -> object:
    """Reads the USD value type of a shader property."""
    return sdr.ShaderProperty.GetTypeAsSdfType(prop).GetSdfType()


def connect(port: object, producer: object, /) -> None:
    """Connects an input, or a material terminal, to a shader output."""
    if not (shade.Input if isinstance(port, shade.Input) else shade.Output).ConnectToSource(port, producer):
        raise MaterialXError(producer, "refused shader connection")


def supply(port: object, value: object, /) -> None:
    """Connects an input to a shader output, or authors any other value on it."""
    if isinstance(value, shade.Output):
        connect(port, value)
    elif not shade.Input.Set(port, value):
        raise MaterialXError(shade.Input.GetAttr(port).GetPath(), value)


# --- [MATERIALS]


def prune_material(material: object, /, *, retain_materialx: bool) -> None:
    """Removes the shaders no terminal reaches, and the MaterialX terminals with them unless retained."""
    prim = shade.Material.GetPrim(material)
    stage, path = prim.GetStage(), prim.GetPath()
    if not retain_materialx:
        terminals = (read(material, CONTEXT) for read in (shade.Material.GetSurfaceOutput, shade.Material.GetVolumeOutput, shade.Material.GetDisplacementOutput))
        for name in (*(port.GetFullName() for port in terminals if port), *mtlx.MaterialXConfigAPI.GetSchemaAttributeNames()):
            prim.RemoveProperty(name)
        prim.RemoveAPI(mtlx.MaterialXConfigAPI)

    def suppliers(attribute: object, /) -> tuple[object, ...]:
        holder = usd.Attribute.GetPrim(attribute)
        inputs = tuple(port.GetAttr() for port in shade.Shader(holder).GetInputs()) if holder.IsA(shade.Shader) else (attribute,)
        return tuple(stage.GetAttributeAtPath(supplier) for port in inputs for supplier in usd.Attribute.GetConnections(port) if supplier.HasPrefix(path))

    outputs = tuple(port.GetAttr() for port in shade.Material.GetOutputs(material))
    live = {parent for attribute in reached(outputs, suppliers) for parent in usd.Attribute.GetPath(attribute).GetPrimPath().GetPrefixes()}
    for child in reversed(tuple(usd.PrimRange(prim))):
        if child.GetPath() not in live and (child.IsA(shade.Shader) or child.IsA(shade.NodeGraph)) and not child.GetChildren():
            stage.RemovePrim(child.GetPath())


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = ["ShaderNetwork", "connect", "library_node", "property_type", "prune_material", "supply"]
