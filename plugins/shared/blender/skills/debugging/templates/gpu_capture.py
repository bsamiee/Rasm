"""Captures the Metal work of one call in a Blender launched with MTL_CAPTURE_ENABLED=1 into a .gputrace file."""

from collections.abc import Generator
from contextlib import contextmanager
import os
from pathlib import Path
from pkgutil import resolve_name
import sys

if sys.platform == "darwin":
    import bpy
    import objc

    # --- [OPERATIONS] -------------------------------------------------------------------

    @contextmanager
    def capture(path: Path, /) -> Generator[None]:
        """Captures Metal commands issued within the context to a trace file."""
        if os.environ.get("MTL_CAPTURE_ENABLED") != "1":
            raise RuntimeError("launch lacks MTL_CAPTURE_ENABLED=1")
        with objc.autorelease_pool():
            device = resolve_name("Metal:MTLCreateSystemDefaultDevice")()
            lookup = resolve_name("objc:lookUpClass")
            manager = lookup("MTLCaptureManager").sharedCaptureManager()
            descriptor = lookup("MTLCaptureDescriptor").alloc().init()
            descriptor.setCaptureObject_(device)
            descriptor.setDestination_(resolve_name("Metal:MTLCaptureDestinationGPUTraceDocument"))
            descriptor.setOutputURL_(lookup("NSURL").fileURLWithPath_(str(path.absolute())))
            started, error = manager.startCaptureWithDescriptor_error_(descriptor, None)
            if not started:
                raise RuntimeError(error.localizedDescription() if error is not None else f"Metal could not start capture to {path}")
            try:
                yield
            finally:
                manager.stopCapture()

    # --- [COMPOSITION] ------------------------------------------------------------------

    with capture(Path("<absolute file>.gputrace")):
        bpy.ops.render.render()
else:
    raise RuntimeError("Metal capture requires macOS")
