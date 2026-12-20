"""Evaluate MaterialX node graphs through their typed connections."""

from collections.abc import Callable
from functools import cache

from expression import Error, Ok, option, Some
from MaterialX.PyMaterialXCore import Document, GraphElement, Input, InterfaceElement, Node, NodeDef, NodeGraph, Output, PortElement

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
    scope: Document | NodeGraph, operation: Callable[[NodeDef, Output, Callable[[Input], T]], T], literal: Callable[[PortElement], T], /, *, interface: Callable[[str], T] | None = None
) -> Callable[[PortElement], T]:
    """Returns a reader of connected values that evaluates each node output once.

    Args:
        scope: Document or implementation graph holding the nodes.
        operation: Evaluates a node definition's output from a reader of its inputs.
        literal: Reads a value authored on an unconnected port.
        interface: Reads an input of the placed node that `scope` implements.
    """
    document = scope.getDocument()

    @cache
    def ordered(path: str, /) -> frozenset[str]:
        graph = document.getDescendant(path) if path else document
        return frozenset(element.getName() for element in graph.topologicalSort()) if isinstance(graph, GraphElement) else frozenset()

    @cache
    def evaluated(path: str, name: str, /) -> T:
        match document.getDescendant(path):
            case Node() as node if (declaration := node.getNodeDef()) is not None and node.getName() in ordered(node.getParent().getNamePath()):
                return operation(declaration, selected_output(declaration, name), lambda port: resolve(node.getInput(port.getName()) or port))
            case _:
                raise MaterialXError(path, "missing definition or cyclic MaterialX connection")

    def resolve(port: PortElement, /) -> T:
        if isinstance(port, Input) and (name := port.getInterfaceName()):
            owner = port.getParent()
            parent = owner.getParent() if isinstance(owner, Node) else owner
            if interface is not None and parent == scope:
                return interface(name)
            match option.of_optional(port.getInterfaceInput()):
                case Some(binding):
                    return resolve(binding)
                case _:
                    raise MaterialXError(port.getNamePath(), "unbound MaterialX interface", name)
        if port.getNodeName():
            if node := port.getConnectedNode():
                return evaluated(node.getNamePath(), port.getOutputString())
        elif port.hasNodeGraphString() or port.hasOutputString():
            if (connected := port.getConnectedOutput()) and connected != port:
                graph = connected.getParent()
                return resolve(selected_output(graph, "") if port.hasNodeGraphString() and not port.hasOutputString() and isinstance(graph, InterfaceElement) else connected)
        else:
            return literal(port)
        raise MaterialXError(port.getNamePath(), "unresolved MaterialX connection")

    return resolve


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["component_count", "component_index", "graph_values", "selected_output", "unwrap"]
