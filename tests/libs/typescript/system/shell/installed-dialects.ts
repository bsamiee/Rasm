import { layer } from '@effect/platform-node/NodeServices';
import { Shell } from '@rasm/shell/shell';
import { Dialect } from '@rasm/shell/syntax/dialect';
import { Context, Effect, Layer, Option, Record, ScopedCache, Struct } from 'effect';
import { processor } from 'sh-syntax/sync';
import { inject } from 'vitest';
import { InstalledShell } from '#/installed-shell';

// --- [VALUES] --------------------------------------------------------------------------

const shellLayer = Layer.provideMerge(Shell.layer({ processor }), layer);

const probeAll = Effect.gen(function* () {
    const [shell, { environment, locate }] = yield* Effect.all([Shell, InstalledShell.prepareEnvironment]);
    const probe = probeWithEnvironment(shell, environment);
    const binaries = yield* Effect.all(
        Record.map(Struct.Record(['/bin/sh', 'bash', 'dash', 'sh', 'zsh'], undefined), (_, program) => locate(program)),
        { concurrency: 'unbounded' },
    );
    const dialects = yield* Effect.all(
        Record.map({ standard: {}, ...InstalledShell.charsets }, (variables) =>
            Effect.all(
                Record.map(binaries, (binary) => Effect.map(probe(binary, variables), toCloneable)),
                { concurrency: 'unbounded' },
            ),
        ),
        { concurrency: 'unbounded' },
    );
    return { environment, dialects };
}).pipe(Effect.provide(shellLayer));

// --- [TYPES] ---------------------------------------------------------------------------

declare module 'vitest' {
    interface ProvidedContext {
        readonly shell: Effect.Success<typeof probeAll>;
    }
}

class InstalledDialects extends Context.Service<InstalledDialects>()('@rasm/test-shell/installed-dialects/InstalledDialects', {
    make: Effect.fnUntraced(function* (dialects: Effect.Success<typeof probeAll>['dialects']) {
        const [shell, installedShell] = yield* Effect.all([Shell, InstalledShell]);
        const installed = Record.map(dialects, (group) => Record.map(group, ({ variables, ...snapshot }) => new Dialect({ ...snapshot, variables: new Map(variables.entries().map(([name, { value, attributes }]) => [name, { value: Option.fromUndefinedOr(value), attributes }])) })));
        const probe = probeWithEnvironment(shell, installedShell.environment);
        const lookup = Effect.fnUntraced(function* ({ program, startup, environment, sourced }: { readonly program: string; readonly startup?: string | undefined; readonly environment?: Dialect['environment'] | undefined; readonly sourced?: string }) {
            const variables = { ...(startup !== undefined && (yield* installedShell.startup(program, startup))), ...environment };
            const ready = sourced === undefined && Record.isEmptyRecord(variables) ? Record.get<string, Dialect>(installed.standard, program) : Option.none<Dialect>();
            const dialect = yield* Option.match(ready, { onNone: () => Effect.flatMap(installedShell.locate(program), (binary) => probe(binary, variables, sourced)), onSome: Effect.succeed });
            return { environment: variables, dialect };
        });
        const startups = yield* ScopedCache.make({ lookup, capacity: Infinity });
        return {
            ...installed,
            shell,
            installedShell,
            start: (program: string, options: Omit<Parameters<typeof lookup>[0], 'program'>) => (options.sourced === undefined && Record.isEmptyRecord(options.environment ?? {}) ? ScopedCache.get(startups, { program, startup: options.startup }) : lookup({ program, ...options })),
        };
    }),
}) {
    static readonly probeAll = probeAll;

    static readonly layer = Layer.suspend(() => {
        const { environment, dialects } = inject('shell');
        return Layer.provideMerge(Layer.effect(this, this.make(dialects)), InstalledShell.layer(environment));
    }).pipe(Layer.provideMerge(shellLayer));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const probeWithEnvironment =
    ({ probeDialect }: Shell['Service'], environment: Dialect['environment']) =>
    (binary: string, variables: Dialect['environment'], startupFile?: string) =>
        probeDialect({ binary, environment: { ...environment, ...variables }, timeout: '2 minutes', ...(startupFile !== undefined && { startupFile }) });

const toCloneable = (dialect: Dialect) => ({ ...Struct.omit({ ...dialect }, ['options']), variables: new Map(dialect.variables.entries().map(([key, variable]) => [key, { ...variable, value: Option.getOrUndefined(variable.value) }])) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { InstalledDialects };
