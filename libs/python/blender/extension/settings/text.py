"""Session form snapshots persisted in Blender text blocks."""

from functools import partial

import bpy
from expression import NOTHING, Ok, Option
from expression.extra.result import catch
import msgspec

from rasm.records.faults import Fault, Outcome, paired
from rasm.records.fields import label

from ..data.ids.ownership import Ownership, Saved
from ..data.lifecycle.identity import Identity, Key
from ..data.lifecycle.registration import Acquisitions, Timer, UnitHandler
from ..data.rna.paths import rooted
from ..data.rna.snapshots import Snapshot
from ..errors import HostReason
from .attachments import Attached, Attachment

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
        return self.ownership.found(identity).map(lambda text: Snapshot.parsed(text, text.as_string()).bind(lambda snapshot: snapshot.apply(attached.struct(manager)).outcome)).default_value(Ok(None))

    def saved(self, identity: Identity, attached: Attached[G], manager: bpy.types.WindowManager) -> Outcome[None]:
        """Saves the window manager group snapshot into the owned text block, created on first save."""
        title = f"{identity.manifest.name} {label(self.key)}"

        def stored_text(snapshot: Snapshot) -> Outcome[None]:
            return self.ownership.made(identity, lambda: catch(bpy.data.texts.new, exception=RuntimeError)(title).map_error(partial(Fault.of, HostReason.REFUSED, title))).map(
                lambda text: text.from_string(snapshot.text)
            )

        return Snapshot.capture(attached.struct(manager)).bind(stored_text)

    # --- [REGISTRATION]

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Returns attachment, text ownership, load and save handlers, and a startup load."""

        def session() -> Outcome[tuple[Attached[G], bpy.types.WindowManager]]:
            return paired(self.attachment.bound(identity), rooted(bpy.types.WindowManager, bpy.context))

        def started() -> Outcome[Option[float]]:
            return session().bind(lambda pair: Ok(None) if pair[0].stored(pair[1]) else self.loaded(identity, *pair)).map(lambda _: NOTHING)

        return (
            self.attachment,
            self.ownership,
            UnitHandler(handlers=bpy.app.handlers.load_post, body=lambda: session().bind(lambda pair: self.loaded(identity, *pair))),
            UnitHandler(handlers=bpy.app.handlers.save_pre, body=lambda: session().bind(lambda pair: self.saved(identity, *pair))),
            Timer(body=started),
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["TextRecord"]
