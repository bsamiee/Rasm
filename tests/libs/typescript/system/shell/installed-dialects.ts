import { layer } from '@effect/platform-node/NodeServices';
import { Shell } from '@rasm/shell/shell';
import { Dialect } from '@rasm/shell/syntax/dialect';
import { Context, Effect, Layer, Option, Record, Struct } from 'effect';
import { processor } from 'sh-syntax/sync';
import { inject } from 'vitest';
import { RealShell } from '#/real-shell';

// --- [TYPES] ---------------------------------------------------------------------------

type DialectPayload = Omit<ConstructorParameters<typeof Dialect>[0], 'variables'> & { readonly variables: ReadonlyMap<string, string | undefined> };

declare module 'vitest' {
    interface ProvidedContext {
        readonly dialects: { readonly named: Record<(typeof PROGRAMS)[number], DialectPayload>; readonly localized: Record<keyof typeof RealShell.charsets, Record<(typeof PROGRAMS)[number], DialectPayload>> };
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROGRAMS = ['sh', '/bin/sh', 'bash', 'zsh', 'dash'] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const dehydrate = (dialect: Dialect): DialectPayload => ({ ...Struct.pick(dialect, ['binary', 'variant', 'environment', 'features', 'options', 'builtins', 'aliases', 'suffixes', 'parameters']), variables: new Map(dialect.variables.entries().map(([key, value]) => [key, Option.getOrUndefined(value)])) });

const rehydrate = (payload: DialectPayload): Dialect => new Dialect({ ...payload, variables: new Map(payload.variables.entries().map(([key, value]) => [key, Option.fromUndefinedOr(value)])) });

const probeDialect =
    (shell: Shell['Service'], realShell: RealShell['Service']) =>
    (program: string, given: Readonly<Record<string, string>> = {}, source?: string) =>
        realShell.locate(program).pipe(Effect.flatMap((binary) => shell.dialect({ shell: binary, environment: { ...realShell.environment, ...given }, timeout: '2 minutes', ...(source !== undefined && { source }) })));

const shellLayers = Layer.mergeAll(Layer.effect(Shell, Shell.make({ processor })), Layer.effect(RealShell, RealShell.make)).pipe(Layer.provideMerge(layer));

// --- [SERVICES] ------------------------------------------------------------------------

class InstalledDialects extends Context.Service<InstalledDialects>()('@rasm/test-shell/installed-dialects/InstalledDialects', {
    make: Effect.gen(function* () {
        const [shell, realShell] = yield* Effect.all([Shell, RealShell]);
        const provided = inject('dialects');
        return { probe: probeDialect(shell, realShell), named: Record.map(provided.named, rehydrate), localized: Record.map(provided.localized, (group) => Record.map(group, rehydrate)) };
    }),
}) {
    static readonly open = InstalledDialects.make.pipe(Layer.effect(InstalledDialects), Layer.provideMerge(shellLayers), Layer.build);

    static readonly probeAll = Effect.gen(function* () {
        const [shell, realShell] = yield* Effect.all([Shell, RealShell]);
        const probe = probeDialect(shell, realShell);
        const named = (given: Readonly<Record<string, string>>) =>
            Effect.all(
                Record.map(Struct.Record(PROGRAMS, given), (environment, program) => probe(program, environment)),
                { concurrency: 'unbounded' },
            );
        const [inherited, localized] = yield* Effect.all([named({}), Effect.all(Record.map(RealShell.charsets, named), { concurrency: 'unbounded' })], { concurrency: 'unbounded' });
        return { named: Record.map(inherited, dehydrate), localized: Record.map(localized, (group) => Record.map(group, dehydrate)) };
    }).pipe(Effect.provide(shellLayers));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { InstalledDialects };
