import process from 'node:process';
import { SystemLog, SystemSamples, TelemetryError } from '@rasm/telemetry/system';
import { Context, Effect, Layer } from 'effect';
import { UnifiedLog } from '#/log';
import { SystemMetrics } from '#/metrics';

// --- [COMPOSITION] ---------------------------------------------------------------------

const DarwinTelemetry = {
    layer: Effect.all([UnifiedLog, SystemMetrics]).pipe(
        Effect.map(([{ open }, { interfaces, memory, task }]) =>
            Context.make(SystemLog, { open: (subsystem) => open(subsystem).pipe(Effect.mapError(TelemetryError.unavailable(`unified log ${subsystem}`))) }).pipe(
                Context.add(SystemSamples, {
                    interfaces: interfaces.pipe(Effect.mapError(TelemetryError.unavailable('network interface counters'))),
                    memory: memory.pipe(Effect.mapError(TelemetryError.unavailable('virtual memory statistics'))),
                    task: task.pipe(Effect.mapError(TelemetryError.unavailable(`task info of process ${process.pid}`))),
                }),
            ),
        ),
        Layer.effectContext,
        Layer.provide(Layer.merge(UnifiedLog.layer, SystemMetrics.layer)),
    ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { DarwinTelemetry };
