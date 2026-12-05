"""Opens a debugpy listener in the process sys.remote_exec runs this script in, and answers its port to the loopback port derang awaits."""

import contextlib
import json
import shutil
import socket
import sys

# --- [OPERATIONS] -----------------------------------------------------------------------


def inject(*, site: str, host: str, answer: int, folder: str, children: bool) -> None:
    """Answers the listener's address, an existing adapter, or debugpy's refusal while Derang is waiting."""
    shutil.rmtree(folder)
    with contextlib.suppress(OSError), socket.create_connection((host, answer)) as answering:
        sys.path.append(site)
        try:
            import debugpy
            from debugpy.server import api

            if api.listen.called:
                endpoint = getattr(api.get_global_debugger(), "_server_socket_name", None)
            else:
                debugpy.configure(subProcess=children)
                endpoint = debugpy.listen((host, 0))
            response = "listened" if endpoint is None else {"listening": endpoint[:2]}
        except (ImportError, OSError, RuntimeError) as error:
            response = {"refused": repr(error)}
        answering.sendall(json.dumps(response).encode())
