"""Opens a debugpy listener in the process sys.remote_exec runs this script in, and answers its port to the socket derang awaits."""

import json
import socket
import sys

# --- [OPERATIONS] ----------------------------------------------------------------------


def listening(site: str, host: str) -> str | dict[str, int]:
    """Returns the port of a new listener, or listened where the process listens already."""
    try:
        import debugpy
    except ImportError:
        sys.path.append(site)
        import debugpy
    from debugpy.server import api

    return "listened" if api.listen.called else {"listening": debugpy.listen((host, 0))[1]}


def answered(arguments: dict[str, str]) -> None:
    """Writes the listener, or the refusal debugpy raised, to the answer socket."""
    try:
        answer = listening(arguments["site"], arguments["host"])
    except (ImportError, OSError, RuntimeError) as error:
        answer = {"refused": repr(error)}
    with socket.socket(socket.AF_UNIX) as answering:
        answering.connect(arguments["answer"])
        answering.sendall(json.dumps(answer).encode())
