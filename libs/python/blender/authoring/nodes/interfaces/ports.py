"""Group ports declared by socket type, annotation, or stock input."""

from collections.abc import Mapping
from enum import Enum
from types import GenericAlias, MappingProxyType, UnionType
from typing import Annotated, Final, get_args, get_origin, Literal, Self, TypeAliasType, TypeIs, Union

import bpy
from expression import NOTHING, Option, option, Some, try_downcast
from expression.extra.result import catch
import msgspec.structs
import numpy

from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.values import Value
from rasm.nodes.graphs.content import Edited
from rasm.nodes.interfaces.menus import MenuItem, MenuItems
from rasm.nodes.interfaces.sockets import base_socket, DefaultInput, StructureType
from rasm.nodes.interfaces.stock import StockInput, StockSpec, template_kind
from rasm.records.fields import Identifier

# --- [VALUES] ---------------------------------------------------------------------------

SINGLE_MAX: Final = float(numpy.finfo(numpy.float32).max)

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


class Socket(msgspec.Struct, frozen=True, kw_only=True):
    """Interface socket with a native type or stock input and optional overrides."""

    key: Identifier
    kind: type[bpy.types.NodeSocket] | StockInput
    name: str | None = None
    description: str = ""
    min_value: float | None = None
    max_value: float | None = None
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
    settings: tuple[tuple[RnaPath, Value], ...] = ()
    control: Edited | None = None

    @classmethod
    def of(cls, key: Identifier, annotation: object, default: object = None, /) -> Option[Self]:
        """Builds the socket of a value type, a union of one with types that connect to it, or a tuple of equal lanes, a socket class or `StockInput` in its metadata stating the class.

        Limits and meaning come from its `msgspec.Meta`, as do its unit in the Unified Code for
        Units of Measure (`extra["unit"]`), its usual range (`extra["usual"]`), and whether its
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
        return NOTHING if port is None or Fixed in entries else Some(msgspec.structs.replace(port, default_value=value, control=try_downcast(Edited, default)))

    @classmethod
    def _typed(cls, key: Identifier, kind: object, metadata: tuple[object, ...], stated: type[bpy.types.NodeSocket] | StockInput | None, /, lanes: int = 0) -> Self | None:
        """Socket one value type gives under the metadata around it, None for a type no socket holds."""
        sides = get_args(kind) if get_origin(kind) is tuple and not lanes else ()
        if sides and sides.count(sides[0]) == len(sides):
            return next((port for held, settings in value_types(sides[0], metadata) if (port := cls._typed(key, held, settings, stated, len(sides))) is not None), None)

        metas = tuple(entry for entry in reversed(metadata) if isinstance(entry, msgspec.Meta))

        def limit(*bounds: float | None) -> float | None:
            return next((bound for bound in bounds if bound is not None and abs(bound) < SINGLE_MAX), None)

        low, high = limit(*(meta.ge for meta in metas), *(meta.gt for meta in metas)), limit(*(meta.le for meta in metas), *(meta.lt for meta in metas))
        extra = {name: value for meta in reversed(metas) for name, value in (meta.extra or {}).items()}
        unit, usual = extra.get("unit", "1"), extra.get("usual", (None, None))
        names = get_args(kind) if get_origin(kind) is Literal else ()
        named = tuple(MenuItem(name=name) for name in names) if all(isinstance(name, str) for name in names) else ()
        items = MenuItems.of(kind).items if isinstance(kind, type) and issubclass(kind, Enum) else named
        number = UNITS.get(unit, bpy.types.NodeSocketFloatFactor if (low, high) == (0.0, 1.0) else bpy.types.NodeSocketFloat)
        carriers = {bool: bpy.types.NodeSocketBool, int: bpy.types.NodeSocketInt, float: number, str: bpy.types.NodeSocketString}
        scalar = bpy.types.NodeSocketMenu if items else kind if states_socket(kind) else bpy.types.NodeSocketColor if extra.get("color") and lanes in {3, 4} else carriers.get(kind)
        shape = VECTORS.get((scalar, lanes)) or VECTORS.get((base_socket(scalar), lanes)) if lanes and scalar is not None and not isinstance(scalar, StockInput) else scalar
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
            items=items if shown is bpy.types.NodeSocketMenu else (),
        )

    @property
    def title(self) -> str:
        """Stated name, else the key's display name."""
        return bpy.path.display_name(self.key) if self.name is None else self.name

    @property
    def stock(self) -> Option[StockInput]:
        """Stock node input the socket takes its declaration from, Nothing for a stated class."""
        return option.of_optional(try_downcast(StockInput, self.kind))

    @property
    def refined(self) -> type[bpy.types.NodeSocket]:
        """Concrete socket class or static template type before resolution."""
        return template_kind(self.kind) if isinstance(self.kind, StockInput) else self.kind

    @property
    def base(self) -> type[bpy.types.NodeSocket]:
        """Base socket class an interface item takes as its socket type."""
        return base_socket(self.refined)

    @property
    def members(self) -> dict[RnaPath, Value]:
        """Interface members by path in write order: subtype, dimensions, finite bounds, default, and socket attributes."""
        kind = self.refined
        plain, limited = kind is self.base, self.min_value is not None or self.max_value is not None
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
        implicit = {"closure_type": None if self.control is None else self.control.closure_type, "hide_value": True if self.default_input not in {None, "VALUE"} else None}
        declared = {name: value for name, value in msgspec.structs.asdict(self).items() if value is not None and name not in {"key", "kind", "name", "description", "items", "settings", "control"}}
        return {(name,): value for name, value in (native | implicit | declared).items() if value is not None} | dict(self.settings)

    def resolved(self, specs: Mapping[StockInput, StockSpec], /) -> "Socket":
        """Applies native defaults to the socket while preserving explicit overrides."""
        spec = specs.get(self.kind) if isinstance(self.kind, StockInput) else None
        return (
            self
            if spec is None
            else msgspec.structs.replace(
                self,
                kind=spec.kind,
                description=self.description or spec.description,
                min_value=spec.min_value if self.min_value is None else self.min_value,
                max_value=spec.max_value if self.max_value is None else self.max_value,
                default_value=spec.default_value if self.default_value is None else self.default_value,
            )
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def value_types(annotation: object, metadata: tuple[object, ...] = (), /) -> tuple[tuple[object, tuple[object, ...]], ...]:
    """Types a value may take beneath aliases and unions, each with the metadata on it and around it, innermost first."""
    origin, arguments = get_origin(annotation), get_args(annotation)
    match annotation if origin is None else origin:
        case TypeAliasType(__type_params__=parameters, __value__=value):
            return value_types(get_args(GenericAlias(tuple, (*parameters, value))[arguments])[-1] if arguments else value, metadata)
        case _ if origin is Annotated:
            return value_types(arguments[0], (*arguments[1:], *metadata))
        case _ if origin in {Union, UnionType}:
            return tuple(member for held in arguments for member in value_types(held, metadata))
        case _:
            return ((annotation, metadata),)


def states_socket(entry: object, /) -> TypeIs[type[bpy.types.NodeSocket] | StockInput]:
    """Whether metadata names a socket class or the stock input declaring one."""
    return isinstance(entry, StockInput) or (isinstance(entry, type) and issubclass(entry, bpy.types.NodeSocket))


def meaning(metadata: tuple[object, ...], /) -> str:
    """Outermost description among metadata, empty without one."""
    return next((entry.description for entry in reversed(metadata) if isinstance(entry, msgspec.Meta) and entry.description is not None), "")


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Fixed", "Socket"]
