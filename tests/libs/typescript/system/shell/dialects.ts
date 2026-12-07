import { Shell } from '@rasm/shell/shell';
import { Context, Effect, Layer, Record } from 'effect';
import { processor } from 'sh-syntax/sync';
import { Oracle } from '#/oracle';

// --- [SERVICES] ------------------------------------------------------------------------

class Dialects extends Context.Service<Dialects>()('@rasm/test-shell/dialects', {
    make: Effect.gen(function* () {
        const [shell, oracle] = yield* Effect.all([Shell, Oracle]);
        const probed = (program: string, given: Readonly<Record<string, string>> = {}, source?: string) => Effect.flatMap(oracle.located(program), (binary) => shell.dialect({ shell: binary, environment: { ...oracle.environment, ...given }, timeout: '2 minutes', ...(source === undefined ? {} : { source }) }));
        const named = (given: Readonly<Record<string, string>>) => Effect.all({ sh: probed('sh', given), '/bin/sh': probed('/bin/sh', given), bash: probed('bash', given), zsh: probed('zsh', given), dash: probed('dash', given) }, { concurrency: 'unbounded' });
        const [inherited, localized] = yield* Effect.all([named({}), Effect.all(Record.map(Oracle.charsets, named), { concurrency: 'unbounded' })], { concurrency: 'unbounded' });
        return { probed, named: inherited, localized };
    }),
}) {
    static readonly layer = this.make.pipe(Layer.effect(this), Layer.provideMerge(Shell.make({ processor }).pipe(Layer.effect(Shell), Layer.provideMerge(Oracle.layer))));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Dialects };
