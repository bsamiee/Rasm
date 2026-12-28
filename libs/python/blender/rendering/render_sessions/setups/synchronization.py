"""Render setting propagation, locks and restoration."""

import bpy
from expression import NOTHING, Ok, Option, Some
from rasm.addons.operators.operator import Call
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.writes import assigned
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.restoration import BeforeAfter
from rasm.records.faults import accumulated, combined, Outcome
from rasm.render_sessions.setups.members import Category, Form, Members, MemberScope, Owner

# --- [OPERATIONS] -----------------------------------------------------------------------


def propagated(members: Members, edited: Owner) -> Outcome[Option[str]]:
    """Copies category edits to other unlocked members in one undo step."""

    def wrote(others: tuple[Owner, ...]) -> Outcome[Option[str]]:
        return accumulated(
            Snapshot.capture(edited, Some(selected)).bind(lambda source: accumulated((applied_edit := source.apply(other)).outcome.map(lambda _: applied_edit) for other in others if other != edited))
            for category, selected in members.categories.items()
            if isinstance(edited, category.root)
        ).map(lambda outcomes: Some("Edit Across Render Sets") if any(applied_edit.written for group in outcomes for applied_edit in group) else NOTHING)

    return MemberScope(members=members, owner_type=bpy.types.Scene if isinstance(edited, bpy.types.Scene) else bpy.types.ViewLayer, unlocked=True).owners(bpy.context).bind(wrote)


def render_set_sync(category: Category, members: Members, call: Call) -> Outcome[OperatorResult]:
    """Copies the source settings of a category to unlocked render sets."""
    context, reason = call.context, f"Unlocked render sets match source {category.title} settings"

    def wrote(source: Snapshot, targets: tuple[Owner, ...]) -> Outcome[OperatorResult]:
        return members.transfers(category, source, targets).bind(
            lambda rows: (
                members.applied(source, targets).bind(lambda applied: Finished.of(applied, unchanged=reason, reports=(("INFO", f"Synced {len(applied.written)} {category.title} settings"),)))
                if any(rows)
                else Ok(Cancelled(reason=reason))
            )
        )

    return combined(members.captured(category, context), MemberScope(members=members, owner_type=category.root, unlocked=True).owners(context)).bind(wrote)


def render_set_unsync(members: Members, call: Call) -> Outcome[OperatorResult]:
    """Restores the pre-sync settings of unlocked members, keeping records that fail to restore."""
    return (
        accumulated(
            MemberScope(members=members, owner_type=root, unlocked=True).owners(call.context).bind(lambda owners: accumulated(map(members.recovery.reverted, owners)))
            for root in dict.fromkeys(category.root for category in members.categories)
        )
        .map(lambda groups: sum(held for group in groups for held in group))
        .map(lambda count: Finished(reports=(("INFO", f"Restored {count} render set members"),)) if count else Cancelled(reason="No render set holds synced settings"))
    )


def render_set_lock(members: Members, call: Call) -> Outcome[OperatorResult]:
    """Toggles the sync lock of the active member, first syncing every category into a never-synced member it unlocks."""
    context = call.context

    def configured(owner: Owner) -> Outcome[None]:
        def synced_first(held: Option[BeforeAfter]) -> Outcome[None]:
            return (
                accumulated(
                    members.captured(category, context).bind(lambda source: members.applied(source, targets))
                    for category in members.categories
                    for targets in (tuple(owner.view_layers) if isinstance(owner, bpy.types.Scene) and category.root is bpy.types.ViewLayer else (owner,) if isinstance(owner, category.root) else (),)
                    if targets
                ).map(lambda _: None)
                if held.is_none()
                else Ok(None)
            )

        return members.recovery.stored.read(owner).bind(synced_first)

    def changed(owner: Owner) -> Outcome[OperatorResult]:
        record = members.membership(owner)
        unlocking = record.locked
        return (
            (configured(owner) if unlocking else Ok(None))
            .bind(lambda _: assigned(record, {("locked",): not unlocking}))
            .map(lambda _: Finished(reports=(("INFO", f"{'Unlocked' if unlocking else 'Locked'} {owner.name}"),)))
        )

    def selected(form: Form) -> Outcome[OperatorResult]:
        match form:
            case Form.COPIES:
                return context_member(context, bpy.types.Scene).bind(changed)
            case Form.LAYERS:
                return context_member(context, bpy.types.ViewLayer).bind(changed)

    return members.form(context).bind(selected)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["render_set_lock", "render_set_sync", "render_set_unsync"]
