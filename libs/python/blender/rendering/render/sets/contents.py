"""World and objects every render set shows."""

import bpy

from rasm.addons.operators.operator import Call
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.datablocks.objects.collections import relinked
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.writes import written
from rasm.records.faults import accumulated, combined, Outcome
from rasm.render.sets.members import Members, MemberScope, Owner

# --- [OPERATIONS] -----------------------------------------------------------------------


def share_contents(source: bpy.types.Scene, target: bpy.types.Scene, /) -> Outcome[int]:
    """Gives a scene the world of another, and links the collections and objects its scene collection lacks.

    Copied scenes share everything inside a collection already. What someone adds directly to one scene stays there until this runs, and nothing is unlinked.

    Returns:
        How many links the target took, its world among them.
    """
    held = source.collection
    return combined(relinked(target.collection, (*held.children, *held.objects), linked=True), written(target, ("world",), source.world)).map(lambda linked, world: len(linked) + world.is_some())


# --- [COMMANDS]


def render_set_share_contents(members: Members, call: Call) -> Outcome[OperatorResult]:
    """Links the world and the objects added to this scene to the other render sets."""

    def shared(source: bpy.types.Scene, owners: tuple[Owner, ...]) -> Outcome[OperatorResult]:
        targets = tuple(owner for owner in owners if isinstance(owner, bpy.types.Scene) and owner != source)
        return accumulated(share_contents(source, target) for target in targets).map(
            lambda counts: (
                Finished(reports=(("INFO", f"Linked to {sum(map(bool, counts))} render sets"),)) if any(counts) else Cancelled(reason="Every unlocked render set shows the same world and objects")
            )
        )

    return combined(context_member(call.context, bpy.types.Scene), MemberScope(members=members, owner_type=bpy.types.Scene, unlocked=True).owners(call.context)).bind(shared)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["render_set_share_contents", "share_contents"]
