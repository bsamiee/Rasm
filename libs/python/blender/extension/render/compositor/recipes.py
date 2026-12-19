"""Valued structures shared by entry recipes and stack presets, each entry's record, input values, and enables captured in stack order, and sparse recipes merged into a scene's entries."""

from collections.abc import Mapping
from contextlib import ExitStack
from types import MappingProxyType
from typing import final

import bpy
from expression import Error, Ok, Option, option, Some
import msgspec

from rasm.records.faults import accumulated, combined, Fault, joined, Outcome, paired
from rasm.records.fields import Name

from ...data.ids.ownership import retained
from ...data.lifecycle.identity import Identity, Key
from ...data.rna.descriptors import Descriptor
from ...data.rna.paths import rna
from ...data.rna.snapshots import Snapshot
from ...errors import HostReason
from .catalog import OfferedEffects
from .effects import CompositorEffect, Entry
from .entries import Enabled, keeping_active, relocated
from .holds import hold
from .inputs import captured, rebased, regrouped, restored

# --- [MODELS] ---------------------------------------------------------------------------


@final
class Valued[T](msgspec.Struct, frozen=True, omit_defaults=True, rename={"_structure": "structure"}):
    """Stack, layer, or entry structure with group input values captured at item keys under its prefix and evaluations enabling it."""

    _structure: T
    values: Snapshot | None = None
    prefix: Key = ""
    enables: frozenset[Enabled] = frozenset(Enabled)

    @property
    def structure(self) -> T:
        """Structure associated with the captured inputs and enable flags."""
        return self._structure

    @property
    def captured(self) -> Option[Snapshot]:
        """Captured input values, absent on a stock preset."""
        return option.of_optional(self.values)

    def rebased(self, prefix: Key) -> Option[Snapshot]:
        """Returns the captured values at the item keys under `prefix` in place of their own."""
        return self.captured.map(lambda values: rebased(values, (self.prefix, prefix)))


# --- [OPERATIONS] -----------------------------------------------------------------------


def recorded(rows: OfferedEffects, identity: Identity, scene: bpy.types.Scene) -> Outcome[dict[Name, Valued[Entry]]]:
    """Reads owned entry records, input values, and enables by name in stack order."""
    return accumulated(
        combined(
            lambda structure, values: (held.entry.name, Valued(structure, values=values, enables=frozenset(enabled for enabled in Enabled if enabled.descriptor.read(held.entry) is True))),
            held.row.read(identity, held.entry),
            captured(identity, held.entry),
        )
        for held in rows.owned(identity, scene)
    ).map(dict[Name, Valued[Entry]])


def applied(
    rows: OfferedEffects,
    identity: Identity,
    scene: bpy.types.Scene,
    recipe: Mapping[Name, Valued[Entry]],
    *,
    locked: frozenset[Name] = frozenset(),
    fields: Mapping[Name, frozenset[Key]] = MappingProxyType({}),
) -> Outcome[None]:
    """Applies sparse named records, keeping locked, unlisted, and user entries, the active entry kept active."""

    def merged(current: Mapping[Name, Valued[Entry]]) -> Outcome[None]:
        desired = projected(current, recipe, locked=locked, fields=fields)
        requested = {name: desired[name] for name in recipe if name not in locked}
        native = {entry.name: entry for entry in scene.compositor_effects}
        kinds = frozenset(type(val.structure.record) for val in desired.values())
        retired = tuple(dict.fromkeys(type(val.structure.record) for val in current.values() if type(val.structure.record) not in kinds))

        def write(offered: tuple[CompositorEffect, ...], restores: tuple[CompositorEffect, ...], rollback: ExitStack) -> Outcome[None]:
            order = tuple(native.values())

            def written_entry(name: Name, val: Valued[Entry], row: CompositorEffect) -> Outcome[tuple[bpy.types.SceneCompositorEffect, CompositorEffect]]:
                def revising(entry: bpy.types.SceneCompositorEffect) -> Outcome[bpy.types.SceneCompositorEffect]:
                    rollback.callback(lambda: identity.telemetry.faulted(accumulated(enabled.descriptor.write(entry, enabled in current[name].enables) for enabled in Enabled)))
                    return row.write(identity, scene, entry, val.structure, scope=Some(rollback)).map(lambda _: entry)

                return (option.of_optional(native.get(name)).map(revising).default_with(lambda: row.appended(identity, scene, val.structure, name=Some(name), scope=Some(rollback)))).bind(
                    lambda entry: paired(
                        val.captured.map(lambda values: restored(identity, entry, values)).default_value(Ok(False)),
                        accumulated(enabled.descriptor.write(entry, enabled in val.enables) for enabled in Enabled),
                    ).map(lambda _: (entry, row))
                )

            def arranged(placed: tuple[tuple[bpy.types.SceneCompositorEffect, CompositorEffect], ...]) -> Outcome[None]:
                live = dict(zip(requested, (entry for entry, _ in placed)))
                selected = map((native | live).__getitem__, desired)
                target = tuple(next(selected) if entry.name in current else entry for entry in order) + tuple(selected)
                kept = frozenset(native[name] for name in current) | frozenset(live.values())

                def ordered() -> Outcome[None]:
                    rollback.callback(lambda: identity.telemetry.faulted(accumulated(relocated(scene, entry, index) for index, entry in enumerate(order))))
                    return accumulated(relocated(scene, entry, index) for index, entry in enumerate(target) if entry in kept).map(lambda _: None)

                return (
                    accumulated(rows.release(identity, scene, row, scope=Some(rollback)) for row in restores)
                    .bind(lambda _: accumulated(hold(identity, scene, row.kind, row.holds, scope=Some(rollback)) for _, row in placed))
                    .bind(lambda _: ordered())
                )

            return accumulated(written_entry(name, val, row) for (name, val), row in zip(requested.items(), offered, strict=True)).bind(arranged)

        restores, prop = accumulated(map(rows.offering, retired)), Descriptor.of(bpy.types.SceneCompositorEffect, ("name",), bpy.types.StringProperty).prop
        names = accumulated(
            Descriptor.validated(prop, name).bind(
                lambda _: Error(Fault.of(HostReason.TAKEN, name, member=scene.compositor_effects[name])) if name not in current and name in scene.compositor_effects else Ok(None)
            )
            for name in requested
        )
        with keeping_active(scene), bpy.context.temp_override(scene=scene), ExitStack() as rollback:
            return (
                Ok(None)
                if not requested
                else retained(
                    joined(
                        lambda _names, offerings, restorations: write(offerings, restorations, rollback),
                        names,
                        accumulated(rows.offering(type(val.structure.record)) for val in requested.values()),
                        restores,
                    ),
                    rollback,
                )
            )

    return recorded(rows, identity, scene).bind(merged)


def projected(
    current: Mapping[Name, Valued[Entry]], recipe: Mapping[Name, Valued[Entry]], *, locked: frozenset[Name] = frozenset(), fields: Mapping[Name, frozenset[Key]] = MappingProxyType({})
) -> dict[Name, Valued[Entry]]:
    """Merges sparse recipe entries and order into current ones, keeping locked entries whole and, on others, input values and enables at locked keys."""

    def kept(prior: Valued[Entry], val: Valued[Entry], keys: frozenset[Key]) -> Valued[Entry]:
        owners = {
            key: owner
            for held, locking in ((val, False), (prior, True))
            for key, owner in held.captured.map(lambda values: values.tree.rows).default_value(())
            if key and (rna(key) in keys) == locking
        }
        return msgspec.structs.replace(
            val,
            values=val.captured.or_else(prior.captured).map(lambda values: regrouped(values, owners)).to_optional(),
            enables=frozenset(enabled for enabled in Enabled if enabled in (prior.enables if enabled.value in keys else val.enables)),
        )

    changed = {name: kept(current[name], val, fields.get(name, frozenset())) if name in current else val for name, val in recipe.items() if name not in locked}
    ordered = iter(name for name in changed if name in current)
    return {selected: changed[selected] if selected in changed else current[selected] for name in current for selected in (next(ordered) if name in changed else name,)} | {
        name: val for name, val in changed.items() if name not in current
    }


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Valued", "applied", "projected", "recorded"]
