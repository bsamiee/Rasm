import { layer } from '@effect/platform-node/NodeServices';
import { Shell } from '@rasm/shell/shell';
import { Dialect } from '@rasm/shell/syntax/dialect';
import { Context, Effect, Layer, Option, Record, Struct } from 'effect';
import { processor } from 'sh-syntax/sync';
import { inject } from 'vitest';
import { Oracle } from '#/oracle';

// --- [TYPES] ---------------------------------------------------------------------------

type DialectPayload = Omit<ConstructorParameters<typeof Dialect>[0], 'variables'> & {
    readonly variables: ReadonlyMap<string, string | undefined>;
};

declare module 'vitest' {
    interface ProvidedContext {
        readonly dialects: {
            readonly named: Record<(typeof PROGRAMS)[number], DialectPayload>;
            readonly localized: Record<keyof typeof Oracle.charsets, Record<(typeof PROGRAMS)[number], DialectPayload>>;
        };
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROGRAMS = ['sh', '/bin/sh', 'bash', 'zsh', 'dash'] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const dehydrate = (dialect: Dialect): DialectPayload => ({
    binary: dialect.binary,
    variant: dialect.variant,
    environment: dialect.environment,
    features: dialect.features,
    options: dialect.options,
    builtins: dialect.builtins,
    aliases: dialect.aliases,
    suffixes: dialect.suffixes,
    variables: new Map(Array.from(dialect.variables, ([key, value]) => [key, Option.getOrUndefined(value)])),
    parameters: dialect.parameters,
});
const rehydrate = (payload: DialectPayload): Dialect =>
    new Dialect({
        ...payload,
        variables: new Map(Array.from(payload.variables, ([key, value]) => [key, Option.fromUndefinedOr(value)])),
    });

const probe =
    (shell: Shell['Service'], oracle: Oracle['Service']) =>
    (program: string, given: Readonly<Record<string, string>> = {}, source?: string) =>
        oracle.located(program).pipe(Effect.flatMap((binary) => shell.dialect({ shell: binary, environment: { ...oracle.environment, ...given }, timeout: '2 minutes', ...(source === undefined ? {} : { source }) })));

const host = Layer.mergeAll(Layer.effect(Shell, Shell.make({ processor })), Layer.effect(Oracle, Oracle.make)).pipe(Layer.provideMerge(layer));

// --- [SERVICES] ------------------------------------------------------------------------

class Dialects extends Context.Service<Dialects>()('@rasm/test-shell/dialects', {
    make: Effect.gen(function* () {
        const [shell, oracle] = yield* Effect.all([Shell, Oracle]);
        const snapshot = inject('dialects');
        return {
            probed: probe(shell, oracle),
            named: Record.map(snapshot.named, rehydrate),
            localized: Record.map(snapshot.localized, (group) => Record.map(group, rehydrate)),
        };
    }),
}) {
    static readonly open = Effect.gen(function* () {
        const context = yield* Layer.build(host);
        const dialects = yield* Effect.provideContext(Dialects.make, context);
        return Context.add(context, Dialects, dialects);
    });

    static readonly probe = Effect.gen(function* () {
        const [shell, oracle] = yield* Effect.all([Shell, Oracle]);
        const probed = probe(shell, oracle);
        const named = (given: Readonly<Record<string, string>>) =>
            Effect.all(
                Record.map(Struct.Record(PROGRAMS, given), (environment, program) => probed(program, environment)),
                { concurrency: 'unbounded' },
            );
        const [inherited, localized] = yield* Effect.all([named({}), Effect.all(Record.map(Oracle.charsets, named), { concurrency: 'unbounded' })], { concurrency: 'unbounded' });
        return { named: Record.map(inherited, dehydrate), localized: Record.map(localized, (group) => Record.map(group, dehydrate)) };
    }).pipe(Effect.provide(host));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Dialects };
