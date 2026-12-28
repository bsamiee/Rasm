"""Exposures a tone response is charted over."""

import PyOpenColorIO

from rasm.compositing.panels.tone_response import compositing_log_window

# --- [TESTS] ----------------------------------------------------------------------------


def test_tone_window_fallback() -> None:
    """Chart 8 stops below middle gray to 6 above it under a configuration without a logarithmic space for compositing."""
    assert compositing_log_window(PyOpenColorIO.Config.CreateRaw()) == (-8.0, 6.0)
