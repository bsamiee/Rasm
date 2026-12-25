import { Combiner, Data, Effect, Option, Struct } from 'effect';
import { Parameter } from '#/evaluation/parameter';
import { Scope } from '#/evaluation/scope';

// --- [VALUES] --------------------------------------------------------------------------

const joined = Option.makeReducer(Combiner.make((left: Scope, right: Scope) => left.join(right)));
const succeeded = Parameter.of('0');
const failed = Parameter.of('1');

// --- [TYPES] ---------------------------------------------------------------------------

type End = 'zero' | 'nonzero' | 'returns' | 'exits' | `${'breaks' | 'continues'} ${number}`;

class Flow extends Data.Class<{ readonly ends: ReadonlyMap<End, Scope> }> {
    static readonly none = new Flow({ ends: new Map() });

    static of(end: End, scope: Scope): Flow {
        return new Flow({ ends: new Map([[end, scope]]) });
    }

    static succeed(scope: Scope): Flow {
        return Flow.of('zero', scope.withStatus(succeeded));
    }

    static fail(scope: Scope, status = Scope.failed): Flow {
        return Flow.of('nonzero', scope.withStatus(status));
    }

    static decide(truth: Option.Option<boolean>, scope: Scope): Flow {
        return Option.match(truth, { onNone: () => Flow.join([Flow.succeed(scope), Flow.fail(scope)]), onSome: (holds) => (holds ? Flow.succeed(scope) : Flow.fail(scope)) });
    }

    static unknownStatus(scope: Scope): Flow {
        return Flow.decide(Option.none(), scope);
    }

    static join(flows: readonly Flow[]): Flow {
        const [only = Flow.none, ...others] = flows.filter(({ ends }) => ends.size > 0);
        const merged = () =>
            Map.groupBy(
                [only, ...others].flatMap(({ ends }) => [...ends]),
                ([end]) => end,
            )
                .entries()
                .map(([end, reached]) => [end, reached.map(([, scope]) => scope).reduce((left, right) => left.join(right))] as const);
        return others.length === 0 ? only : new Flow({ ends: new Map(merged()) });
    }

    reach(...ends: readonly End[]): Option.Option<Scope> {
        return joined.combineAll(ends.map((end) => Option.fromUndefinedOr(this.ends.get(end))));
    }

    map(change: (scope: Scope) => Scope): Flow {
        return new Flow({ ends: new Map(this.ends.entries().map(([end, scope]) => [end, change(scope)])) });
    }

    // --- [ENDS]

    route(arms: Readonly<Partial<Record<End, (scope: Scope) => Flow>>>): Flow {
        return Flow.join([...this.ends].map(([end, scope]) => arms[end]?.(scope) ?? Flow.of(end, scope)));
    }

    follow<E, R>(next: (scope: Scope) => Effect.Effect<Flow, E, R>, ...ends: readonly End[]): Effect.Effect<Flow, E, R> {
        const others = [...this.ends].filter(([end]) => !ends.includes(end));
        const left = new Flow({ ends: new Map(others) });
        return Option.match(this.reach(...ends), { onNone: () => Effect.succeed(this), onSome: (scope) => (others.length === 0 ? next(scope) : Effect.map(next(scope), (flow) => Flow.join([left, flow]))) });
    }

    branch<E, R>(zero: (scope: Scope) => Effect.Effect<Flow, E, R>, nonzero: (scope: Scope) => Effect.Effect<Flow, E, R>): Effect.Effect<Flow, E, R> {
        const unmet = Option.match(this.reach('nonzero'), { onNone: () => Effect.succeed(Flow.none), onSome: nonzero });
        const met = this.route({ nonzero: () => Flow.none }).follow(zero, 'zero');
        return this.ends.has('nonzero') ? Effect.zipWith(met, unmet, (first, second) => Flow.join([first, second])) : met;
    }

    negate(): Flow {
        return this.route({ zero: (scope) => Flow.fail(scope, failed), nonzero: Flow.succeed });
    }

    settleStatus(...ends: readonly End[]): Flow {
        return this.route(Struct.Record(ends, settle));
    }

    contain(outer: Scope): Flow {
        return Flow.join([...this.ends.values()].map((scope) => settle(scope).map(({ status }) => outer.withStatus(status))));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const settle = (scope: Scope): Flow => Option.match(scope.succeeded, { onNone: () => Flow.unknownStatus(scope), onSome: (holds) => Flow.of(holds ? 'zero' : 'nonzero', scope) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Flow };
