"""Registration and storage binding for persistent layer stacks."""

from collections.abc import Callable, Mapping
from contextlib import nullcontext
from functools import cached_property
from types import GenericAlias
from typing import Final

import bpy
from expression import NOTHING, Ok, Option, Some
import msgspec

from rasm.addons.lifecycle.callbacks import Subscription, UnitHandler
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions, Declaration
from rasm.addons.registration.resources import Resource
from rasm.addons.settings.attachments import Attachment
from rasm.compositing.effects.camera_inputs import FRAMING
from rasm.compositing.effects.entries import EXECUTING
from rasm.compositing.effects.registration import SceneEffects
from rasm.compositing.stacks.graph import TermFiltering
from rasm.compositing.stacks.layers import OWNERSHIP, StoredLayer
from rasm.compositing.stacks.service import LayerRows, LayerStackService, StackView
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.records.faults import combined, Outcome
from rasm.records.fields import Identifier
from rasm.render_outputs.framing.overscan import FrameSize
from rasm.render_outputs.view_layers.passes import PassFlags

# --- [VALUES] ---------------------------------------------------------------------------

VIEW: Final = Attachment(key=f"{OWNERSHIP.key}_view", form=StackView, owner=bpy.types.Screen)

# --- [TYPES] ----------------------------------------------------------------------------


class LayerStacks(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Registers scene compositor layer stacks and binds their persistent storage."""

    rows: SceneEffects
    filtering: Option[TermFiltering] = NOTHING

    @cached_property
    def refresh(self) -> Resource[Callable[[], None]]:
        """Deferred reconciliation of editable stacks for the registered extension."""
        return Resource[Callable[[], None]](made=lambda identity: identity.scheduler.deferred(lambda: self.bound(identity).bind(LayerStackService.refreshed)))

    @cached_property
    def layered(self) -> Attachment[LayerRows]:
        """Layer names, flags, and order stored on the stack group."""
        return Attachment(key=f"{OWNERSHIP.key}_layers", form=LayerRows, owner=bpy.types.NodeTree, changed=Some(lambda identity: nullcontext(lambda _owner, _context: self.refresh[identity]())))

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Native attachments and the scene execution scope shared with rendering."""
        return self.rows, self.refresh, VIEW, self.layered, FrameSize.attachment, EXECUTING

    @cached_property
    def decoder(self) -> msgspec.msgpack.Decoder[Mapping[Identifier, StoredLayer]]:
        """Decoder for layer keys and the registered effect records."""
        return msgspec.msgpack.Decoder(GenericAlias(Mapping, (Identifier, GenericAlias(StoredLayer, (self.rows.form,)))))

    def bound(self, identity: Identity) -> Outcome[LayerStackService]:
        """Binds the layer records, native rows, and screen selection."""
        return combined(self.layered.bound(identity), VIEW.bound(identity)).map(
            lambda layer_rows, view: LayerStackService(
                identity=identity,
                rows=self.rows,
                filtering=self.filtering,
                store=RecordProperty.of(identity.manifest.id, OWNERSHIP.key, self.decoder),
                layer_rows=layer_rows,
                view=view,
                flags=PassFlags.of(),
            )
        )

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Registers stack ownership and subscribes reconciliation to native changes."""

        def schedule() -> Outcome[None]:
            self.refresh[identity]()
            return Ok(None)

        watched = ((bpy.types.RenderSettings, "film_transparent"), (bpy.types.ViewLayer, "name"), (bpy.types.ViewLayer, "use"), (bpy.types.Object, "lightgroup"), (bpy.types.World, "lightgroup"))
        return (
            OWNERSHIP,
            UnitHandler(handlers=bpy.app.handlers.load_post, body=schedule),
            *(Subscription(owner=owner, setting=prop, body=schedule) for owner, prop in FRAMING.reads),
            *(Subscription(owner=owner, setting=owner.bl_rna.properties[name], body=schedule) for owner, name in watched),
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LayerStacks"]
