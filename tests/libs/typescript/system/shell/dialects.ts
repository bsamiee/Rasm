import { Shell } from '@rasm/shell/shell';
import { Dialect } from '@rasm/shell/syntax/dialect';
import { Context, Effect, Layer, Option, Record } from 'effect';
import { processor } from 'sh-syntax/sync';
import { inject } from 'vitest';
import { Oracle } from '#/oracle';

// --- [TYPES] ---------------------------------------------------------------------------

type ShellName = 'sh' | '/bin/sh' | 'bash' | 'zsh' | 'dash';
type DialectPayload = Omit<ConstructorParameters<typeof Dialect>[0], 'variables'> & {
    readonly variables: ReadonlyMap<string, string | undefined>;
};

declare module 'vitest' {
    interface ProvidedContext {
        readonly dialects?:
            | {
                  readonly named: Record<ShellName, DialectPayload>;
                  readonly localized: Record<keyof typeof Oracle.charsets, Record<ShellName, DialectPayload>>;
              }
            | undefined;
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
const probeDialects = Effect.gen(function* () {
    const [shell, oracle] = yield* Effect.all([Shell, Oracle]);
    const probed = (program: string, given: Readonly<Record<string, string>> = {}, source?: string) => Effect.flatMap(oracle.located(program), (binary) => shell.dialect({ shell: binary, environment: { ...oracle.environment, ...given }, timeout: '2 minutes', ...(source === undefined ? {} : { source }) }));
    const named = (given: Readonly<Record<string, string>>) => Effect.all({ sh: probed('sh', given), '/bin/sh': probed('/bin/sh', given), bash: probed('bash', given), zsh: probed('zsh', given), dash: probed('dash', given) }, { concurrency: 'unbounded' });
    const [inherited, localized] = yield* Effect.all([named({}), Effect.all(Record.map(Oracle.charsets, named), { concurrency: 'unbounded' })], { concurrency: 'unbounded' });
    return { named: inherited, localized };
});

// --- [SERVICES] ------------------------------------------------------------------------

class Dialects extends Context.Service<Dialects>()('@rasm/test-shell/dialects', {
    make: Effect.gen(function* () {
        const [shell, oracle] = yield* Effect.all([Shell, Oracle]);
        const snapshot = inject('dialects');
        const resolved =
            snapshot === undefined
                ? yield* probeDialects
                : {
                      named: Record.map(snapshot.named, rehydrate),
                      localized: Record.map(snapshot.localized, (group) => Record.map(group, rehydrate)),
                  };
        return {
            probed: (program: string, given: Readonly<Record<string, string>> = {}, source?: string) => Effect.flatMap(oracle.located(program), (binary) => shell.dialect({ shell: binary, environment: { ...oracle.environment, ...given }, timeout: '2 minutes', ...(source === undefined ? {} : { source }) })),
            named: resolved.named,
            localized: resolved.localized,
        };
    }),
}) {
    static readonly probe = Effect.map(probeDialects, ({ named, localized }) => ({
        named: Record.map(named, dehydrate),
        localized: Record.map(localized, (group) => Record.map(group, dehydrate)),
    }));
    static readonly layer = this.make.pipe(Layer.effect(this), Layer.provideMerge(Shell.make({ processor }).pipe(Layer.effect(Shell), Layer.provideMerge(Oracle.layer))));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Dialects };
