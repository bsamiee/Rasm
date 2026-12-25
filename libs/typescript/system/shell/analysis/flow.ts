import { Array, Combiner, Data, Effect, Option, Record, Struct } from 'effect';
import { Origin } from '#/evaluation/origin';
import { Parameter } from '#/evaluation/parameter';
import type { Scope } from '#/evaluation/scope';

// --- [VALUES] --------------------------------------------------------------------------

const reached = Option.makeReducer(Combiner.make((left: Scope, right: Scope) => left.join(right)));
const channels = Struct.Record(['zero', 'nonzero', 'breaks', 'continues', 'returns', 'exits'], reached);
const { initialValue, combineAll } = Struct.makeReducer(channels);
const succeeded = Parameter.of('0');
const failed = Parameter.unknown([Origin.Failure()]);

// --- [TYPES] ---------------------------------------------------------------------------

type Channel = keyof typeof channels;

class Flow extends Data.Class<Record.ReadonlyRecord<Channel, Option.Option<Scope>>> {
    static readonly none = new Flow(initialValue);

    static of(channel: Channel, scope: Scope): Flow {
        return new Flow({ ...initialValue, [channel]: Option.some(scope) });
    }

    static succeed(scope: Scope): Flow {
        return Flow.of('zero', scope.exited(succeeded));
    }

    static fail(scope: Scope): Flow {
        return Flow.of('nonzero', scope.exited(failed));
    }

    static decide(truth: Option.Option<boolean>, scope: Scope): Flow {
        return Option.match(truth, { onNone: () => Flow.join([Flow.succeed(scope), Flow.fail(scope)]), onSome: (holds) => (holds ? Flow.succeed(scope) : Flow.fail(scope)) });
    }

    static either(scope: Scope): Flow {
        return Flow.decide(Option.none(), scope);
    }

    static join(flows: readonly Flow[]): Flow {
        return new Flow(combineAll(flows));
    }

    reach(...from: readonly Channel[]): Option.Option<Scope> {
        return reached.combineAll(from.map((channel) => this[channel]));
    }

    route<C extends Channel>(sources: Record.ReadonlyRecord<C, readonly Channel[]>): Flow {
        return new Flow({ ...this, ...Record.map(sources, (from) => this.reach(...from)) });
    }

    branch<C extends Channel, E, R>(arms: Record.ReadonlyRecord<C, (scope: Scope) => Effect.Effect<Flow, E, R>>): Effect.Effect<Flow, E, R> {
        const ran = Effect.forEach(Record.toEntries(arms), ([channel, arm]) => Option.match(this[channel], { onNone: () => Effect.succeed(Flow.none), onSome: arm }));
        return Effect.map(ran, (flows) => Flow.join([this.route(Record.map(arms, Array.empty<Channel>)), ...flows]));
    }

    map(change: (scope: Scope) => Scope): Flow {
        return new Flow(Record.map(channels, (_, channel) => Option.map(this[channel], change)));
    }

    negate(): Flow {
        return Flow.join([this.route({ zero: [], nonzero: [] }), ...Option.toArray(this.nonzero).map(Flow.succeed), ...Option.toArray(this.zero).map(Flow.fail)]);
    }

    land(...ends: readonly Channel[]): Flow {
        const landed = ends.flatMap((channel) => Option.toArray(this[channel])).map((scope) => Option.match(scope.succeeded, { onNone: () => Flow.either(scope), onSome: (holds) => Flow.of(holds ? 'zero' : 'nonzero', scope) }));
        return Flow.join([new Flow({ ...this, ...Struct.Record(ends, Option.none<Scope>()) }), ...landed]);
    }

    contain(outer: Scope): Flow {
        const { zero, nonzero } = this.land('exits', 'returns', 'breaks', 'continues');
        const left = Option.map(({ status }: Scope) => outer.exited(status));
        return new Flow({ ...initialValue, zero: left(zero), nonzero: left(nonzero) });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Flow };
