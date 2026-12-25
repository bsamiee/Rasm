import type { Mod } from '@rasm/claude-mods/mod';
import { Effect, Formatter, Predicate, Record, Schema, type Scope } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Call = Schema.fromJsonString(Schema.Struct({ operation: Schema.String, args: Schema.Array(Schema.Unknown) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeCall = Schema.decodeEffect(Call);
const describeFailure = (error: object) => (Predicate.hasProperty(error, 'reason') && Predicate.isReadonlyObject(error.reason) ? Record.remove({ ...error.reason }, 'cause') : error);

const runOperation = <A = never>(services: Record.ReadonlyRecord<string, Effect.Effect<object, object, Mod<A>['Services'] | Scope.Scope>>) => {
    const isOperation = (value: unknown): value is Effect.Effect<unknown, object, Mod<A>['Services'] | Scope.Scope> | { run(...args: readonly unknown[]): Effect.Effect<unknown, object, Mod<A>['Services'] | Scope.Scope> }['run'] => Effect.isEffect(value) || Predicate.isFunction(value);
    return Effect.fnUntraced(function* (source: string) {
        const { operation, args } = yield* decodeCall(source);
        const [name = '', ...path] = operation.split('.');
        const service = yield* services[name] ?? Effect.succeed({});
        const member = path.reduce((owner: unknown, key) => (Predicate.hasProperty(owner, key) ? owner[key] : undefined), service);
        const task = isOperation(member) ? member : Effect.die(new Error(`no operation ${operation}`));
        const outcome = yield* Effect.match(Predicate.isFunction(task) ? task(...args) : task, { onSuccess: (value) => ({ value }), onFailure: (error) => ({ failure: describeFailure(error) }) });
        return { text: Formatter.formatJson(outcome), isTextDisplayOnly: true as const };
    }, Effect.scoped);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { runOperation };
