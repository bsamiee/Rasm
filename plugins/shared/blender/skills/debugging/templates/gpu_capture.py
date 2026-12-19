"""Captures the Metal work of one call in a Blender launched with MTL_CAPTURE_ENABLED=1 into a .gputrace file."""

from collections.abc import Generator
from contextlib import contextmanager, ExitStack
import ctypes
import os
from pathlib import Path
from typing import overload

import bpy

# --- [MODELS] ---------------------------------------------------------------------------


class _Object(ctypes.c_void_p):
    """Objective-C reference preserved as a ctypes value."""


class _Boolean(ctypes.c_byte):
    """Objective-C Boolean preserved as a ctypes value."""


# --- [SERVICES] -------------------------------------------------------------------------

_OBJC = ctypes.CDLL("/usr/lib/libobjc.A.dylib")
_METAL = ctypes.CDLL("/System/Library/Frameworks/Metal.framework/Metal")
_OBJC.objc_getClass.argtypes = _OBJC.sel_registerName.argtypes = (ctypes.c_char_p,)
_METAL.MTLCreateSystemDefaultDevice.argtypes = ()
_OBJC.objc_getClass.restype = _OBJC.sel_registerName.restype = _METAL.MTLCreateSystemDefaultDevice.restype = _Object

# --- [OPERATIONS] -----------------------------------------------------------------------


@overload
def _send(receiver: _Object, selector: bytes, result: None, /, *arguments: object) -> None: ...


@overload
def _send[R: _Object | _Boolean](receiver: _Object, selector: bytes, result: type[R], /, *arguments: object) -> R: ...


def _send[R: _Object | _Boolean](receiver: _Object, selector: bytes, result: type[R] | None, /, *arguments: object) -> R | None:
    returned: R | None = ctypes.CFUNCTYPE(result, _Object, _Object, *map(type, arguments))(("objc_msgSend", _OBJC))(receiver, _OBJC.sel_registerName(selector), *arguments)
    return returned


@contextmanager
def capture(path: Path, /) -> Generator[None]:
    """Captures Metal commands issued within the context to a trace file."""
    match os.environ.get("MTL_CAPTURE_ENABLED"):
        case "1":
            pass
        case _:
            raise RuntimeError("launch lacks MTL_CAPTURE_ENABLED=1")
    manager = _send(_OBJC.objc_getClass(b"MTLCaptureManager"), b"sharedCaptureManager", _Object)
    with ExitStack() as scope:
        pool = _send(_OBJC.objc_getClass(b"NSAutoreleasePool"), b"new", _Object)
        scope.callback(_send, pool, b"drain", None)
        descriptor = _send(_OBJC.objc_getClass(b"MTLCaptureDescriptor"), b"new", _Object)
        scope.callback(_send, descriptor, b"release", None)
        device = _METAL.MTLCreateSystemDefaultDevice()
        scope.callback(_send, device, b"release", None)
        url = _send(_OBJC.objc_getClass(b"NSURL"), b"fileURLWithFileSystemRepresentation:isDirectory:relativeToURL:", _Object, ctypes.c_char_p(os.fsencode(path.absolute())), _Boolean(0), _Object())
        _send(descriptor, b"setCaptureObject:", None, device)
        _send(descriptor, b"setDestination:", None, ctypes.c_long(2))
        _send(descriptor, b"setOutputURL:", None, url)
        error = _Object()
        match bool(_send(manager, b"startCaptureWithDescriptor:error:", _Boolean, descriptor, ctypes.pointer(error)).value), error.value:
            case True, _:
                scope.callback(_send, manager, b"stopCapture", None)
                yield
            case False, None:
                raise RuntimeError(f"Metal could not start capture to {path}")
            case _:
                message = _send(_send(error, b"localizedDescription", _Object), b"UTF8String", _Object)
                raise RuntimeError(ctypes.string_at(message).decode())


# --- [COMPOSITION] ----------------------------------------------------------------------

with capture(Path("<absolute file>.gputrace")):
    bpy.ops.render.render()
