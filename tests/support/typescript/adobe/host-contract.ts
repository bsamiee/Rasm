import { assert, layer } from '@effect/vitest';
import { Data, Effect, Formatter, type Layer, Option, Schema } from 'effect';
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
    readonly #call = (step: (module: Module, state: State) => unknown, ...states: readonly State[]) => `return (${String(step)})(${[this.module === undefined ? 'app' : `require('${this.module}')`, ...states.map((state) => Formatter.formatJson(state))].slice(0, step.length).join(', ')});`;

    onFake<R, E, X, Y>(fake: Layer.Layer<R, E>, { execute, state }: { readonly execute: (code: string, label: string) => Effect.Effect<Option.Option<Schema.Json>, X, R>; readonly state: Effect.Effect<State, Y, R> }): void {
        const call = this.#call;
        layer(fake, { buildPerTest: true })(`${this.application} fake`, (it) => {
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
        layer(AtelierSession.layer(this.application), { timeout: '5 minutes', excludeTestServices: true })(this.application, (it) => {
            it.effect.each(this.cases)(
                '$name',
                Effect.fnUntraced(function* ({ run, expected }) {
                    const session = yield* AtelierSession;
                    const opened = yield* Effect.acquireRelease(session.run(call(open), state), (openedState) => Effect.orDie(session.run(call(close, openedState), Schema.Unknown)));
                    assert.deepStrictEqual(yield* session.run(call(run, opened), Schema.Unknown), expected(opened));
                }),
            );
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { HostContract };
