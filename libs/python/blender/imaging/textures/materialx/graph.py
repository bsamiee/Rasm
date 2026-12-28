"""Evaluate MaterialX node graphs through their typed connections."""

from collections.abc import Callable

from expression import Error, Ok, option, Some
from MaterialX.PyMaterialXCore import Document, Input, InterfaceElement, Node, NodeDef, NodeGraph, Output, PortElement

from rasm.records.faults import Outcome
from rasm.textures.errors import MaterialXError

# --- [OPERATIONS] -----------------------------------------------------------------------


def unwrap[T](subject: object, outcome: Outcome[T], /) -> T:
    """Returns the value of an outcome inside a graph evaluation, raising its faults as a graph error."""
    match outcome:
        case Ok(value):
            return value
        case Error(faults):
            raise MaterialXError(subject, faults)


def component_count(kind: str, /) -> int:
    """Counts the numeric components of a MaterialX type, zero for a shader or text type."""
    return int(kind[-1]) if kind[:-1] in {"color", "vector"} else int(kind in {"float", "integer", "boolean"})


def component_index(operation: str, output: str, width: int, /, *, index: object = None) -> int | None:
    """Resolves an extraction or a named separate output to its component, absent for any other operation."""
    match operation, output:
        case "extract", _ if isinstance(index, int) and 0 <= index < width:
            return index
        case "separate2" | "separate3" | "separate4", "outr" | "outg" | "outb" | "outa" | "outx" | "outy" | "outz" | "outw":
            position = "rgbaxyzw".index(output[-1]) % 4
            return position if position < width else None
        case _:
            return None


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
    operation: Callable[[Node, NodeDef, Output, Callable[[Input], T]], T],
    literal: Callable[[PortElement], T],
    /,
    *,
    interface: Callable[[str], T] | None = None,
    connection: Callable[[PortElement, T], T] | None = None,
) -> Callable[[PortElement], T]:
    """Returns a reader of connected values that evaluates each node output once.

    Args:
        scope: Document or implementation graph holding the nodes.
        operation: Evaluates an output of a placed node from its definition and a reader of its inputs.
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
            values[key] = operation(node, definition, selected, lambda port: resolve(node.getActiveInput(port.getName()) or port, ancestors))
        return values[key]

    def source(port: PortElement, lineage: frozenset[str], /) -> T:
        match port:
            case Input() if name := port.getInterfaceName():
                owner = port.getParent()
                parent = owner.getParent() if isinstance(owner, Node) else owner
                if interface is not None and parent == scope:
                    return interface(name)
                if isinstance(binding := option.of_optional(port.getInterfaceInput()), Some):
                    return resolve(binding.value, lineage)
                raise MaterialXError(port.getNamePath(), "unbound MaterialX interface", name)
            case _ if port.getNodeName() and (node := port.getConnectedNode()):
                return evaluated(node, port.getOutputString(), lineage)
            case _ if port.hasNodeGraphString() or port.hasOutputString():
                if connected := port.getConnectedOutput():
                    graph = connected.getParent()
                    selected = selected_output(graph, "") if port.hasNodeGraphString() and not port.hasOutputString() and isinstance(graph, InterfaceElement) else connected
                    return resolve(selected, lineage)
            case _:
                if not port.getNodeName():
                    return literal(port)
        raise MaterialXError(port.getNamePath(), "unresolved MaterialX connection")

    def resolve(port: PortElement, ancestors: frozenset[str] = frozenset(), /) -> T:
        path = port.getNamePath()
        if path in ancestors:
            raise MaterialXError(path, "cyclic MaterialX connection")
        value = source(port, ancestors | {path})
        return connection(port, value) if connection is not None else value

    return resolve


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["component_count", "component_index", "graph_values", "selected_output", "unwrap"]
