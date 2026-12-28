"""Where the measured looks of an installed package lie."""

from pathlib import Path
from typing import Final

# --- [VALUES] ---------------------------------------------------------------------------

LOOKS: Final = Path(__file__).with_name("materials-looks.json")
"""Colors, pattern and extent of every preset and chain, each with its picture in the folder beside the file. An install from a checkout holds neither."""

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LOOKS"]
