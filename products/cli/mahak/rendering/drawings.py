"""What a worker draws and what it finds: the window of a job, the relief of a map set and the report of a renderer."""

from collections.abc import Mapping

import msgspec

from rasm.mahak.views.windows import Window

# --- [TYPES] ----------------------------------------------------------------------------


class Relief(msgspec.Struct, frozen=True):
    """Meters the full range of a height map stands for, 0 for false relief, and the level from 0 to 1 most of it lies under."""

    meters: float = 0.0
    datum: float = 1.0


class Job(msgspec.Struct, frozen=True, kw_only=True):
    """What one worker draws: a window of the shaders built beside it, or of the maps beside it where their relief is stated."""

    window: Window
    relief: Relief | None = None


class Report(msgspec.Struct, frozen=True, kw_only=True):
    """What a renderer found while it drew a window: why it is void, and what moves as the camera does, in shares of the mean color and in Oklab lightness."""

    faults: tuple[str, ...] = ()
    omitted: tuple[str, ...] = ()
    motion: Mapping[str, float] = {}
    renderer: str = ""
    output_transform: str = ""
    settings: Mapping[str, str] = {}
