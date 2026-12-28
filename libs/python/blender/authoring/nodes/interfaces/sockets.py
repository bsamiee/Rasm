"""Sockets a group declares, by socket class, by value type, or by the input of another node."""

from collections.abc import Iterable, Mapping
from contextlib import ExitStack
from enum import Enum
from functools import cache, partial
import math
from types import GenericAlias, MappingProxyType, UnionType
from typing import Annotated, Final, get_args, get_origin, Literal, Self, TypeAliasType, TypeIs, Union

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some, try_downcast
from expression.extra.result import catch
import msgspec.structs
import numpy

from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.structs import bpy_type
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.nodes.expressions.values import Expr, Input
from rasm.nodes.interfaces.items import MenuItem, MenuItems
from rasm.nodes.interfaces.socket_types import base_socket, declared_type, DefaultInput, StructureType
from rasm.nodes.settings.contents import EditorSettings
from rasm.nodes.settings.curves import EDITORS
from rasm.nodes.trees.declarations import writable_members
from rasm.nodes.trees.editing import new_group, new_node, tree_class
from rasm.nodes.trees.links import interface_sockets, socket_at
from rasm.records.faults import combined, Fault, Outcome, present
from rasm.records.fields import Identifier

# --- [VALUES] ---------------------------------------------------------------------------

SINGLE_MAX: Final = float(numpy.finfo(numpy.float32).max)
SINGLE_MIN: Final = float(numpy.finfo(numpy.float32).tiny)
"""Smallest number above 0 a GPU tells from it."""
CLASSED: Final = frozenset({"closure_type", "dimensions", "force_non_field", "is_panel_toggle", "select", "socket_type", "subtype"})
"""Members of an interface socket its class or its panel states, and those that only the interface list or an older Blender reads."""
RANGED: Final = frozenset({bpy.types.NodeSocketFloat, bpy.types.NodeSocketInt, bpy.types.NodeSocketVector, bpy.types.NodeSocketIntVector3D})
"""Classes whose interface socket holds a least and a most, as that of a color or a rotation does not. Those of a color stay with its declaration, which reads a value Blender rounded back by them."""

UNITS: Final[Mapping[object, type[bpy.types.NodeSocket]]] = MappingProxyType({
    "%": bpy.types.NodeSocketFloatPercentage,
    "Hz": bpy.types.NodeSocketFloatFrequency,
    "K": bpy.types.NodeSocketFloatColorTemperature,
    "kg": bpy.types.NodeSocketFloatMass,
    "m": bpy.types.NodeSocketFloatDistance,
    "nm": bpy.types.NodeSocketFloatWavelength,
    "rad": bpy.types.NodeSocketFloatAngle,
    "s": bpy.types.NodeSocketFloatTimeAbsolute,
    "um": bpy.types.NodeSocketFloatWavelengthUm,
})

VECTORS: Final[Mapping[tuple[type[bpy.types.NodeSocket], int], type[bpy.types.NodeSocket]]] = MappingProxyType({
    (bpy.types.NodeSocketFloat, 2): bpy.types.NodeSocketVector2D,
    (bpy.types.NodeSocketFloat, 3): bpy.types.NodeSocketVector,
    (bpy.types.NodeSocketFloat, 4): bpy.types.NodeSocketVector4D,
    (bpy.types.NodeSocketColor, 3): bpy.types.NodeSocketColor,
    (bpy.types.NodeSocketColor, 4): bpy.types.NodeSocketColor,
    (bpy.types.NodeSocketFloatAngle, 2): bpy.types.NodeSocketVectorEuler2D,
    (bpy.types.NodeSocketFloatAngle, 3): bpy.types.NodeSocketVectorEuler,
    (bpy.types.NodeSocketFloatAngle, 4): bpy.types.NodeSocketVectorEuler4D,
    (bpy.types.NodeSocketFloatDistance, 2): bpy.types.NodeSocketVectorTranslation2D,
    (bpy.types.NodeSocketFloatDistance, 3): bpy.types.NodeSocketVectorTranslation,
    (bpy.types.NodeSocketFloatDistance, 4): bpy.types.NodeSocketVectorTranslation4D,
    (bpy.types.NodeSocketFloatFactor, 2): bpy.types.NodeSocketVectorFactor2D,
    (bpy.types.NodeSocketFloatFactor, 3): bpy.types.NodeSocketVectorFactor,
    (bpy.types.NodeSocketFloatFactor, 4): bpy.types.NodeSocketVectorFactor4D,
    (bpy.types.NodeSocketInt, 2): bpy.types.NodeSocketIntVector2D,
    (bpy.types.NodeSocketInt, 3): bpy.types.NodeSocketIntVector3D,
})

# --- [TYPES] ----------------------------------------------------------------------------


class Fixed(msgspec.Struct, frozen=True):
    """Marks a value that shapes the graph itself (`Annotated[int, Fixed]`), so no panel shows a socket for it or for anything it holds."""


class Toggle(msgspec.Struct, frozen=True):
    """Marks the field of a record that is the checkbox of the record's own panel."""


type PanelToggle = Annotated[Input[bool], Toggle]


class NodeInput(msgspec.Struct, frozen=True, kw_only=True):
    """Input of a node class, whose declaration in Blender a socket takes in place of a stated class."""

    node: type[bpy.types.Node]
    input: str | int
    members: tuple[tuple[str, Value], ...] = ()

    @property
    def socket_type(self) -> type[bpy.types.NodeSocket]:
        """Socket class the node class states for the input, else the one Blender gives it under its members."""
        return (None if self.members else declared_type(self.node, self.input, output=False)) or _declared(self).refined

    def declared(self) -> Outcome["Socket"]:
        """Returns the socket Blender declares for the input, with its description, limits and default, read once per process."""
        return catch(_declared, exception=LookupError)(self).map_error(partial(Fault.of, BlenderReason.REFUSED, self.node, member=self.input))


class Socket(msgspec.Struct, frozen=True, kw_only=True):
    """Socket of a group, declared by a class or by the input of a node, with what it states over that declaration."""

    key: Identifier
    kind: type[bpy.types.NodeSocket] | NodeInput
    name: str | None = None
    description: str = ""
    min_value: float | None = None
    max_value: float | None = None
    usual: tuple[float, float] | None = None
    default_value: Value = None
    default_input: DefaultInput | None = None
    structure_type: StructureType | None = None
    hide_value: bool | None = None
    hide_in_modifier: bool | None = None
    always_expanded: bool | None = None
    optional_label: bool | None = None
    is_panel_toggle: bool | None = None
    menu_expanded: bool | None = None
    is_inspect_output: bool | None = None
    attribute_domain: str | None = None
    default_attribute_name: str | None = None
    items: tuple[MenuItem, ...] = ()
    settings: tuple[tuple[str, Value], ...] = ()
    control: EditorSettings | None = None

    @classmethod
    def of(cls, key: Identifier, annotation: object, default: object = None, /) -> Option[Self]:
        """Builds the socket of a value type, a union of one with types that connect to it, or a tuple of equal lanes, a socket class or `NodeInput` in its metadata stating the class.

        Limits and meaning come from its `msgspec.Meta`, as do its unit in the Unified Code for
        Units of Measure (`extra["unit"]`), the range it usually takes (`extra["usual"]`), and whether its
        three or four lanes are a color (`extra["color"]`), which a socket holds with an alpha.

        Returns:
            The socket, Nothing for a type no socket holds or a value marked `Fixed`.
        """
        members = value_types(annotation)
        entries = tuple(entry for kind, metadata in members for entry in (*metadata, kind))
        stated = next(filter(states_socket, entries), None)
        ports = {get_origin(kind) or kind: port for kind, metadata in members if (port := cls._typed(key, kind, metadata, stated)) is not None}
        port = ports.get(type(default)) or (next(iter(ports.values())) if len(ports) == 1 else cls._typed(key, stated, members[0][1], stated))
        opaque = (1.0,) if port is not None and port.kind is bpy.types.NodeSocketColor and isinstance(default, tuple) and len(default) == 3 else ()
        value = (
            MenuItem.of(default).name
            if isinstance(default, Enum)
            else (*default, *opaque)
            if isinstance(default, tuple)
            else default
            if isinstance(default, bool | int | float | str | IdName)
            else None
        )
        return NOTHING if port is None or Fixed in entries else Some(msgspec.structs.replace(port, default_value=value, control=try_downcast(EditorSettings, default)))

    @classmethod
    def _typed(cls, key: Identifier, kind: object, metadata: tuple[object, ...], stated: type[bpy.types.NodeSocket] | NodeInput | None, /, lanes: int = 0) -> Self | None:
        """Socket one value type gives under the metadata around it, None for a type no socket holds."""
        sides = get_args(kind) if get_origin(kind) is tuple and not lanes else ()
        if sides and sides.count(sides[0]) == len(sides):
            return next((port for held, settings in value_types(sides[0], metadata) if (port := cls._typed(key, held, settings, stated, len(sides))) is not None), None)

        metas = tuple(entry for entry in reversed(metadata) if isinstance(entry, msgspec.Meta))

        def limit(bounds: Iterable[tuple[float | None, float | None]], sign: int, /) -> float | None:
            """Nearest socket value satisfying every bound, including a decimal between adjacent floats."""
            found = ((bound * sign, excluded) for pair in bounds for excluded, bound in enumerate(pair) if bound is not None and abs(bound) < SINGLE_MAX)
            match max(found, default=None):
                case None:
                    return None
                case bound, excluded if kind is int:
                    return sign * (math.floor(bound) + 1 if excluded else math.ceil(bound))
                case bound, excluded if abs(bound) < SINGLE_MIN:
                    return sign * SINGLE_MIN if bound > 0.0 or (bound == 0.0 and excluded) else 0.0
                case bound, excluded:
                    near = float(numpy.float32(bound))
                    if near < bound or (near == bound and excluded):
                        near = float(numpy.nextafter(numpy.float32(near), numpy.float32(math.inf)))
                    return sign * near if abs(near) >= SINGLE_MIN else 0.0

        low = limit(((meta.ge, meta.gt) for meta in metas), 1)
        high = limit(((meta.le, meta.lt) for meta in metas), -1)
        extra = {name: value for meta in reversed(metas) for name, value in (meta.extra or {}).items()}
        unit, usual = extra.get("unit", "1"), extra.get("usual", (None, None))
        names = get_args(kind) if get_origin(kind) is Literal else ()
        named = tuple(MenuItem(name=name) for name in names) if all(isinstance(name, str) for name in names) else ()
        items = MenuItems.of(kind).items if isinstance(kind, type) and issubclass(kind, Enum) else named
        number = UNITS.get(unit, bpy.types.NodeSocketFloatFactor if (low, high) == (0.0, 1.0) else bpy.types.NodeSocketFloat)
        carriers = {bool: bpy.types.NodeSocketBool, int: bpy.types.NodeSocketInt, float: number, str: bpy.types.NodeSocketString}
        scalar = bpy.types.NodeSocketMenu if items else kind if states_socket(kind) else bpy.types.NodeSocketColor if extra.get("color") and lanes in {3, 4} else carriers.get(kind)
        shape = VECTORS.get((scalar, lanes)) or VECTORS.get((base_socket(scalar), lanes)) if lanes and scalar is not None and not isinstance(scalar, NodeInput) else scalar
        if shape is None:
            return None

        shown = stated or shape
        measured = "" if unit == "1" else f" {unit}"
        ranged = f"Usually {usual[0]:g} to {usual[1]:g}{measured}" if None not in usual else ""
        carried = shown in {UNITS.get(unit), VECTORS.get((UNITS.get(unit), lanes))}
        return cls(
            key=key,
            kind=shown,
            description=". ".join(filter(None, (meaning(metadata).removesuffix("."), ranged or ("" if carried or not measured else f"In{measured}")))),
            min_value=low,
            max_value=high,
            usual=None if None in usual else usual,
            items=items if shown is bpy.types.NodeSocketMenu else (),
        )

    @classmethod
    def read(cls, live: bpy.types.NodeTreeInterfaceSocket, key: Identifier, /) -> Outcome[Self]:
        """Reads an interface socket as it stands, with the curve or ramp it holds, a value it hides because it reads another input by that input alone."""
        held = {name: value for name, value in writable_members(live).items() if name not in CLASSED and value is not False}
        idle = "default_input" if held.get("default_input") == "VALUE" else "hide_value"
        stated = {name: value for name, value in held.items() if name in cls.__struct_fields__ and name != idle}
        settings = tuple((name, value) for name, value in held.items() if name not in cls.__struct_fields__)
        editor = EDITORS.get(live.closure_type) if isinstance(live, bpy.types.NodeTreeInterfaceSocketClosure) else None
        control = Ok(None) if editor is None else editor.read(live).map(lambda drawn: drawn)
        return combined(bpy_type(bpy.types.NodeSocket, live.bl_socket_idname), control).map(
            lambda kind, drawn: msgspec.structs.replace(cls(key=key, kind=kind, name=live.name, settings=settings, control=drawn), **stated)
        )

    @property
    def title(self) -> str:
        """Stated name, else the key's display name."""
        return bpy.path.display_name(self.key) if self.name is None else self.name

    @property
    def source(self) -> Option[NodeInput]:
        """Input the socket takes its declaration from, Nothing for a stated class."""
        return option.of_optional(try_downcast(NodeInput, self.kind))

    @property
    def refined(self) -> type[bpy.types.NodeSocket]:
        """Socket class with its subtype, that of the input it is declared by where it states none."""
        return self.kind.socket_type if isinstance(self.kind, NodeInput) else self.kind

    @property
    def base(self) -> type[bpy.types.NodeSocket]:
        """Base socket class an interface item takes as its socket type."""
        return base_socket(self.refined)

    @property
    def members(self) -> dict[str, Value]:
        """Interface members by path in write order: subtype, dimensions, finite bounds, default, and socket attributes."""
        kind = self.refined
        ranged = self.base in RANGED
        plain, limited = kind is self.base, ranged and (self.min_value is not None or self.max_value is not None)
        match NOTHING if plain and not limited else catch(kind.bl_rna.properties.__getitem__, exception=KeyError)("default_value").to_option():
            case Some(bpy.types.FloatProperty() | bpy.types.IntProperty() as prop):
                bounded = limited or prop.hard_min > -SINGLE_MAX or prop.hard_max < SINGLE_MAX
                native: dict[str, Value] = {
                    "subtype": None if plain or prop.subtype in {"NONE", "UNSIGNED"} else prop.subtype,
                    "dimensions": None if plain or not prop.is_array else prop.array_length,
                    "min_value": prop.hard_min if bounded else None,
                    "max_value": prop.hard_max if bounded else None,
                }
            case Some(bpy.types.StringProperty(subtype=subtype)):
                native = {"subtype": None if subtype == "NONE" else subtype}
            case _:
                native = {}
        implicit = {"closure_type": None if self.control is None else self.control.closure_type}
        apart = {"key", "kind", "name", "description", "usual", "items", "settings", "control", *(() if ranged else ("min_value", "max_value"))}
        declared = {name: value for name, value in msgspec.structs.asdict(self).items() if value is not None and name not in apart}
        return {name: value for name, value in (native | implicit | declared).items() if value is not None} | dict(self.settings)

    def resolved(self, declared: Mapping[NodeInput, "Socket"], /) -> "Socket":
        """Takes what the socket leaves open from the input it is declared by."""
        given = declared.get(self.kind) if isinstance(self.kind, NodeInput) else None
        if given is None:
            return self
        fields = ("description", "min_value", "max_value", "default_value", "default_input")
        return msgspec.structs.replace(self, kind=given.kind, **{name: getattr(given, name) for name in fields if getattr(self, name) in {None, ""}})


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def _declared(source: NodeInput, /) -> Socket:
    """Reads the interface socket Blender makes for a link into the input, in a scratch group removed at once, raising `LookupError` when refused so a later call reads it again."""

    def linked(tree: bpy.types.NodeTree, inlet: bpy.types.NodeGroupInput, target: bpy.types.NodeSocket, /) -> Outcome[bpy.types.NodeTreeInterfaceSocket]:
        made = bpy_call(source.node, tree.links.new, inlet.outputs[-1], target, handle_dynamic_sockets=True)
        return made.bind(lambda _: present(source.node, source.input, next(interface_sockets(tree), None)))

    with ExitStack() as scratch:

        def read(tree: bpy.types.NodeTree, /) -> Outcome[Socket]:
            scratch.callback(bpy.data.node_groups.remove, tree, do_unlink=False)
            target = new_node(tree, source.node).bind(lambda node: write(node, dict(source.members)).bind(lambda _: socket_at(node.inputs, source.input)))
            return combined(new_node(tree, bpy.types.NodeGroupInput), target).bind(partial(linked, tree)).bind(lambda socket: Socket.read(socket, str(source.input)))

        match new_group(tree_class(source.node), ".declaration").bind(read):
            case Ok(spec):
                return spec
            case Error(faults):
                raise LookupError("\n".join(fault.message for fault in faults))


def value_types(annotation: object, metadata: tuple[object, ...] = (), /) -> tuple[tuple[object, tuple[object, ...]], ...]:
    """Types a value may take beneath aliases and unions, each with the metadata on it and around it, innermost first."""
    origin, arguments = get_origin(annotation), get_args(annotation)
    match annotation if origin is None else origin:
        case TypeAliasType(__type_params__=parameters, __value__=value):
            given = arguments or tuple(parameter.__default__ for parameter in parameters)
            return value_types(get_args(GenericAlias(tuple, (*parameters, value))[given])[-1] if parameters else value, metadata)
        case _ if origin in {Annotated, Final}:
            return value_types(arguments[0], (*arguments[1:], *metadata))
        case _ if origin in {Union, UnionType}:
            return tuple(member for held in arguments for member in value_types(held, metadata))
        case _:
            return ((annotation, metadata),)


def takes_expression(annotation: object, /) -> bool:
    """Whether a value may be an expression as well."""
    return any(entry is Expr for kind, metadata in value_types(annotation) for entry in (kind, *metadata))


def states_socket(entry: object, /) -> TypeIs[type[bpy.types.NodeSocket] | NodeInput]:
    """Whether metadata names a socket class or the node input declaring one."""
    return isinstance(entry, NodeInput) or (isinstance(entry, type) and issubclass(entry, bpy.types.NodeSocket))


def meaning(metadata: tuple[object, ...], /) -> str:
    """Outermost description among metadata, empty without one."""
    return next((entry.description for entry in reversed(metadata) if isinstance(entry, msgspec.Meta) and entry.description is not None), "")


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Fixed", "NodeInput", "PanelToggle", "Socket", "value_types"]
