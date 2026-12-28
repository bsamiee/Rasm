"""A finish kept outside a scene, with the working space its colors were picked in."""

from functools import partial
from types import GenericAlias
from typing import final, Self

import bpy
from expression.extra.result import catch
import msgspec
import numpy
import PyOpenColorIO

from rasm.compositing.color.working_space import converted
from rasm.compositing.effects.catalog import EffectCatalog
from rasm.compositing.effects.declaration import Entry
from rasm.compositing.operations.blending import Blend
from rasm.compositing.stacks.layers import LayerStack, StackLayer
from rasm.records.faults import Fault, Outcome, Reason
from rasm.render.compositor_effects import Enabled

# --- [TYPES] ----------------------------------------------------------------------------


@final
class Look[T: LayerStack | StackLayer | Entry](msgspec.Struct, frozen=True, kw_only=True):
    """A stack, a layer or an effect with every value it holds, as a file or a preset keeps it.

    `working_space` is the interop ID of the colorspace its colors are in, linear Rec.709 unless stated.
    """

    content: T
    working_space: str = "lin_rec709_scene"

    @classmethod
    def of(cls, content: T, /) -> Self:
        """Keeps a finish as the open file holds it."""
        return cls(content=content, working_space=bpy.data.colorspace.working_space_interop_id)

    @staticmethod
    def form(catalog: EffectCatalog, content: type[T], /) -> GenericAlias:
        """Returns the type a decoder reads a look of a catalog's effects as."""
        return GenericAlias(Look, (GenericAlias(content, (catalog.form,)),))

    @classmethod
    def decode(cls, raw: bytes, catalog: EffectCatalog, content: type[T], /) -> Outcome[Self]:
        """Reads the JSON `encode` wrote, a fault for text no look of these effects has."""
        return catch(msgspec.json.Decoder(cls.form(catalog, content)).decode, exception=msgspec.DecodeError)(raw).map_error(partial(Fault.of, Reason.UNREADABLE, cls))

    def encode(self) -> bytes:
        """Writes the look as JSON that a caller can put inside a file of its own."""
        return msgspec.json.encode(self, order="deterministic")

    def converted(self) -> Outcome[T]:
        """Returns the finish with its colors in the working space of the open file."""
        return converted(self.content, self.working_space, bpy.data.colorspace.working_space_interop_id, PyOpenColorIO.GetCurrentConfig())

    def matches(self, content: T, /) -> Outcome[bool]:
        """Whether a finish read from the open file holds the values of the look, in the single precision Blender stores them with."""
        return self.converted().map(lambda own: _stored(own) == _stored(content))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _stored(content: LayerStack | StackLayer | Entry, /) -> object:
    """Values of a finish as Blender stores them, without the keys a stack gives and with what an entry leaves open filled in."""

    def filled(entry: Entry) -> Entry:
        return msgspec.structs.replace(entry, blend=entry.blend or Blend(), enables=frozenset(Enabled) if entry.enables is None else entry.enables)

    def held(value: object) -> object:
        match value:
            case float():
                return float(numpy.float32(value))
            case dict():
                return {name: held(inner) for name, inner in value.items() if name != "key"}
            case list() | tuple():
                return tuple(map(held, value))
            case _:
                return value

    layers = content.layers if isinstance(content, LayerStack) else (content,)
    return tuple(held(msgspec.to_builtins(filled(part) if isinstance(part, Entry) else msgspec.structs.replace(part, _effects=tuple(map(filled, part.effects))))) for part in layers)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Look"]
