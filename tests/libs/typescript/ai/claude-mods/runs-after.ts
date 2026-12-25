import { ProcessTable } from '@rasm/process/table';
import { Boolean, type Duration, Effect, Schedule } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const runsAfter = (pid: number, limit: Duration.Input) =>
    ProcessTable.use(({ processes }) => processes).pipe(
        Effect.map((processes) => processes.some((process) => process.pid === pid)),
        Effect.repeat({ until: Boolean.not, schedule: Schedule.spaced('20 millis').pipe(Schedule.upTo({ duration: limit })) }),
        Effect.provide(ProcessTable.layer),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { runsAfter };
