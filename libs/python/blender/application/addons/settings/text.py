"""Session form snapshots persisted in Blender text blocks."""

from collections.abc import Callable
from functools import partial

import bpy
from expression import NOTHING, Ok
import msgspec

from rasm.addons.lifecycle.callbacks import Timer, UnitHandler
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions
from rasm.addons.settings.attachments import Attached, Attachment
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.snapshots.records import Snapshot
from rasm.records.faults import combined, Outcome
from rasm.records.fields import Identifier
from rasm.records.names import label

# --- [TYPES] ----------------------------------------------------------------------------


class TextRecord[G: bpy.types.PropertyGroup](msgspec.Struct, frozen=True, kw_only=True):
    """Window manager form group saved as a snapshot in an owned fake-user text block."""

    key: Identifier
    form: type[G]

    @property
    def attachment(self) -> Attachment[G]:
        """Attach the working copy to the window manager."""
        return Attachment(key=self.key, form=self.form, owner=bpy.types.WindowManager)

    @property
    def ownership(self) -> Ownership[bpy.types.Text]:
        """Identify the saved text data-block for this record."""
        return Ownership(kind=bpy.types.Text, key=self.key, persistence=Persistence.FAKE_USER)

    def loaded(self, identity: Identity, attached: Attached[G], manager: bpy.types.WindowManager) -> Outcome[None]:
        """Applies the snapshot of the owned text block, defaults kept when absent."""
        return (
            self.ownership
            .find(identity.manifest.id)
            .map(lambda text: Snapshot.parsed(text, text.as_string()).bind(lambda snapshot: snapshot.apply(attached.struct(manager)).outcome))
            .default_value(Ok(None))
        )

    def saved(self, identity: Identity, attached: Attached[G], manager: bpy.types.WindowManager) -> Outcome[None]:
        """Saves the window manager group snapshot into the owned text block, created on first save."""
        title = f"{identity.manifest.name} {label(self.key)}"

        def written(snapshot: Snapshot) -> Outcome[None]:
            return self.ownership.acquire(identity.manifest.id, lambda: bpy_call(title, bpy.data.texts.new, title)).map(lambda text: text.from_string(snapshot.text))

        return Snapshot.capture(attached.struct(manager)).bind(written)

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Keep the working copy synchronized across file loads and saves."""
        attachment = self.attachment

        def session(operation: Callable[[Attached[G], bpy.types.WindowManager], Outcome[None]], /) -> Outcome[None]:
            return combined(attachment.bound(identity), context_member(bpy.context, bpy.types.WindowManager)).bind(operation)

        def started(attached: Attached[G], manager: bpy.types.WindowManager) -> Outcome[None]:
            return Ok(None) if attached.stored(manager) else self.loaded(identity, attached, manager)

        return (
            attachment,
            self.ownership,
            UnitHandler(handlers=bpy.app.handlers.load_post, body=partial(session, partial(self.loaded, identity))),
            UnitHandler(handlers=bpy.app.handlers.save_pre, body=partial(session, partial(self.saved, identity))),
            Timer(body=lambda: session(started).map(lambda _: NOTHING)),
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["TextRecord"]
