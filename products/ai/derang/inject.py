"""Opens a debugpy listener in the process sys.remote_exec runs this script in, and answers its port to the loopback port derang awaits."""

from contextlib import ExitStack, suppress
import json
import shutil
import socket
import sys
from types import TracebackType

# --- [OPERATIONS] -----------------------------------------------------------------------


def inject(*, site: str, host: str, answer: int, folder: str, children: bool) -> None:
    """Answers the listener's address, an existing adapter, or debugpy's refusal while Derang is waiting."""
    shutil.rmtree(folder)
    with suppress(OSError), socket.create_connection((host, answer)) as answering, ExitStack() as scope:
        sys.path.append(site)

        def reply(_: type[BaseException] | None, error: BaseException | None, __: TracebackType | None, /) -> bool:
            match error:
                case None:
                    response = "listened" if endpoint is None else {"listening": endpoint[:2]}
                case ImportError() | OSError() | RuntimeError():
                    response = {"refused": repr(error)}
                case _:
                    return False
            answering.sendall(json.dumps(response).encode())
            return True

        scope.push(reply)
        import debugpy
        from debugpy.server import api

        match getattr(api.listen, "called", False):
            case True:
                endpoint = getattr(api.get_global_debugger(), "_server_socket_name", None)
            case _:
                debugpy.configure(subProcess=children)
                endpoint = debugpy.listen((host, 0))
