"""Freestyle settings, line sets, and line styles of a view layer as one preset value, copied across used layers."""

from collections.abc import Callable, Iterable, Mapping
from functools import partial
import itertools
import operator
from typing import ClassVar, Final

import bpy
from expression import Error, Ok, option, Some
from expression.extra.result import catch
import msgspec

from rasm.records.faults import accumulated, combined, Fault, joined, Outcome, Reason
from rasm.records.fields import Name

from ...commands.operators import Answer, Call, Empty, Operator
from ...data.ids.ownership import Ownership, Saved
from ...data.lifecycle.identity import Identity
from ...data.lifecycle.registration import Acquisitions
from ...data.rna.descriptors import Descriptor
from ...data.rna.paths import rooted
from ...data.rna.snapshots import Applied, Snapshot
from ...errors import HostReason
from ...settings.presets import Preset
from ...ui.layout.presets import Listing
from ...ui.layout.rows import ConditionalRow, OperatorButton, realized, RowDraw
from ...ui.layout.sections import Section
from .passes import layer_listing, spread, used

# --- [CONSTANTS] ------------------------------------------------------------------------

SETTINGS, LINESET = (
    Descriptor.saved(kind, lambda prop: not prop.is_readonly and not (isinstance(prop, bpy.types.PointerProperty) and isinstance(prop.fixed_type, bpy.types.FreestyleLineStyle)))
    for kind in (bpy.types.FreestyleSettings, bpy.types.FreestyleLineSet)
)
STACKS: Final = tuple(
    prop.identifier for prop in bpy.types.FreestyleLineStyle.bl_rna.properties if isinstance(prop, bpy.types.CollectionProperty) and isinstance(prop.fixed_type, bpy.types.LineStyleModifier)
)

# --- [MODELS] ---------------------------------------------------------------------------


class StyleModifier(msgspec.Struct, frozen=True, kw_only=True):
    """Line style stack modifier."""

    name: Name
    kind: str


class LineSet(msgspec.Struct, frozen=True, kw_only=True):
    """Line set values with its line style's values and modifiers per stack identifier."""

    name: Name
    values: Snapshot
    style: Snapshot | None = None
    modifiers: Mapping[str, tuple[StyleModifier, ...]] = msgspec.field(default_factory=dict)


class Freestyle(msgspec.Struct, frozen=True, kw_only=True):
    """Freestyle settings and line sets of one view layer."""

    settings: Snapshot
    linesets: tuple[LineSet, ...] = ()


class FreestyleRow(ConditionalRow, frozen=True):
    """Row of Freestyle presets and copy button."""

    preset: ClassVar[Preset[Freestyle]] = Preset(key="freestyle", decoder=msgspec.json.Decoder(Freestyle))
    ownership: ClassVar[Ownership[bpy.types.FreestyleLineStyle]] = Ownership(kind=bpy.types.FreestyleLineStyle, key="linestyle", saved=Saved.USED, single=False)

    def listing(self, identity: Identity) -> Listing[Freestyle]:
        """Returns Freestyle presets over the context layer, applied to every used layer."""
        return layer_listing(self.preset, captured, operator.eq, partial(applied, identity))

    def drawn(self, identity: Identity) -> Outcome[RowDraw]:
        """Draws preset listing and copy button."""
        return realized((self.listing(identity), OperatorButton(target=freestyle_copy)), identity)

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Returns preset listing, copy operator, and line style ownership."""
        return self.listing(identity), freestyle_copy, self.ownership


# --- [OPERATIONS] -----------------------------------------------------------------------


def captured(layer: bpy.types.ViewLayer) -> Outcome[Freestyle]:
    """Captures layer Freestyle settings and line sets in layer order."""
    settings = layer.freestyle_settings

    def lineset(held: bpy.types.FreestyleLineSet) -> Outcome[LineSet]:
        match option.of_optional(held.linestyle):
            case Some(linestyle):
                modifiers = {stack: tuple(StyleModifier(name=item.name, kind=item.type) for item in getattr(linestyle, stack)) for stack in STACKS}
                return combined(lambda capture, style: LineSet(name=held.name, values=capture, style=style, modifiers=modifiers), Snapshot.capture(held, Some(LINESET)), Snapshot.capture(linestyle))
            case _:
                return Snapshot.capture(held, Some(LINESET)).map(lambda values: LineSet(name=held.name, values=values))

    return combined(lambda capture, linesets: Freestyle(settings=capture, linesets=linesets), Snapshot.capture(settings, Some(SETTINGS)), accumulated(map(lineset, settings.linesets)))


def applied(identity: Identity, freestyle: Freestyle, layer: bpy.types.ViewLayer) -> Outcome[Applied]:
    """Writes Freestyle settings onto layer, then reconciles line sets by name in order, each line style's modifier stacks by name and type."""

    def kept[H, W](held: Iterable[H], wanted: Iterable[W], same: Callable[[H, W], bool]) -> int:
        return sum(1 for _ in itertools.takewhile(lambda pair: same(*pair), zip(held, wanted)))

    linesets = layer.freestyle_settings.linesets
    wanted = tuple(row.name for row in freestyle.linesets)
    prefix = wanted[: kept((held.name for held in linesets), wanted, operator.eq)]
    ownership = FreestyleRow.ownership

    def stacked(row: LineSet, style: bpy.types.FreestyleLineStyle, identifier: str) -> Outcome[None]:
        held = getattr(style, identifier)
        desired = row.modifiers.get(identifier, ())
        count = kept(held, desired, lambda modifier, modified: (modifier.name, modifier.type) == (modified.name, modified.kind))

        def removed(modifier: bpy.types.LineStyleModifier) -> Outcome[None]:
            return catch(held.remove, exception=RuntimeError)(modifier).map(lambda _: None).map_error(partial(Fault.of, HostReason.REFUSED, style))

        def added(modifier: StyleModifier) -> Outcome[None]:
            try:
                held.new(name=modifier.name, type=modifier.kind)
            except TypeError as error:
                return Error(Fault.of(Reason.OUTSIDE, f"{style!r}.{identifier}", error))
            except RuntimeError as error:
                return Error(Fault.of(HostReason.REFUSED, f"{style!r}.{identifier}", error))
            return Ok(None)

        return accumulated(map(removed, tuple(held)[count:])).bind(lambda _: accumulated(map(added, desired[count:]))).map(lambda _: None)

    def built(row: LineSet) -> Outcome[Applied]:
        found: bpy.types.FreestyleLineSet | None = linesets.get(row.name)
        match (found, row.style):
            case (_, None):
                held = found if found is not None else linesets.new(row.name)
                part = row.values.apply(held)
                return part.outcome.map(lambda _: part)
            case (None, row_style):
                held = linesets.new(row.name)
                held.linestyle.name = f"{layer.name} {row.name}"
                style = ownership.owned(identity, held.linestyle)
            case (held, row_style):
                match option.of_optional(held.linestyle):
                    case Some(current) if current.is_editable and ownership.marked(identity, current).is_some() and current.users == 1:
                        style = Ok(current)
                    case _:
                        style = ownership.created(identity, bpy.data.linestyles.new, f"{layer.name} {row.name}")

        def written(owned: bpy.types.FreestyleLineStyle) -> Outcome[Applied]:
            def finished() -> Outcome[Applied]:
                parts = (row_style.apply(owned), row.values.apply(held))
                return accumulated(part.outcome for part in parts).map(lambda _: Applied.join(parts))

            held.linestyle = owned
            return accumulated(stacked(row, owned, identifier) for identifier in STACKS).bind(lambda _: finished())

        return style.bind(written)

    def removed(held: bpy.types.FreestyleLineSet) -> Outcome[None]:
        return catch(linesets.remove, exception=RuntimeError)(held).map_error(partial(Fault.of, HostReason.REFUSED, layer.freestyle_settings))

    first = freestyle.settings.apply(layer.freestyle_settings)
    return (
        first.outcome
        .bind(lambda _: accumulated(removed(held) for held in tuple(linesets) if held.name not in prefix))
        .bind(lambda _: accumulated(map(built, freestyle.linesets)))
        .map(lambda parts: Applied.join((first, *parts)))
    )


@Operator.of(Empty)
def freestyle_copy(call: Call[Empty]) -> Outcome[Answer]:
    """Copy active layer Freestyle settings and line sets to other used layers."""
    return joined(
        lambda scene, view_layer: captured(view_layer).bind(
            lambda value: spread(
                value, tuple(layer for layer in used(scene) if layer != view_layer), captured, operator.eq, partial(applied, call.identity), "Used view layers match Freestyle settings"
            )
        ),
        rooted(bpy.types.Scene, call.context),
        rooted(bpy.types.ViewLayer, call.context),
    )


# --- [COMPOSITION] ----------------------------------------------------------------------

FREESTYLE: Final = Section(key="freestyle", rows=(FreestyleRow(),))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FREESTYLE", "freestyle_copy"]
