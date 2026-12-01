"""Captures the Metal work of one call in a Blender launched with MTL_CAPTURE_ENABLED=1 into a .gputrace file."""

import ctypes
from pathlib import Path

import bpy

# --- [CONSTANTS] ------------------------------------------------------------------------

TRACE = Path("<absolute file>.gputrace")
GPU_TRACE_DOCUMENT = 2
OBJC = ctypes.CDLL("/usr/lib/libobjc.A.dylib")
METAL = ctypes.CDLL("/System/Library/Frameworks/Metal.framework/Metal")
SELECTOR = ctypes.CFUNCTYPE(ctypes.c_void_p, ctypes.c_char_p)(("sel_registerName", OBJC))
CLASS = ctypes.CFUNCTYPE(ctypes.c_void_p, ctypes.c_char_p)(("objc_getClass", OBJC))
DEVICE = ctypes.CFUNCTYPE(ctypes.c_void_p)(("MTLCreateSystemDefaultDevice", METAL))

# --- [OPERATIONS] -----------------------------------------------------------------------


def send(receiver: object, selector: str, /, *arguments: object, returns: type | None = ctypes.c_void_p, takes: tuple[type, ...] = ()) -> object:
    """Sends one Objective-C message through `objc_msgSend` typed as the method's own signature."""
    message = ctypes.CFUNCTYPE(returns, ctypes.c_void_p, ctypes.c_void_p, *takes)(("objc_msgSend", OBJC))
    return message(receiver, SELECTOR(selector.encode()), *arguments)


def described(error: ctypes.c_void_p, /) -> str:
    """Returns the localized description of an `NSError`."""
    return ctypes.string_at(send(send(error, "localizedDescription"), "UTF8String")).decode()


def work() -> None:
    """Runs the GPU work the capture holds."""
    bpy.ops.render.render(write_still=False)


# --- [COMPOSITION] ----------------------------------------------------------------------

manager = send(CLASS(b"MTLCaptureManager"), "sharedCaptureManager")
if not send(manager, "supportsDestination:", GPU_TRACE_DOCUMENT, returns=ctypes.c_bool, takes=(ctypes.c_long,)):
    raise RuntimeError("Metal offers no trace file destination: launch Blender with MTL_CAPTURE_ENABLED=1")
descriptor = send(send(CLASS(b"MTLCaptureDescriptor"), "alloc"), "init")
send(descriptor, "setCaptureObject:", DEVICE(), returns=None, takes=(ctypes.c_void_p,))
send(descriptor, "setDestination:", GPU_TRACE_DOCUMENT, returns=None, takes=(ctypes.c_long,))
path = send(CLASS(b"NSString"), "stringWithUTF8String:", str(TRACE).encode(), takes=(ctypes.c_char_p,))
send(descriptor, "setOutputURL:", send(CLASS(b"NSURL"), "fileURLWithPath:", path, takes=(ctypes.c_void_p,)), returns=None, takes=(ctypes.c_void_p,))
error = ctypes.c_void_p()
if not send(manager, "startCaptureWithDescriptor:error:", descriptor, ctypes.byref(error), returns=ctypes.c_bool, takes=(ctypes.c_void_p, ctypes.POINTER(ctypes.c_void_p))):
    raise RuntimeError(described(error))
try:
    work()
finally:
    send(manager, "stopCapture", returns=None)
