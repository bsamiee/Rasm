"""Persistent extension settings: property group attachments, recovery, collectors, and presets."""

from .attachments import Attached, Attachment, Holder, Host, LogPreferences, Recovery, RetentionSettings, Stored, TextRecord
from .presets import Preset

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Attached", "Attachment", "Holder", "Host", "LogPreferences", "Preset", "Recovery", "RetentionSettings", "Stored", "TextRecord"]
