"""Session form snapshots persisted in Blender text blocks."""

from collections.abc import Callable
from functools import partial

import bpy
from expression import NOTHING, Ok, Some
import msgspec

from rasm.addons.lifecycle.callbacks import Timer, UnitHandler
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions
from rasm.addons.settings.attachments import Attached, Attachment
from rasm.datablocks.ids.marks import Key
from rasm.datablocks.ids.ownership import Ownership, Saved
from rasm.datablocks.rna.paths import rooted
from rasm.datablocks.snapshots.records import Snapshot
from rasm.records.faults import joined, Outcome
from rasm.records.fields import label

# --- [MODELS] ---------------------------------------------------------------------------


class TextRecord[G: bpy.types.PropertyGroup](msgspec.Struct, frozen=True, kw_only=True):
    """Window manager form group saved as a snapshot in an owned fake-user text block."""

    # --- [STATE]

    key: Key
    form: type[G]

    # --- [STORAGE]

    @property
    def attachment(self) -> Attachment[G]:
        """Window manager attachment."""
        return Attachment(key=self.key, form=self.form, owner=bpy.types.WindowManager)

    @property
    def ownership(self) -> Ownership[bpy.types.Text]:
        """Text block holding the snapshot, kept by fake user."""
        return Ownership(kind=bpy.types.Text, key=self.key, saved=Saved.ALWAYS)

    def loaded(self, identity: Identity, attached: Attached[G], manager: bpy.types.WindowManager) -> Outcome[None]:
        """Applies the snapshot of the owned text block, defaults kept when absent."""
        match self.ownership.found(identity.manifest.id):
            case Some(text):
                return Snapshot.parsed(text, text.as_string()).bind(lambda snapshot: snapshot.apply(attached.struct(manager)).outcome)
            case _:
                return Ok(None)

    def saved(self, identity: Identity, attached: Attached[G], manager: bpy.types.WindowManager) -> Outcome[None]:
        """Saves the window manager group snapshot into the owned text block, created on first save."""
        title = f"{identity.manifest.name} {label(self.key)}"

        def written(snapshot: Snapshot) -> Outcome[None]:
            return self.ownership.created(identity.manifest.id, bpy.data.texts.new, title).map(lambda text: text.from_string(snapshot.text))

        return Snapshot.capture(attached.struct(manager)).bind(written)

    # --- [REGISTRATION]

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Returns attachment, text ownership, load and save handlers, and a startup load."""
        attachment = self.attachment

        def session(operation: Callable[[Attached[G], bpy.types.WindowManager], Outcome[None]], /) -> Outcome[None]:
            return joined(operation, attachment.bound(identity), rooted(bpy.types.WindowManager, bpy.context))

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
