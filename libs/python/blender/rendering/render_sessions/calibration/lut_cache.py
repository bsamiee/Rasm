"""Resolves changed LUT files through modification-stamped, session-owned paths."""

from collections.abc import Generator
from contextlib import contextmanager
from functools import partial
import os
from pathlib import Path
import shutil
from tempfile import TemporaryDirectory
from typing import Final

import bpy
from expression import Ok
from expression.extra.result import catch
import PyOpenColorIO

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.resources import Resource
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.stores import content_hash

# --- [TYPES] ----------------------------------------------------------------------------


class LutSession:
    """Per-session LUT modification stamps, active OCIO-bypass aliases, and managed temporary alias folder."""

    __slots__ = ("files", "folder")

    def __init__(self, folder: Path) -> None:
        self.folder = folder
        self.files: dict[str, tuple[tuple[int, int, int, int, int], str]] = {}


# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def lut_session(identity: Identity) -> Generator[LutSession]:
    """Holds a session-scoped temporary folder for modified LUT reload aliases until extension unregister."""
    base = bpy.app.tempdir if bpy.app.tempdir and Path(bpy.app.tempdir).is_dir() else None
    with TemporaryDirectory(prefix=f"{identity.manifest.id}_luts_", dir=base) as folder:
        yield LutSession(Path(folder))


def reloaded(identity: Identity, path: str, config: PyOpenColorIO.Config) -> Outcome[str]:
    """Returns a resolved LUT path bypassing OCIO's C++ file cache on disk changes via stamp-keyed session aliases without global cache eviction."""
    resolved, session = Path(bpy.path.abspath(path)).resolve(), STAMPS[identity]
    name = str(resolved)

    def link_alias(alias: Path) -> Outcome[str]:
        if alias.exists():
            return Ok(str(alias))
        return (
            catch(os.symlink, exception=OSError)(resolved, alias)
            .or_else_with(lambda _: catch(os.link, exception=OSError)(resolved, alias))
            .or_else_with(lambda _: catch(shutil.copy2, exception=OSError)(resolved, alias))
            .map(lambda _: str(alias))
            .map_error(partial(Fault.of, Reason.UNWRITABLE, alias))
        )

    def held(status: os.stat_result) -> Outcome[str]:
        stamp = (status.st_dev, status.st_ino, status.st_mtime_ns, status.st_ctime_ns, status.st_size)
        match session.files.get(name):
            case None:
                session.files[name] = stamp, name
                return Ok(name)
            case previous, active if previous == stamp:
                return Ok(active)
            case _, prior_alias:
                pass
        config.clearProcessorCache()
        alias = session.folder / f"{content_hash(LutSession, name, stamp).hex()}{resolved.suffix}"

        def record(active: str) -> str:
            if prior_alias not in {name, active}:
                Path(prior_alias).unlink(missing_ok=True)
            session.files[name] = stamp, active
            return active

        return link_alias(alias).bind(lambda active: catch(record, exception=OSError)(active).map_error(partial(Fault.of, Reason.UNWRITABLE, alias)))

    return catch(resolved.stat, exception=OSError)().map_error(partial(Fault.of, Reason.UNREADABLE, resolved)).bind(held)


# --- [COMPOSITION] ----------------------------------------------------------------------

STAMPS: Final = Resource[LutSession](made=lut_session)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["reloaded"]
