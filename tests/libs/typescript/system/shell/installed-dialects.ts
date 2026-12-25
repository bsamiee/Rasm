import { layer } from '@effect/platform-node/NodeServices';
import { Shell } from '@rasm/shell/shell';
import { Dialect } from '@rasm/shell/syntax/dialect';
import { Array, Context, Effect, Layer, Option, Record, Struct } from 'effect';
import { processor } from 'sh-syntax/sync';
import { inject } from 'vitest';
import { InstalledShell } from '#/installed-shell';

// --- [VALUES] --------------------------------------------------------------------------

const PROGRAMS = ['sh', '/bin/sh', 'bash', 'zsh', 'dash'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

declare module 'vitest' {
    interface ProvidedContext {
        readonly dialects: Record<'named' | keyof typeof InstalledShell.charsets, Record<(typeof PROGRAMS)[number], ReturnType<typeof dehydrate>>>;
    }
}

class InstalledDialects extends Context.Service<InstalledDialects>()('@rasm/test-shell/installed-dialects/InstalledDialects', {
    make: Effect.gen(function* () {
        const [shell, installedShell] = yield* Effect.all([Shell, InstalledShell]);
        const installed = Record.map(inject('dialects'), (group) => Record.map(group, (payload) => new Dialect({ ...payload, variables: new Map(payload.variables.entries().map(([key, variable]) => [key, { ...variable, value: Option.fromUndefinedOr(variable.value) }])) })));
        return {
            ...installed,
            start: Effect.fnUntraced(function* (program: string, { startup, environment, sourced }: { readonly startup?: string | undefined; readonly environment?: Readonly<Record<string, string>> | undefined; readonly sourced?: string }) {
                const given = { ...(startup !== undefined && (yield* installedShell.startup(program, startup))), ...environment };
                const ready = Array.findFirst(PROGRAMS, (name) => name === program && sourced === undefined && Record.isEmptyRecord(given));
                return { environment: given, dialect: yield* Option.match(ready, { onNone: () => probe(shell, installedShell, program, given, sourced), onSome: (name) => Effect.succeed(installed.named[name]) }) };
            }),
        };
    }),
}) {
    static readonly layerProbe = Layer.provideMerge(Layer.merge(Shell.layer({ processor }), InstalledShell.layer), layer);
    static readonly layer = Layer.provideMerge(Layer.effect(this, this.make), InstalledDialects.layerProbe);
    static readonly probeAll = Effect.gen(function* () {
        const [shell, installedShell] = yield* Effect.all([Shell, InstalledShell]);
        const environments = { named: {}, ...InstalledShell.charsets };
        return yield* Effect.all(
            Record.map(environments, (environment) =>
                Effect.all(
                    Record.map(Struct.Record(PROGRAMS, environment), (given, program) => Effect.map(probe(shell, installedShell, program, given), dehydrate)),
                    { concurrency: 'unbounded' },
                ),
            ),
            { concurrency: 'unbounded' },
        );
    }).pipe(Effect.provide(InstalledDialects.layerProbe));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const dehydrate = (dialect: Dialect) => ({
    ...Struct.pick(dialect, ['binary', 'variant', 'environment', 'features', 'settings', 'builtins', 'aliases', 'suffixAliases', 'hasAllVariables']),
    variables: new Map(dialect.variables.entries().map(([key, variable]) => [key, { ...variable, value: Option.getOrUndefined(variable.value) }])),
});

const probe = (shell: Shell['Service'], installedShell: InstalledShell['Service'], program: string, given: Readonly<Record<string, string>>, startupFile?: string) =>
    installedShell.locate(program).pipe(Effect.flatMap((binary) => shell.probeDialect({ binary, environment: { ...installedShell.environment, ...given }, timeout: '2 minutes', ...(startupFile !== undefined && { startupFile }) })));

// --- [EXPORTS] -------------------------------------------------------------------------

export { InstalledDialects };
