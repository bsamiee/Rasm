import { layer } from '@effect/platform-node/NodeServices';
import { Shell } from '@rasm/shell/shell';
import { Dialect } from '@rasm/shell/syntax/dialect';
import { Array, Context, Effect, Layer, Option, Record, Struct } from 'effect';
import { processor } from 'sh-syntax/sync';
import { inject } from 'vitest';
import { RealShell } from '#/real-shell';

// --- [TYPES] ---------------------------------------------------------------------------

declare module 'vitest' {
    interface ProvidedContext {
        readonly dialects: Record<'named' | keyof typeof RealShell.charsets, Record<(typeof PROGRAMS)[number], ReturnType<typeof dehydrate>>>;
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROGRAMS = ['sh', '/bin/sh', 'bash', 'zsh', 'dash'] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const dehydrate = (dialect: Dialect) => ({ ...Struct.pick(dialect, ['binary', 'variant', 'environment', 'features', 'options', 'builtins', 'aliases', 'suffixes', 'parameters']), variables: new Map(dialect.variables.entries().map(([key, value]) => [key, Option.getOrUndefined(value)])) });

const probe =
    (shell: Shell['Service'], realShell: RealShell['Service']) =>
    (program: string, given: Readonly<Record<string, string>> = {}, source?: string) =>
        realShell.locate(program).pipe(Effect.flatMap((binary) => shell.dialect({ shell: binary, environment: { ...realShell.environment, ...given }, timeout: '2 minutes', ...(source !== undefined && { source }) })));

const shellLayers = Layer.mergeAll(Layer.effect(Shell, Shell.make({ processor })), Layer.effect(RealShell, RealShell.make)).pipe(Layer.provideMerge(layer));

// --- [SERVICES] ------------------------------------------------------------------------

class InstalledDialects extends Context.Service<InstalledDialects>()('@rasm/test-shell/installed-dialects/InstalledDialects', {
    make: Effect.gen(function* () {
        const [shell, realShell] = yield* Effect.all([Shell, RealShell]);
        const installed = Record.map(inject('dialects'), (group) => Record.map(group, (payload) => new Dialect({ ...payload, variables: new Map(payload.variables.entries().map(([key, value]) => [key, Option.fromUndefinedOr(value)])) })));
        return {
            ...installed,
            start: Effect.fnUntraced(function* (program: string, { startup, environment, source }: { readonly startup?: string | undefined; readonly environment?: Readonly<Record<string, string>> | undefined; readonly source?: string }) {
                const given = { ...(startup !== undefined && (yield* realShell.startup(program, startup))), ...environment };
                const ready = Array.findFirst(PROGRAMS, (name) => name === program && source === undefined && Record.isEmptyRecord(given));
                return { environment: given, dialect: yield* Option.match(ready, { onNone: () => probe(shell, realShell)(program, given, source), onSome: (name) => Effect.succeed(installed.named[name]) }) };
            }),
        };
    }),
}) {
    static readonly open = InstalledDialects.make.pipe(Layer.effect(InstalledDialects), Layer.provideMerge(shellLayers), Layer.build);

    static readonly probeAll = Effect.gen(function* () {
        const [shell, realShell] = yield* Effect.all([Shell, RealShell]);
        const environments = { named: {}, ...RealShell.charsets };
        return yield* Effect.all(
            Record.map(environments, (environment) =>
                Effect.all(
                    Record.map(Struct.Record(PROGRAMS, environment), (given, program) => Effect.map(probe(shell, realShell)(program, given), dehydrate)),
                    { concurrency: 'unbounded' },
                ),
            ),
            { concurrency: 'unbounded' },
        );
    }).pipe(Effect.provide(shellLayers));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { InstalledDialects };
