"""An extension consuming the packaged Rasm Blender library."""

from typing import Annotated

import bpy

from rasm.addons.registration.declarations import Registration
from rasm.addons.settings.attachments import Attachment

# --- [TYPES] ----------------------------------------------------------------------------


class _ProbeSettings(bpy.types.PropertyGroup):
    """Scene settings exposed by the probe's RNA registration."""

    count: Annotated[int, bpy.props.IntProperty()]


# --- [COMPOSITION] ----------------------------------------------------------------------

settings = Attachment(key="settings", form=_ProbeSettings, owner=bpy.types.Scene)
_registration = Registration(__name__, (settings,))

# --- [ENTRY_POINTS] ---------------------------------------------------------------------

register = _registration.register
unregister = _registration.unregister

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["register", "settings", "unregister"]
