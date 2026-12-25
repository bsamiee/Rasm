import type { Provided } from '@rasm/claude-mods/mod';
import { Effect, Formatter, Predicate, Record, Schema, type Scope } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Operation<R> = Effect.Effect<unknown, object, R> | { run(...args: readonly unknown[]): Effect.Effect<unknown, object, R> }['run'];

const Call = Schema.fromJsonString(Schema.Struct({ operation: Schema.TemplateLiteralParser([Schema.String, '.', Schema.String]), args: Schema.Array(Schema.Unknown) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeCall = Schema.decodeEffect(Call);
const describeFailure = (error: object) => (Predicate.hasProperty(error, 'reason') && Predicate.isReadonlyObject(error.reason) ? Record.remove({ ...error.reason }, 'cause') : error);

const evaluate = <A = never>(services: Record.ReadonlyRecord<string, Effect.Effect<Record.ReadonlyRecord<string, Operation<A | Provided | Scope.Scope>>, never, A | Provided | Scope.Scope>>) =>
    Effect.fnUntraced(function* (source: string) {
        const {
            operation: [service, , name],
            args,
        } = yield* decodeCall(source);
        const members = yield* services[service] ?? Effect.succeed<Record.ReadonlyRecord<string, Operation<never>>>({});
        const member = members[name] ?? Effect.die(new Error(`no operation ${service}.${name}`));
        const outcome = yield* Effect.match(Predicate.isFunction(member) ? member(...args) : member, { onSuccess: (value) => ({ value }), onFailure: (error) => ({ failure: describeFailure(error) }) });
        return { text: Formatter.formatJson(outcome), isTextDisplayOnly: true as const };
    }, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { evaluate };
