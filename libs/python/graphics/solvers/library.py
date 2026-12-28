"""The native library of solvers on this machine, and what its listing says on any other."""

from functools import cache
from pathlib import Path
from typing import Final, Self

import msgspec

from rasm.bindings.library import Handle, library_file, NativeLibrary
from rasm.bindings.listing import Listing
from rasm.bindings.metal import Queue
from rasm.bindings.values import Records
from rasm.records.faults import Outcome
from rasm.records.hashes import ContentHash
from rasm.solvers.simulations import Simulation

# --- [VALUES] ---------------------------------------------------------------------------

_NAME: Final = "simulation"

# --- [TYPES] ----------------------------------------------------------------------------


class SolverLibrary(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """An opened library of solvers. Simulations started from one library can run side by side."""

    queue: Queue
    native: NativeLibrary
    handle: Handle

    @classmethod
    def open(cls, queue: Queue, /, *, folder: Path | None = None, archives: Path | None = None) -> Outcome[Self]:
        """Opens the library on a queue, whose other work it takes turns with.

        Args:
            queue: Queue of the pictures and libraries that read what it solves.
            folder: Where the library, its shaders and its listing lie, those of this package if left out.
            archives: Folder for compiled pipelines, which makes the next start quick.

        Returns:
            Library, or a fault for a missing file, a listing of another build or a device it cannot run on.
        """
        held = Path(__file__).parent if folder is None else folder
        shaders = held / f"{_NAME}.metallib"

        def opened(native: NativeLibrary, /) -> Outcome[Self]:
            structure = native.records.types.structure
            source, memory = structure("scheduling_shaders"), structure("scheduling_memory")()
            stored = None if archives is None else bytes(archives)
            made = native.create("simulation_library_open", shaders, queue.native, (source * 1)(source(path=bytes(shaders))), 1, stored, memory)
            return made.map(lambda handle: cls(queue=queue, native=native, handle=handle))

        return _listed(held).bind(lambda records: NativeLibrary.load(library_file(held, _NAME), records, queue.failure, files=(shaders,), pool=queue.pool)).bind(opened)

    @property
    def identity(self) -> Outcome[ContentHash]:
        """Hash of the code the library solves with."""
        return self.native.identity

    def start(self, *, frame: float = 1 / 60, history: int = 1 << 30) -> Outcome[Simulation]:
        """Starts an empty simulation at 0 seconds.

        Args:
            frame: Seconds from one state to the next.
            history: Bytes kept for earlier states, which make their times quick to reach. 0 keeps the present alone, for a run that never goes back.

        Returns:
            Simulation without solvers, or a fault for a length no frame can have.
        """
        clock = self.native.records.record("simulation_clock", {"frame": frame, "history": history})
        started = clock.bind(lambda clock: self.native.create("simulation_world_create", "simulation", self.handle, clock))
        return started.map(lambda handle: Simulation(queue=self.queue, native=self.native, handle=handle, frame=frame))


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def packaged_records() -> Outcome[Records]:
    """Reads the packaged listing of the solvers, on a machine that need not run them."""
    return _listed(Path(__file__).parent)


def _listed(folder: Path, /) -> Outcome[Records]:
    return Listing.read(folder / f"{_NAME}.json").map(lambda listing: Records(listing=listing))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SolverLibrary", "packaged_records"]
