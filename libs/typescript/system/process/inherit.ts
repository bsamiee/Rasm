import { Effect, Layer, Stdio } from 'effect';
import { type ChildProcess, ChildProcessSpawner } from 'effect/process';
import { PipelineSpawner } from '#/pipeline-spawner';

// --- [OPERATIONS] ----------------------------------------------------------------------

const inheritProcess = (defaults: ChildProcess.CommandOptions = {}) =>
    Layer.effect(
        ChildProcessSpawner.ChildProcessSpawner,
        Effect.zipWith(ChildProcessSpawner.ChildProcessSpawner, Effect.serviceOption(Stdio.Stdio), (spawner, stdio) => new PipelineSpawner(spawner, defaults, stdio)),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { inheritProcess };
