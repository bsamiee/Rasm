import { Array, Combiner, Data, Effect, Option, Record, Struct } from 'effect';
import { Parameter } from '#/evaluation/parameter';
import type { Scope } from '#/evaluation/scope';

// --- [VALUES] --------------------------------------------------------------------------

const succeeded = Parameter.of('0');
const unsuccessful = Parameter.unknown();
const reached = Option.makeReducer(Combiner.make((left: Scope, right: Scope) => left.join(right)));
const channels = Struct.Record(['zero', 'nonzero', 'breaks', 'continues', 'returns', 'exits'], reached);
const { initialValue, combineAll } = Struct.makeReducer(channels);

// --- [TYPES] ---------------------------------------------------------------------------

type Channel = keyof typeof channels;

class Flow extends Data.Class<Record.ReadonlyRecord<Channel, Option.Option<Scope>>> {
    static of(channel: Channel, scope: Scope): Flow {
        return new Flow({ ...initialValue, [channel]: Option.some(scope) });
    }

    static status(zero: Option.Option<Scope>, nonzero: Option.Option<Scope> = Option.none()): Flow {
        return new Flow({ ...initialValue, zero, nonzero }).#settle();
    }

    static either(scope: Scope): Flow {
        return Flow.status(Option.some(scope), Option.some(scope));
    }

    static join(flows: readonly Flow[]): Flow {
        return new Flow(combineAll(flows));
    }

    static decide(verdict: Option.Option<boolean>, scope: Scope): Flow {
        return Flow.status(Option.contains(verdict, false) ? Option.none() : Option.some(scope), Option.contains(verdict, true) ? Option.none() : Option.some(scope));
    }

    static reach(...scopes: readonly Option.Option<Scope>[]): Option.Option<Scope> {
        return reached.combineAll(scopes);
    }

    #settle(): Flow {
        return new Flow({ ...this, zero: Option.map(this.zero, (scope) => scope.exited(succeeded)), nonzero: Option.map(this.nonzero, (scope) => scope.exited(unsuccessful)) });
    }

    route<C extends Channel>(sources: Record.ReadonlyRecord<C, readonly Channel[]>): Flow {
        return new Flow({ ...this, ...Record.map(sources, (from) => reached.combineAll(from.map((channel) => this[channel]))) });
    }

    branch<C extends Channel, E, R>(arms: Record.ReadonlyRecord<C, (scope: Scope) => Effect.Effect<Flow, E, R>>): Effect.Effect<Flow, E, R> {
        const ran = Effect.forEach(Record.toEntries(arms), ([channel, arm]) => this[channel].pipe(Option.map(arm), Effect.transposeOption));
        return Effect.map(ran, (flows) => Flow.join([this.route(Record.map(arms, Array.empty<Channel>)), ...Array.getSomes(flows)]));
    }

    andThen<E, R>(step: (scope: Scope) => Effect.Effect<Flow, E, R>): Effect.Effect<Flow, E, R> {
        return this.route({ zero: ['zero', 'nonzero'], nonzero: [] }).branch({ zero: step });
    }

    #land(...ends: readonly Channel[]): Flow {
        const landed = ends.map((channel) => {
            const isZero = Option.flatMap(this[channel], ({ status }) => Option.map(status.text, (code) => code === '0'));
            return Flow.status(Option.contains(isZero, false) ? Option.none() : this[channel], Option.contains(isZero, true) ? Option.none() : this[channel]);
        });
        return Flow.join([new Flow({ ...this, ...Struct.Record(ends, Option.none<Scope>()) }), ...landed]);
    }

    contain(outer: Scope): Flow {
        const { zero, nonzero } = this.#land('exits', 'returns', 'breaks', 'continues');
        return Flow.status(Option.as(zero, outer), Option.as(nonzero, outer));
    }

    conclude(change: (scope: Scope) => Scope): Flow {
        const { zero, nonzero, breaks, continues, returns, exits } = this.#land('returns');
        return new Flow(Record.map({ zero, nonzero, breaks, continues, returns, exits }, Option.map(change))).#settle();
    }

    cycle(): Flow {
        return this.route({ continues: ['continues', 'zero', 'nonzero'], zero: [], nonzero: [] });
    }

    leave(): Flow {
        return Flow.join([this.route({ nonzero: [] }), Flow.status(this.nonzero, this.nonzero)]);
    }

    negate(): Flow {
        return this.route({ zero: ['nonzero'], nonzero: ['zero'] }).#settle();
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Flow };
