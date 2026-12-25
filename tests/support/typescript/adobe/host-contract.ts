import { assert, layer } from '@effect/vitest';
import { Data, Effect, Formatter, Layer, Option, Schema } from 'effect';
import { AtelierSession } from '#/atelier-session';

// --- [TYPES] ---------------------------------------------------------------------------

class HostContract<Module, State extends Schema.Json> extends Data.Class<{
    readonly application: string;
    readonly module?: string;
    readonly state: Schema.Decoder<State>;
    readonly open: (module: Module) => State | Promise<State>;
    readonly close: (module: Module, state: State) => unknown;
    readonly cases: readonly { readonly name: string; readonly run: (module: Module, state: State) => unknown; readonly expected: (state: State) => Schema.Json }[];
}> {
    readonly #call = (step: (module: Module, state: State) => unknown, ...given: readonly State[]) => `return (${String(step)})(${[this.module === undefined ? 'app' : `require('${this.module}')`, ...given.map((state) => Formatter.formatJson(state))].join(', ')});`;

    onDouble<R, E, X, Y>(double: Layer.Layer<R, E>, { execute, state }: { readonly execute: (code: string, label: string) => Effect.Effect<Option.Option<Schema.Json>, X, R>; readonly state: Effect.Effect<State, Y, R> }): void {
        const call = this.#call;
        layer(double, { buildPerTest: true })(`${this.application} double`, (it) => {
            it.effect.each(this.cases)(
                '$name',
                Effect.fnUntraced(function* ({ name, run, expected }) {
                    const opened = yield* state;
                    const answered = yield* execute(`(function body() {\n${call(run, opened)}\n})`, name);
                    assert.deepStrictEqual(Option.getOrUndefined(answered), expected(opened));
                }),
            );
        });
    }

    inApplication(): void {
        const { open, close, state } = this;
        const call = this.#call;
        layer(Layer.effect(AtelierSession, AtelierSession.make(this.application)), { timeout: '5 minutes', excludeTestServices: true })(this.application, (it) => {
            it.effect.each(this.cases)(
                '$name',
                Effect.fnUntraced(function* ({ run, expected }) {
                    const session = yield* AtelierSession;
                    const opened = yield* Effect.acquireRelease(session.run(call(open), state), (held) => Effect.orDie(session.run(call(close, held), Schema.Unknown)));
                    assert.deepStrictEqual(yield* session.run(call(run, opened), Schema.Unknown), expected(opened));
                }),
            );
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { HostContract };
