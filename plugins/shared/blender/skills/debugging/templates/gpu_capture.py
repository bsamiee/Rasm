"""Captures the Metal work of one call in a Blender launched with MTL_CAPTURE_ENABLED=1 into a .gputrace file."""

from contextlib import ExitStack
import ctypes
import os

import bpy

# --- [CONSTANTS] ------------------------------------------------------------------------

GPU_TRACE_DOCUMENT = ctypes.c_long(2)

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
    message = ctypes.CFUNCTYPE(Id, Id, Id, *(type(argument) for argument in arguments))(("objc_msgSend", OBJC))
    return message(receiver, OBJC.sel_registerName(selector.encode()), *arguments)


# --- [COMPOSITION] ----------------------------------------------------------------------

match os.environ.get("MTL_CAPTURE_ENABLED"):
    case "1":
        pass
    case _:
        raise RuntimeError("launch lacks MTL_CAPTURE_ENABLED=1")
manager = send(OBJC.objc_getClass(b"MTLCaptureManager"), "sharedCaptureManager")
descriptor = send(OBJC.objc_getClass(b"MTLCaptureDescriptor"), "new")
send(descriptor, "setCaptureObject:", METAL.MTLCreateSystemDefaultDevice())
send(descriptor, "setDestination:", GPU_TRACE_DOCUMENT)
send(descriptor, "setOutputURL:", send(OBJC.objc_getClass(b"NSURL"), "fileURLWithPath:", send(OBJC.objc_getClass(b"NSString"), "stringWithUTF8String:", ctypes.c_char_p(b"<absolute file>.gputrace"))))
error = Id()
send(manager, "startCaptureWithDescriptor:error:", descriptor, ctypes.cast(ctypes.pointer(error), Id))
match error:
    case failed if failed:
        raise RuntimeError(ctypes.string_at(send(send(failed, "localizedDescription"), "UTF8String")).decode())
with ExitStack() as capture:
    capture.callback(send, manager, "stopCapture")
    bpy.ops.render.render()
