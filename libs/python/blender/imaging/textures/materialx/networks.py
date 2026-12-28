"""Add standard MaterialX nodes to a graph from the values and nodes they read."""

from collections.abc import Mapping
from types import MappingProxyType
from typing import Final

from MaterialX.PyMaterialXCore import FILENAME_TYPE_STRING, GraphElement, Input, InterfaceElement, Node, NodeDef, STRING_TYPE_STRING
import msgspec
import numpy

from rasm.textures.errors import MaterialXError
from rasm.textures.materialx.graph import component_count

# --- [VALUES] ---------------------------------------------------------------------------

_TEXT: Final = frozenset((FILENAME_TYPE_STRING, STRING_TYPE_STRING))

# --- [TYPES] ----------------------------------------------------------------------------

type Operand = Node | Input | bool | float | str | tuple[float, ...]


class Network(msgspec.Struct, frozen=True):
    """Nodes of one document or implementation graph."""

    graph: GraphElement

    def node(self, category: str, kind: str, /, name: str = "", **inputs: Operand) -> Node:
        """Adds a node of a standard category returning `kind`, its overload chosen by what it reads."""
        definition = self.definition(category, kind, inputs)
        node = self.graph.addNode(category, self.graph.createValidChildName(name or category), kind)
        for port in definition.getActiveInputs():
            if (value := inputs.get(port.getName())) is not None:
                self.connect(node, port, value)
        return node

    def definition(self, category: str, kind: str, inputs: Mapping[str, Operand] = MappingProxyType({}), /) -> NodeDef:
        """Finds the overload of a category that returns `kind` and accepts every input, its default version first.

        Returns:
            The definition a node of these inputs takes.

        Raises:
            MaterialXError: No overload does.
        """
        offered = (definition for definition in self.graph.getDocument().getMatchingNodeDefs(category) if definition.getType() == kind)
        match sorted((definition for definition in offered if _accepts(definition, inputs)), key=lambda definition: not definition.getDefaultVersion()):
            case [definition, *_]:
                return definition
            case _:
                raise MaterialXError(category, kind, "no overload reads", {name: _shape(value) for name, value in inputs.items()})

    @staticmethod
    def connect(node: InterfaceElement, port: Input, value: Operand, /) -> Input:
        """Writes a value on an input of a node by its definition, or connects the node or interface input behind it."""
        held = node.addInput(port.getName(), port.getType())
        match value:
            case Node():
                held.setConnectedNode(value)
            case Input():
                held.setInterfaceName(value.getName())
            case _:
                held.setValueString(_text(value))
        return held

    @staticmethod
    def stated(node: InterfaceElement, name: str, /) -> Input:
        """Finds an input a node states.

        Returns:
            The input as the node holds it.

        Raises:
            MaterialXError: The node leaves it to its default.
        """
        if (held := node.getInput(name)) is None:
            raise MaterialXError(node.getNamePath(), "states no input", name)
        return held


# --- [OPERATIONS] -----------------------------------------------------------------------


def _text(value: float | str | tuple[float, ...], /) -> str:
    match value:
        case bool():
            return str(value).lower()
        case float():
            return numpy.format_float_positional(numpy.float32(value), trim="0")
        case int() | str():
            return str(value)
        case _:
            return ", ".join(_text(lane) for lane in value)


def _accepts(definition: NodeDef, inputs: Mapping[str, Operand], /) -> bool:
    ports = {port.getName(): port.getType() for port in definition.getActiveInputs()}
    return all((kind := ports.get(name)) is not None and _fits(kind, _shape(value)) for name, value in inputs.items())


def _shape(value: Operand, /) -> str | int:
    """Type of a connected operand, or the number of components of a value, none for text."""
    match value:
        case Node() | Input():
            return value.getType()
        case str():
            return 0
        case tuple():
            return len(value)
        case _:
            return 1


def _fits(kind: str, shape: str | int, /) -> bool:
    return kind == shape if isinstance(shape, str) else kind in _TEXT if shape == 0 else component_count(kind) == shape


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Network"]
