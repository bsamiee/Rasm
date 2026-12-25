"""Group ports declared by socket type, annotation, or stock input."""

import builtins
from collections.abc import Iterable, Mapping
from enum import Enum, EnumType
from types import MappingProxyType, UnionType
from typing import Final, get_args, get_origin, Literal, Self, Union

import bpy
from expression import NOTHING, Option, option, Some, try_downcast
from expression.extra.result import catch
import msgspec.structs
import numpy
from typing_inspection.introspection import AnnotationSource, inspect_annotation

from rasm.datablocks.ids.marks import Key
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.values import Value
from rasm.nodes.graphs.content import Edited
from rasm.nodes.interfaces.menus import MenuItem, MenuItems
from rasm.nodes.interfaces.sockets import base_socket, DefaultInput, StructureType
from rasm.nodes.interfaces.stock import StockInput, StockSpec, template_kind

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
    (bpy.types.NodeSocketFloatAngle, 3): bpy.types.NodeSocketVectorEuler,
    (bpy.types.NodeSocketFloatDistance, 2): bpy.types.NodeSocketVectorTranslation2D,
    (bpy.types.NodeSocketFloatDistance, 3): bpy.types.NodeSocketVectorTranslation,
    (bpy.types.NodeSocketFloatFactor, 2): bpy.types.NodeSocketVectorFactor2D,
    (bpy.types.NodeSocketFloatFactor, 3): bpy.types.NodeSocketVectorFactor,
    (bpy.types.NodeSocketFloatFactor, 4): bpy.types.NodeSocketVectorFactor4D,
    (bpy.types.NodeSocketInt, 2): bpy.types.NodeSocketIntVector2D,
    (bpy.types.NodeSocketInt, 3): bpy.types.NodeSocketIntVector3D,
})

# --- [TYPES] ----------------------------------------------------------------------------


class Fixed(msgspec.Struct, frozen=True):
    """Marks a field whose value shapes the graph itself (`Annotated[int, Fixed]`), so its panel shows no socket for it."""


class Socket(msgspec.Struct, frozen=True, kw_only=True):
    """Interface socket with a native type or stock input and optional overrides."""

    key: Key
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
    def of(cls, key: Key, annotation: object, default: object = None, /, *, metadata: Iterable[object] = ()) -> Option[Self]:
        """Builds the socket a typed value declares, its value type a class, a union of one with types that connect to it, or a tuple of equal lanes.

        Limits, meaning, unit (`extra["unit"]` in the Unified Code for Units of Measure) and
        usual range (`extra["usual"]`) come from its `msgspec.Meta`. A socket class or
        `StockInput` in its metadata states the class in place of the one its type gives.
        """
        members = union_members(annotation, tuple(metadata))
        held = tuple(entry for kind, settings in members for entry in (*settings, kind))
        stated = next((entry for entry in held if isinstance(entry, StockInput) or (isinstance(entry, type) and issubclass(entry, bpy.types.NodeSocket))), None)
        ports = tuple((get_origin(kind) or kind, port) for kind, settings in members for port in cls._typed(key, kind, settings).to_list())
        typed = next((port for kind, port in ports if len(ports) == 1 or kind is type(default)), None)
        if any(entry is Fixed for entry in held) or (typed is None and stated is None):
            return NOTHING
        port = cls._described(key, members[0][1]) if typed is None else typed
        value = MenuItem.of(default).name if isinstance(default, Enum) else default if isinstance(default, bool | int | float | str | tuple | IdName) else None
        return Some(
            msgspec.structs.replace(
                port,
                kind=stated or port.kind,
                items=port.items if stated in {None, bpy.types.NodeSocketMenu} else (),
                default_value=value,
                control=default if isinstance(default, Edited) else None,
            )
        )

    @classmethod
    def _typed(cls, key: Key, kind: object, settings: tuple[object, ...], /) -> Option[Self]:
        """Socket a value type gives by itself."""
        port = cls._described(key, settings)
        choices, lanes = get_args(kind) if get_origin(kind) is Literal else (), get_args(kind) if get_origin(kind) is tuple else ()
        items: tuple[MenuItem, ...] = ()
        shape: type[bpy.types.NodeSocket] | None
        match kind:
            case builtins.bool:
                shape = bpy.types.NodeSocketBool
            case builtins.int:
                shape = bpy.types.NodeSocketInt
            case builtins.float:
                unit = next((code for meta in described_by(settings) if (code := (meta.extra or {}).get("unit")) is not None), None)
                shape = UNITS.get(unit, bpy.types.NodeSocketFloatFactor if (port.min_value, port.max_value) == (0.0, 1.0) else bpy.types.NodeSocketFloat)
            case builtins.str:
                shape = bpy.types.NodeSocketString
            case EnumType():
                shape, items = bpy.types.NodeSocketMenu, MenuItems.of(kind).items
            case _ if choices and all(isinstance(choice, str) for choice in choices):
                shape, items = bpy.types.NodeSocketMenu, tuple(MenuItem(name=choice) for choice in choices)
            case _ if lanes and Ellipsis not in lanes:
                match tuple(dict.fromkeys(cls.of(key, lane, metadata=described_by(settings)[::-1]) for lane in lanes)):
                    case (Some(some=lane),):
                        port, shape = lane, VECTORS.get((lane.refined, len(lanes))) or VECTORS.get((lane.base, len(lanes)))
                    case _:
                        shape = None
            case _:
                shape = None
        return NOTHING if shape is None else Some(msgspec.structs.replace(port, kind=shape, items=items))

    @classmethod
    def _described(cls, key: Key, settings: tuple[object, ...], /) -> Self:
        """Float socket with the limits and meaning its metadata states, the outermost first."""
        metas = described_by(settings)

        def limit(*stated: float | None) -> float | None:
            return next((bound for bound in stated if bound is not None and abs(bound) < SINGLE_MAX), None)

        extra = {name: value for meta in reversed(metas) for name, value in (meta.extra or {}).items()}
        unit, (low, high) = extra.get("unit", "1"), extra.get("usual", (None, None))
        measured = "" if unit == "1" else f" {unit}"
        meaning = next((text for meta in metas if (text := (meta.extra_json_schema or {}).get("description", meta.description)) is not None), "")
        usual = f"Usually {low:g} to {high:g}{measured}" if low is not None and high is not None else f"In{measured}" if measured and unit not in UNITS else ""
        return cls(
            key=key,
            kind=bpy.types.NodeSocketFloat,
            description=". ".join(filter(None, (str(meaning).removesuffix("."), usual))),
            min_value=limit(*(meta.ge for meta in metas), *(meta.gt for meta in metas)),
            max_value=limit(*(meta.le for meta in metas), *(meta.lt for meta in metas)),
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
        plain, limited = kind is base_socket(kind), self.min_value is not None or self.max_value is not None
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
        match specs.get(self.kind) if isinstance(self.kind, StockInput) else None:
            case StockSpec() as spec:
                return msgspec.structs.replace(
                    self,
                    kind=spec.kind,
                    description=self.description or spec.description,
                    min_value=spec.min_value if self.min_value is None else self.min_value,
                    max_value=spec.max_value if self.max_value is None else self.max_value,
                    default_value=spec.default_value if self.default_value is None else self.default_value,
                )
            case None:
                return self


# --- [OPERATIONS] -----------------------------------------------------------------------


def union_members(annotation: object, metadata: tuple[object, ...] = (), /) -> tuple[tuple[object, tuple[object, ...]], ...]:
    """Types a value may take beneath aliases and unions, each with the metadata on it and around it, innermost first."""
    declared = inspect_annotation(annotation, annotation_source=AnnotationSource.ANY, unpack_type_aliases="eager")
    settings = (*declared.metadata, *metadata)
    return (
        tuple(member for held in get_args(declared.type) for member in union_members(held, settings)) if get_origin(declared.type) in {Union, UnionType} else ((declared.type, settings),)
    )


def described_by(settings: tuple[object, ...], /) -> tuple[msgspec.Meta, ...]:
    """Constraints and descriptions among metadata, outermost first."""
    return tuple(held for held in reversed(settings) if isinstance(held, msgspec.Meta))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Fixed", "Socket"]
