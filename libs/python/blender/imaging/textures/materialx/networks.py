"""MaterialX node graphs: standard nodes added from the values they read, and connected values evaluated through typed outputs."""

from collections.abc import Callable, Mapping
from types import MappingProxyType

from expression import Error, Ok
from MaterialX.PyMaterialXCore import (
    Document,
    FILENAME_TYPE_STRING,
    GraphElement,
    Input,
    InterfaceElement,
    MATERIAL_TYPE_STRING,
    Node,
    NodeDef,
    NodeGraph,
    Output,
    PortElement,
    STRING_TYPE_STRING,
    ValueElement,
)
import msgspec
import numpy

from rasm.records.faults import Outcome
from rasm.textures.errors import MaterialXError

# --- [TYPES] ----------------------------------------------------------------------------

type Feed = Node | Input | bool | float | str | tuple[float, ...]
type Operand = Feed | Stated


class Stated(msgspec.Struct, frozen=True):
    """A value with what an input states beside it.

    Attributes:
        value: Literal, or the node or interface input behind it.
        unit: MaterialX unit of a length.
        space: MaterialX color space of a color or a file.
        output: Output of a node that has several.
    """

    value: Feed
    unit: str = ""
    space: str = ""
    output: str = ""


class Network(msgspec.Struct, frozen=True):
    """Nodes of one document or implementation graph.

    Attributes:
        graph: Document or graph that takes them.
        labels: Names somebody gave, which programs show as they are.
    """

    graph: GraphElement
    labels: frozenset[str] = frozenset()

    def node(self, category: str, kind: str, /, name: str = "", **inputs: Operand | None) -> Node:
        """Adds a node of a standard category returning `kind`, its overload chosen by what it reads. An input given `None` keeps its default."""
        stated = {port: value for port, value in inputs.items() if value is not None}
        definition, node = self.definition(category, kind, stated), self.placed(category, name, category, kind)
        for port in definition.getActiveInputs():
            if (value := stated.get(port.getName())) is not None:
                self.connect(node, port, value)
        return node

    def placed(self, category: str, name: str, usual: str, kind: str, /) -> Node:
        """Adds a bare node. A label, or a name MaterialX cannot spell, stays as the one programs show, over one it can."""
        node = self.graph.addNode(category, self.graph.createValidChildName(name if name and name.isascii() else usual), kind)
        if name in self.labels or not name.isascii() or (kind == MATERIAL_TYPE_STRING and name != node.getName()):
            node.setAttribute(ValueElement.UI_NAME_ATTRIBUTE, name)
        return node

    def definition(self, category: str, kind: str, inputs: Mapping[str, Operand] = MappingProxyType({}), /) -> NodeDef:
        """Finds the overload of a category that returns `kind` and accepts every input, its default version first.

        Returns:
            The definition a node of these inputs takes.

        Raises:
            MaterialXError: No overload does.
        """
        shapes = {name: _shape(value) for name, value in inputs.items()}
        offered = (definition for definition in self.graph.getDocument().getMatchingNodeDefs(category) if definition.getType() == kind and _accepts(definition, shapes))
        selected = max(offered, key=lambda definition: definition.getDefaultVersion(), default=None)
        if selected is None:
            raise MaterialXError(category, kind, "no overload reads", shapes)
        return selected

    @staticmethod
    def connect(node: InterfaceElement, port: Input, operand: Operand, /) -> None:
        """Writes a value on an input of a node by its definition, or connects the node or interface input behind it."""
        held, stated = node.addInput(port.getName(), port.getType()), operand if isinstance(operand, Stated) else Stated(operand)
        match stated.value:
            case Node() as source:
                held.setConnectedNode(source)
            case Input() as source:
                held.setInterfaceName(source.getName())
            case value:
                held.setValueString(_text(value))
        for write, text in ((held.setOutputString, stated.output), (held.setColorSpace, stated.space), (held.setUnitType, "distance" if stated.unit else ""), (held.setUnit, stated.unit)):
            if text:
                write(text)

    @staticmethod
    def port(node: Node, name: str, /) -> Input:
        """Finds an input as a node states it, or as its definition does.

        Returns:
            The input.

        Raises:
            MaterialXError: The node has none of that name.
        """
        if (held := Network.active_input(node, name)) is None:
            raise MaterialXError(node.getNamePath(), "has no input", name)
        return held

    @staticmethod
    def active_input(node: Node, name: str, /) -> Input | None:
        """Finds the authored or inherited input, if available."""
        return next((port for owner in (node, node.getNodeDef()) if owner is not None and (port := owner.getActiveInput(name)) is not None), None)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [EVALUATION]


def graph_value[T](subject: object, outcome: Outcome[T], /) -> T:
    """Returns the value of an outcome inside a graph evaluation, raising its faults as a graph error."""
    match outcome:
        case Ok(value):
            return value
        case Error(faults):
            raise MaterialXError(subject, faults)


def enclosing(port: PortElement, /) -> Document | NodeGraph:
    """Finds the document or graph that holds a port, or the node of one."""
    owner = port.getParent()
    match owner.getParent() if isinstance(owner, Node) else owner:
        case Document() | NodeGraph() as graph:
            return graph
        case _:
            raise MaterialXError(port.getNamePath(), "lies in no MaterialX graph")


def is_connected(port: PortElement, /) -> bool:
    """Whether a node or a graph feeds a port."""
    return bool(port.getNodeName() or port.getNodeGraphString() or port.getOutputString())


def component_count(kind: str, /) -> int:
    """Counts the numeric components of a MaterialX type, zero for a shader or text type."""
    return int(kind[-1]) if kind[:-1] in {"color", "vector"} else int(kind in {"float", "integer", "boolean"})


def selected_output(definition: InterfaceElement, name: str, /) -> Output:
    """Resolves the named output, or the only active output for an empty name."""
    if name and (output := definition.getActiveOutput(name)) is not None:
        return output
    match name, tuple(definition.getActiveOutputs()):
        case "", (output,):
            return output
        case _:
            raise MaterialXError(definition.getNamePath(), "missing or ambiguous MaterialX output", name)


def graph_values[T](
    scope: Document | NodeGraph,
    operation: Callable[[Node, NodeDef, Output, Callable[[str], T]], T],
    literal: Callable[[PortElement], T],
    /,
    *,
    interface: Callable[[str], T] | None = None,
    connection: Callable[[PortElement, T], T] | None = None,
) -> Callable[[PortElement | Node], T]:
    """Returns a reader of connected values, or of the only output of a node, that evaluates each node output once.

    Args:
        scope: Document or implementation graph holding the nodes.
        operation: Evaluates an output of a placed node from its definition and a reader of its inputs by name.
        literal: Reads a value authored on an unconnected port.
        interface: Reads an input of the placed node that `scope` implements.
        connection: Applies a receiving port's metadata to its value, leaving the shared upstream output unchanged.
    """
    values: dict[tuple[str, str], T] = {}

    def evaluated(node: Node, output: str, ancestors: frozenset[str], /) -> T:
        path = node.getNamePath()
        definition = node.getNodeDef()
        if definition is None:
            raise MaterialXError(path, "missing MaterialX node definition")
        selected = selected_output(definition, output)
        key = path, selected.getName()
        if key not in values:
            values[key] = operation(node, definition, selected, lambda name: resolve(Network.port(node, name), ancestors))
        return values[key]

    def source(port: PortElement, lineage: frozenset[str], /) -> T:
        match port:
            case Input() if name := port.getInterfaceName():
                if interface is not None and enclosing(port) == scope:
                    return interface(name)
                if (binding := port.getInterfaceInput()) is not None:
                    return resolve(binding, lineage)
                raise MaterialXError(port.getNamePath(), "unbound MaterialX interface", name)
            case _ if port.getNodeName() and (node := port.getConnectedNode()):
                return evaluated(node, port.getOutputString(), lineage)
            case _ if (port.hasNodeGraphString() or port.hasOutputString()) and (connected := port.getConnectedOutput()):
                graph = connected.getParent()
                selected = selected_output(graph, "") if port.hasNodeGraphString() and not port.hasOutputString() and isinstance(graph, InterfaceElement) else connected
                return resolve(selected, lineage)
            case _ if not is_connected(port):
                return literal(port)
            case _:
                raise MaterialXError(port.getNamePath(), "unresolved MaterialX connection")

    def resolve(port: PortElement | Node, ancestors: frozenset[str] = frozenset(), /) -> T:
        if isinstance(port, Node):
            return evaluated(port, "", ancestors)
        path = port.getNamePath()
        if path in ancestors:
            raise MaterialXError(path, "cyclic MaterialX connection")
        value = source(port, ancestors | {path})
        return connection(port, value) if connection is not None else value

    return resolve


# --- [OPERANDS]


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


def _accepts(definition: NodeDef, inputs: Mapping[str, str | int], /) -> bool:
    ports = {port.getName(): port.getType() for port in definition.getActiveInputs()}
    shapes = ((ports.get(name, ""), shape) for name, shape in inputs.items())
    return all(kind == shape or (kind in {FILENAME_TYPE_STRING, STRING_TYPE_STRING} if shape == 0 else component_count(kind) == shape) for kind, shape in shapes)


def _shape(value: Operand, /) -> str | int:
    """Type of a connected operand, or the number of components of a value, none for text."""
    match value:
        case Stated(value=held):
            return _shape(held)
        case Node() | Input():
            return value.getType()
        case str():
            return 0
        case tuple():
            return len(value)
        case _:
            return 1


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Feed", "Network", "Operand", "Stated", "component_count", "enclosing", "graph_value", "graph_values", "is_connected", "selected_output"]
