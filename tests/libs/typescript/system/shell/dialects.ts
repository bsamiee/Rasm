import { Shell } from '@rasm/shell/shell';
import { Dialect } from '@rasm/shell/syntax/dialect';
import { Context, Effect, Layer, Option, Record } from 'effect';
import { processor } from 'sh-syntax/sync';
import { inject } from 'vitest';
import { Oracle, oracleLayer } from '#/oracle';

// --- [TYPES] ---------------------------------------------------------------------------

type ShellName = 'sh' | '/bin/sh' | 'bash' | 'zsh' | 'dash';
type DialectPayload = Omit<ConstructorParameters<typeof Dialect>[0], 'variables'> & {
    readonly variables: ReadonlyMap<string, string | undefined>;
};

declare module 'vitest' {
    interface ProvidedContext {
        readonly dialects: {
            readonly named: Record<ShellName, DialectPayload>;
            readonly localized: Record<keyof typeof Oracle.charsets, Record<ShellName, DialectPayload>>;
        };
    }
}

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

// --- [SERVICES] ------------------------------------------------------------------------

class Dialects extends Context.Service<Dialects>()('@rasm/test-shell/dialects', {
    make: Effect.gen(function* () {
        const [shell, oracle] = yield* Effect.all([Shell, Oracle]);
        const snapshot = inject('dialects');
        return {
            probed: (program: string, given: Readonly<Record<string, string>> = {}, source?: string) => Effect.flatMap(oracle.located(program), (binary) => shell.dialect({ shell: binary, environment: { ...oracle.environment, ...given }, timeout: '2 minutes', ...(source === undefined ? {} : { source }) })),
            named: Record.map(snapshot.named, rehydrate),
            localized: Record.map(snapshot.localized, (group) => Record.map(group, rehydrate)),
        };
    }),
}) {
    static readonly probe = Effect.gen(function* () {
        const [shell, oracle] = yield* Effect.all([Shell, Oracle]);
        const probed = (program: string, given: Readonly<Record<string, string>>) => Effect.flatMap(oracle.located(program), (binary) => shell.dialect({ shell: binary, environment: { ...oracle.environment, ...given }, timeout: '2 minutes' }));
        const named = (given: Readonly<Record<string, string>>) => Effect.all({ sh: probed('sh', given), '/bin/sh': probed('/bin/sh', given), bash: probed('bash', given), zsh: probed('zsh', given), dash: probed('dash', given) }, { concurrency: 'unbounded' });
        const [inherited, localized] = yield* Effect.all([named({}), Effect.all(Record.map(Oracle.charsets, named), { concurrency: 'unbounded' })], { concurrency: 'unbounded' });
        return { named: Record.map(inherited, dehydrate), localized: Record.map(localized, (group) => Record.map(group, dehydrate)) };
    });
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const dialectsLayer = Dialects.make.pipe(Layer.effect(Dialects), Layer.provideMerge(Shell.make({ processor }).pipe(Layer.effect(Shell), Layer.provideMerge(oracleLayer))));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Dialects, dialectsLayer };
