"""The native library of solvers on this machine."""

from pathlib import Path
from typing import Final, Self, Unpack

import msgspec

from rasm.bindings.library import NativeLibrary, Opening
from rasm.bindings.metal import Queue
from rasm.records.faults import Outcome
from rasm.solvers.simulations import Simulation

# --- [VALUES] ---------------------------------------------------------------------------

SHIPPED: Final = Path(__file__).with_name("rasm-simulation")

# --- [TYPES] ----------------------------------------------------------------------------


class SolverLibrary(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """An opened library of solvers. Simulations started from one library can run side by side."""

    native: NativeLibrary[Queue]

    @classmethod
    def open(cls, queue: Queue, /, *, path: Path = SHIPPED, **options: Unpack[Opening]) -> Outcome[Self]:
        """Opens the library of this package, or that of another path, as `NativeLibrary.open` does. `Records.read(SHIPPED)` lists its solvers on a machine that cannot run them."""
        return NativeLibrary[Queue].open(path, queue, **options).map(lambda native: cls(native=native))

    def start(self, *, frame: float = 1 / 60, history: int = 1 << 30) -> Outcome[Simulation]:
        """Starts an empty simulation at 0 seconds.

        Args:
            frame: Seconds from one state to the next.
            history: Bytes kept for earlier states, which make their times quick to reach. 0 keeps the present alone, for a run that never goes back.

        Returns:
            Simulation without solvers, or a fault for a length no frame can have.
        """
        made = self.native.create("simulation_world_create", "simulation", self.native.handle, clock={"frame": frame, "history": history})
        return made.map(lambda handle: Simulation(library=self.native, native=handle, frame=frame))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SHIPPED", "SolverLibrary"]
