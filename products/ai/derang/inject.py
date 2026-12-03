"""Opens a debugpy listener in the process sys.remote_exec runs this script in, and answers its port to the loopback port derang awaits."""

import contextlib
import json
import shutil
import socket
import sys

# --- [OPERATIONS] ----------------------------------------------------------------------


def answered(*, site: str, host: str, answer: int, folder: str, children: bool) -> None:
    """Answers a new listener's port, listened where the process listens already, or debugpy's refusal, and starts none once derang stopped waiting."""
    shutil.rmtree(folder)
    with contextlib.suppress(OSError), socket.create_connection((host, answer)) as answering:
        sys.path.append(site)
        try:
            import debugpy
            from debugpy.server import api

            debugpy.configure(subProcess=children)
            response = "listened" if api.listen.called else {"listening": debugpy.listen((host, 0))[1]}
        except (ImportError, OSError, RuntimeError) as error:
            response = {"refused": repr(error)}
        answering.sendall(json.dumps(response).encode())
