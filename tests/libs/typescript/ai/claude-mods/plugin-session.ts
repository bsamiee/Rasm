import { join } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { ProcessTable } from '@rasm/process/table';
import { HeadlessSession } from '@rasm/testing-claude-mods/headless-session';
import { Boolean, Context, type Duration, Effect, Layer, Schedule, type Schema, Struct } from 'effect';
import { inject } from 'vitest';
import { evaluate } from '#/sample-plugin/evaluate';

// --- [TYPES] ---------------------------------------------------------------------------

class PluginSession extends Context.Service<PluginSession>()('@rasm/test-claude-mods/plugin-session/PluginSession', {
    make: Effect.fnUntraced(function* (options: Omit<Parameters<typeof HeadlessSession.make>[0], 'plugins'> & { readonly plugin: 'sample-plugin' | 'shell-plugin' }) {
        const session = yield* HeadlessSession.make({ ...Struct.omit(options, ['plugin']), plugins: [join(inject('plugins'), options.plugin)] });
        return { ...session, evaluate: evaluate((call) => session.prompt(`/evaluate ${call}`)) };
    }),
}) {
    static readonly layer = (options: Parameters<typeof PluginSession.make>[0]) => Layer.effect(this, this.make(options)).pipe(Layer.provideMerge(layer));
    static readonly evaluate = (operation: string, ...args: readonly Schema.Json[]) => PluginSession.use((session) => session.evaluate(operation, ...args));
    static readonly runsAfter = (pid: number, limit: Duration.Input) =>
        ProcessTable.use(({ processes }) => processes).pipe(
            Effect.map((processes) => processes.some((process) => process.pid === pid)),
            Effect.repeat({ until: Boolean.not, schedule: Schedule.spaced('20 millis').pipe(Schedule.upTo({ duration: limit })) }),
            Effect.provide(ProcessTable.layer),
        );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { PluginSession };
