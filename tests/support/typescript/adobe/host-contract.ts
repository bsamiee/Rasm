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

    #run<R, E, X>(state: Effect.Effect<State, E, R>, execute: (code: string, label: string) => Effect.Effect<unknown, X, R>) {
        const call = this.#call;
        return Effect.fnUntraced(function* ({ name, run, expected }: HostContract<Module, State>['cases'][number]) {
            const opened = yield* state;
            assert.deepStrictEqual(yield* execute(call(run, opened), name), expected(opened));
        });
    }

    onFake<R, E, X, Y>(fake: Layer.Layer<R, E>, { execute, state }: { readonly execute: (code: string, label: string) => Effect.Effect<Option.Option<Schema.Json>, X, R>; readonly state: Effect.Effect<State, Y, R> }): void {
        const run = this.#run(state, (code, name) => Effect.map(execute(`(function body() {\n${code}\n})`, name), Option.getOrUndefined));
        layer(fake, { buildPerTest: true })(`${this.application} fake`, (it) => {
            it.effect.each(this.cases)('$name', run);
        });
    }

    inApplication(): void {
        const opened = AtelierSession.use((session) => Effect.acquireRelease(session.run(this.#call(this.open), this.state), (state) => Effect.orDie(session.run(this.#call(this.close, state), Schema.Unknown))));
        const run = this.#run(opened, (code) => AtelierSession.use((session) => session.run(code, Schema.Unknown)));
        layer(AtelierSession.layer(this.application), { timeout: '5 minutes', excludeTestServices: true })(this.application, (it) => {
            it.effect.each(this.cases)('$name', run);
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { HostContract };
