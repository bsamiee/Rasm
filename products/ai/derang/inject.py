"""Opens a debugpy listener in the process sys.remote_exec runs this script in, and answers its port to the loopback port derang awaits."""

import json
import shutil
import socket
import sys

# --- [OPERATIONS] ----------------------------------------------------------------------


def listening(site: str, host: str, *, children: bool) -> str | dict[str, int]:
    """Returns the port of a new listener, or listened where the process listens already."""
    try:
        import debugpy
    except ImportError:
        sys.path.append(site)
        import debugpy
    from debugpy.server import api

    if api.listen.called:
        return "listened"
    debugpy.configure(subProcess=children)
    return {"listening": debugpy.listen((host, 0))[1]}


def answered(*, site: str, host: str, answer: int, folder: str, children: bool) -> None:
    """Writes the listener, or the refusal debugpy raised, to derang's answer port, and starts none once derang stopped waiting."""
    shutil.rmtree(folder)
    try:
        answering = socket.create_connection((host, answer))
    except OSError:
        return
    with answering:
        try:
            response = listening(site, host, children=children)
        except (ImportError, OSError, RuntimeError) as error:
            response = {"refused": repr(error)}
        answering.sendall(json.dumps(response).encode())
