"""Captures the Metal work of one call in a Blender launched with MTL_CAPTURE_ENABLED=1 into a .gputrace file."""

from collections.abc import Generator
from contextlib import contextmanager, ExitStack
import ctypes
import os
from pathlib import Path

import bpy

# --- [MODELS] ---------------------------------------------------------------------------


class Id(ctypes.c_void_p):
    """Objective-C reference, returned unconverted as a subclass of its ctypes type."""


# --- [SERVICES] -------------------------------------------------------------------------

OBJC = ctypes.CDLL("/usr/lib/libobjc.A.dylib")
METAL = ctypes.CDLL("/System/Library/Frameworks/Metal.framework/Metal")
OBJC.objc_getClass.restype = OBJC.sel_registerName.restype = METAL.MTLCreateSystemDefaultDevice.restype = Id

# --- [OPERATIONS] -----------------------------------------------------------------------


def send(receiver: Id, selector: str, /, *arguments: Id | ctypes.c_long | ctypes.c_char_p) -> Id:
    """Returns the answer of one Objective-C message typed by its arguments."""
    return Id(ctypes.CFUNCTYPE(ctypes.c_void_p, Id, Id, *(type(argument) for argument in arguments))(("objc_msgSend", OBJC))(receiver, OBJC.sel_registerName(selector.encode()), *arguments))


@contextmanager
def capture(path: Path, /) -> Generator[None]:
    """Captures Metal commands issued within the context to a trace file."""
    match os.environ.get("MTL_CAPTURE_ENABLED"):
        case "1":
            pass
        case _:
            raise RuntimeError("launch lacks MTL_CAPTURE_ENABLED=1")
    manager = send(OBJC.objc_getClass(b"MTLCaptureManager"), "sharedCaptureManager")
    with ExitStack() as scope:
        descriptor = send(OBJC.objc_getClass(b"MTLCaptureDescriptor"), "new")
        scope.callback(send, descriptor, "release")
        name = send(OBJC.objc_getClass(b"NSString"), "stringWithUTF8String:", ctypes.c_char_p(os.fsencode(path)))
        send(descriptor, "setCaptureObject:", METAL.MTLCreateSystemDefaultDevice())
        send(descriptor, "setDestination:", ctypes.c_long(2))
        send(descriptor, "setOutputURL:", send(OBJC.objc_getClass(b"NSURL"), "fileURLWithPath:", name))
        error = Id()
        send(manager, "startCaptureWithDescriptor:error:", descriptor, ctypes.cast(ctypes.pointer(error), Id))
        match error.value:
            case None:
                scope.callback(send, manager, "stopCapture")
                yield
            case _:
                raise RuntimeError(ctypes.string_at(send(send(error, "localizedDescription"), "UTF8String")).decode())


# --- [COMPOSITION] ----------------------------------------------------------------------

with capture(Path("<absolute file>.gputrace")):
    bpy.ops.render.render()
