"""Row that shows the running job of an add-on with a button that stops it."""

from dataclasses import dataclass

import bpy
from expression import Ok

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.operators.jobs import JOBS
from rasm.addons.operators.operator import Call, Draw, Operator
from rasm.addons.registration.declarations import Declarations
from rasm.datablocks.rna.structs import BpyStruct
from rasm.records.faults import Outcome

# --- [TYPES] ----------------------------------------------------------------------------


@dataclass(frozen=True, slots=True)
class JobProgress:
    """Share done of the job an operator runs in steps, nothing while none runs."""

    @staticmethod
    def declarations(_addon: Addon, /) -> Declarations:
        """Registers the jobs and the button."""
        return JOBS, stop_jobs

    def drawn(self, _addon: Addon, /) -> Outcome[Draw[BpyStruct]]:
        """Reads the running job at each redraw."""
        return Ok(self.draw)

    @staticmethod
    def draw(layout: bpy.types.UILayout, context: bpy.types.Context, _data: BpyStruct, addon: Addon, /) -> None:
        """Draws the row during a redraw."""
        if (job := JOBS[addon].running) is not None:
            row = layout.row(align=True)
            row.progress(factor=job.share, text=job.title)
            Button(stop_jobs, text="").draw(row, context, addon)


# --- [OPERATIONS] -----------------------------------------------------------------------


@Operator.of(icon="CANCEL", options=frozenset({"INTERNAL"}))
def stop_jobs(call: Call) -> None:
    """Stops the jobs that run and wait. What they have finished stays."""
    JOBS[call.addon].close()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["JobProgress", "stop_jobs"]
