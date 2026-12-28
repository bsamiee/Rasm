"""Freestyle settings, line sets, and line styles of a view layer as one value."""

from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack
from functools import partial
import itertools
from typing import Final, Self

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.writes import WriteReport, written
from rasm.datablocks.snapshots.records import Snapshot
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Name
from rasm.records.transactions import commit, remove_on_exit

# --- [VALUES] ---------------------------------------------------------------------------

SETTINGS, LINESET = (
    Descriptor.saved(kind, lambda prop: not prop.is_readonly and not (isinstance(prop, bpy.types.PointerProperty) and isinstance(prop.fixed_type, bpy.types.FreestyleLineStyle)))
    for kind in (bpy.types.FreestyleSettings, bpy.types.FreestyleLineSet)
)
LINE_STYLES: Final = Ownership(kind=bpy.types.FreestyleLineStyle, key="linestyle", persistence=Persistence.USED, single=False)
STACKS: Final = tuple(
    prop.identifier for prop in bpy.types.FreestyleLineStyle.bl_rna.properties if isinstance(prop, bpy.types.CollectionProperty) and isinstance(prop.fixed_type, bpy.types.LineStyleModifier)
)

# --- [TYPES] ----------------------------------------------------------------------------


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

    @classmethod
    def read(cls, layer: bpy.types.ViewLayer, /) -> Outcome[Self]:
        """Reads the settings of a layer and its line sets in order."""
        settings = layer.freestyle_settings

        def lineset(held: bpy.types.FreestyleLineSet) -> Outcome[LineSet]:
            match option.of_optional(held.linestyle):
                case Some(linestyle):
                    modifiers = {stack: tuple(StyleModifier(name=item.name, kind=item.type) for item in getattr(linestyle, stack)) for stack in STACKS}
                    return combined(Snapshot.capture(held, Some(LINESET)), Snapshot.capture(linestyle)).map(
                        lambda capture, style: LineSet(name=held.name, values=capture, style=style, modifiers=modifiers)
                    )
                case _:
                    return Snapshot.capture(held, Some(LINESET)).map(lambda values: LineSet(name=held.name, values=values))

        return combined(Snapshot.capture(settings, Some(SETTINGS)), accumulated(map(lineset, settings.linesets))).map(lambda capture, linesets: cls(settings=capture, linesets=linesets))

    def write(self, layer: bpy.types.ViewLayer, namespace: str, /) -> Outcome[WriteReport]:
        """Writes the settings onto a layer and makes its line sets these, matched by name in order.

        A line style another layer or a library also uses stays as it is, and the layer gets one of its own under the namespace. A fault takes back the line sets and styles it added.

        Returns:
            What was written, or the fault of the first setting, line set or style Blender refused.
        """
        settings = layer.freestyle_settings
        linesets = settings.linesets
        first = self.settings.apply(settings)

        def stacked(style: bpy.types.FreestyleLineStyle, identifier: str, wanted: tuple[StyleModifier, ...]) -> Outcome[None]:
            held = getattr(style, identifier)

            def dropped(modifier: bpy.types.LineStyleModifier) -> Outcome[None]:
                return catch(held.remove, exception=RuntimeError)(modifier).map(lambda _: None).map_error(partial(Fault.of, BlenderReason.REFUSED, style))

            def added(item: Option[bpy.types.LineStyleModifier], modifier: StyleModifier) -> Outcome[None]:
                if item.is_some():
                    return Ok(None)
                try:
                    held.new(name=modifier.name, type=modifier.kind)
                except TypeError as error:
                    return Error(Fault.of(Reason.OUTSIDE, f"{style!r}.{identifier}", error))
                except RuntimeError as error:
                    return Error(Fault.of(BlenderReason.REFUSED, f"{style!r}.{identifier}", error))
                return Ok(None)

            return _reconciled(held, wanted, lambda item, row: (item.name, item.type) == (row.name, row.kind), dropped, added).map(lambda _: None)

        with ExitStack() as rollback:

            def created(row: LineSet) -> Outcome[bpy.types.FreestyleLineSet]:
                made = catch(linesets.new, exception=RuntimeError)(row.name).map_error(partial(Fault.of, BlenderReason.REFUSED, settings))
                return remove_on_exit(rollback, linesets.remove, made)

            def removed(held: bpy.types.FreestyleLineSet) -> Outcome[None]:
                return catch(linesets.remove, exception=RuntimeError)(held).map_error(partial(Fault.of, BlenderReason.REFUSED, settings))

            def styled(held: bpy.types.FreestyleLineSet, row: LineSet, *, fresh: bool) -> Outcome[WriteReport]:
                style = row.style
                if style is None:
                    values = row.values.apply(held)
                    return values.outcome.map(lambda _: values)

                current = held.linestyle

                def filled(block: bpy.types.FreestyleLineStyle) -> Outcome[WriteReport]:
                    def attached(_: tuple[None, ...]) -> Outcome[WriteReport]:
                        result = WriteReport.join((style.apply(block), row.values.apply(held)))
                        return (
                            result.outcome
                            .bind(lambda _: written(held, ("linestyle",), block))
                            .map(lambda prior: prior.map(lambda _: rollback.callback(setattr, held, "linestyle", current)))
                            .map(lambda _: result)
                        )

                    return accumulated(stacked(block, identifier, row.modifiers.get(identifier, ())) for identifier in STACKS).bind(attached)

                name = f"{layer.name} {row.name}"
                match current:
                    case bpy.types.FreestyleLineStyle(is_editable=True, users=1) if fresh:
                        current.name = name
                        return LINE_STYLES.adopt(namespace, current, scope=Some(rollback)).bind(filled)
                    case bpy.types.FreestyleLineStyle(is_editable=True, users=1) if LINE_STYLES.tag(namespace, current).is_some():
                        return filled(current)
                    case _:
                        return LINE_STYLES.acquire(
                            namespace, lambda: catch(bpy.data.linestyles.new, exception=RuntimeError)(name).map_error(partial(Fault.of, BlenderReason.REFUSED, held)), scope=Some(rollback)
                        ).bind(filled)

            def configured(held: Option[bpy.types.FreestyleLineSet], row: LineSet) -> Outcome[WriteReport]:
                return held.map(Ok).default_with(lambda: created(row)).bind(lambda item: styled(item, row, fresh=held.is_none()))

            result = first.outcome.bind(lambda _: _reconciled(linesets, self.linesets, lambda held, row: held.name == row.name, removed, configured))
            return commit(result.map(lambda parts: WriteReport.join((first, *parts))), rollback)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _reconciled[H, W, T](
    held: Iterable[H], wanted: tuple[W, ...], same: Callable[[H, W], bool], remove: Callable[[H], Outcome[None]], apply: Callable[[Option[H], W], Outcome[T]]
) -> Outcome[tuple[T, ...]]:
    live = tuple(held)
    count = sum(1 for _ in itertools.takewhile(lambda pair: same(*pair), zip(live, wanted)))
    rows = itertools.chain(map(Some, live[:count]), itertools.repeat(NOTHING))
    return accumulated(map(remove, live[count:])).bind(lambda _: accumulated(map(apply, rows, wanted)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Freestyle", "LineSet", "StyleModifier"]
