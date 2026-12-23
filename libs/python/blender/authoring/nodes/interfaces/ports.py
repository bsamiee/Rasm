"""Group ports declared by socket type, annotation, or stock input."""

import builtins
from collections.abc import Iterable, Mapping
from enum import Enum, EnumType
from types import UnionType
from typing import Final, get_args, get_origin, Literal, Self, Union

import bpy
from expression import NOTHING, Option, option, Some, try_downcast
from expression.extra.result import catch
import msgspec.structs
import numpy
from typing_inspection.introspection import AnnotationSource, inspect_annotation

from rasm.datablocks.ids.marks import Key
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.values import Value
from rasm.nodes.interfaces.menus import MenuItem, MenuItems
from rasm.nodes.interfaces.sockets import base_socket, DefaultInput, StructureType
from rasm.nodes.interfaces.stock import StockInput, StockSpec, template_kind

# --- [VALUES] ---------------------------------------------------------------------------

SINGLE_MAX: Final = float(numpy.finfo(numpy.float32).max)

# --- [TYPES] ----------------------------------------------------------------------------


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

    @classmethod
    def of(cls, key: Key, annotation: object, default: Value | Enum = None, /, *, metadata: Iterable[object] = ()) -> Option[Self]:
        """Builds the socket a typed value declares, bounds and description from its `msgspec.Meta`, its class from a socket class or `StockInput` its `Annotated` metadata holds."""

        def bound(inclusive: float | None, exclusive: float | None) -> float | None:
            held = exclusive if inclusive is None else inclusive
            return held if held is None or abs(held) < SINGLE_MAX else None

        value: Value = MenuItem.of(default).name if isinstance(default, Enum) else default
        declared = inspect_annotation(annotation, annotation_source=AnnotationSource.ANY, unpack_type_aliases="eager")
        settings = (*declared.metadata, *metadata)
        metas = tuple(held for held in reversed(settings) if isinstance(held, msgspec.Meta))
        description = next((text for meta in metas if (text := (meta.extra_json_schema or {}).get("description", meta.description)) is not None), "")
        ge, gt, le, lt = (next((value for value in values if value is not None), None) for values in zip(*((meta.ge, meta.gt, meta.le, meta.lt) for meta in metas), (None, None, None, None)))
        stated = next((held for held in (*settings, declared.type) if isinstance(held, StockInput) or (isinstance(held, type) and issubclass(held, bpy.types.NodeSocket))), None)

        def socket(kind: type[bpy.types.NodeSocket] | StockInput, /, *, bounds: tuple[float | None, float | None] = (None, None), items: tuple[MenuItem, ...] = ()) -> Option[Self]:
            return Some(cls(key=key, kind=kind, description=description if isinstance(description, str) else "", default_value=value, min_value=bounds[0], max_value=bounds[1], items=items))

        origin = get_origin(declared.type)
        arguments = get_args(declared.type)
        match declared.type:
            case builtins.float if stated is None and ge == 0.0 and le == 1.0:
                return socket(bpy.types.NodeSocketFloatFactor)
            case builtins.float | builtins.int as scalar:
                kind = bpy.types.NodeSocketInt if scalar is int else bpy.types.NodeSocketFloat
                return socket(stated or kind, bounds=(bound(ge, gt), bound(le, lt)))
            case EnumType() as choices if stated in {None, bpy.types.NodeSocketMenu}:
                return socket(bpy.types.NodeSocketMenu, items=MenuItems.of(choices).items)
            case _ if origin is Literal and stated in {None, bpy.types.NodeSocketMenu} and all(isinstance(held, str) for held in arguments):
                return socket(bpy.types.NodeSocketMenu, items=tuple(MenuItem(name=held) for held in arguments))
            case _ if stated is not None:
                return socket(stated)
            case builtins.bool:
                return socket(bpy.types.NodeSocketBool)
            case builtins.str:
                return socket(bpy.types.NodeSocketString)
            case _ if origin in {Union, UnionType}:
                match tuple(port for kind in arguments for port in cls.of(key, kind, default, metadata=settings).to_list()):
                    case (port,):
                        return Some(port)
                    case _:
                        return cls.of(key, type(default), default, metadata=settings) if type(default) in arguments else NOTHING
            case _ if origin is tuple:
                parts = tuple(inspect_annotation(item, annotation_source=AnnotationSource.ANY, unpack_type_aliases="eager").type for item in arguments)
                vector = {
                    (float, 2): bpy.types.NodeSocketVector2D,
                    (float, 3): bpy.types.NodeSocketVector,
                    (float, 4): bpy.types.NodeSocketVector4D,
                    (int, 2): bpy.types.NodeSocketIntVector2D,
                    (int, 3): bpy.types.NodeSocketIntVector3D,
                }
                vector_kind = vector.get((parts[0], len(parts))) if parts and all(part is parts[0] for part in parts) else None
                return NOTHING if vector_kind is None else socket(vector_kind)
            case _:
                return NOTHING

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
        base = base_socket(kind)
        properties = kind.bl_rna.properties
        limited = self.min_value is not None or self.max_value is not None
        match catch(properties.__getitem__, exception=KeyError)("default_value").to_option() if kind is not base or limited else NOTHING:
            case Some(bpy.types.FloatProperty() | bpy.types.IntProperty() as prop):
                bounded = limited or prop.hard_min > -SINGLE_MAX or prop.hard_max < SINGLE_MAX
                subtype = None if kind is base or prop.subtype in {"NONE", "UNSIGNED"} else prop.subtype
                dimensions = prop.array_length if kind is not base and prop.is_array else None
                low, high = (prop.hard_min, prop.hard_max) if bounded else (None, None)
            case Some(bpy.types.StringProperty(subtype=value)):
                subtype, dimensions, low, high = None if value == "NONE" else value, None, None, None
            case _:
                subtype, dimensions, low, high = None, None, None, None
        overrides = {
            "min_value": low if self.min_value is None else self.min_value,
            "max_value": high if self.max_value is None else self.max_value,
            "hide_value": True if self.hide_value is None and self.default_input not in {None, "VALUE"} else self.hide_value,
        }
        return {
            (name,): value
            for name, value in {"subtype": subtype, "dimensions": dimensions, **msgspec.structs.asdict(self), **overrides}.items()
            if name not in {"key", "kind", "name", "description", "items", "settings"} and value is not None
        } | dict(self.settings)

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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Socket"]
