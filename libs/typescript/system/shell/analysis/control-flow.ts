import { Combiner, Data, Effect, Option, Struct } from 'effect';
import { Parameter } from '#/evaluation/parameter';
import { Scope } from '#/evaluation/scope';

// --- [VALUES] --------------------------------------------------------------------------

const scopeReducer = Option.makeReducer(Combiner.make((left: Scope, right: Scope) => left.join(right)));
const succeeded = Parameter.of('0');
const failed = Parameter.of('1');

// --- [TYPES] ---------------------------------------------------------------------------

type End = 'zero' | 'nonzero' | 'returns' | 'exits' | `${'breaks' | 'continues'} ${number}`;

class ControlFlow extends Data.Class<{ readonly ends: ReadonlyMap<End, Scope> }> {
    static readonly none = new ControlFlow({ ends: new Map() });

    static of(end: End, scope: Scope): ControlFlow {
        return new ControlFlow({ ends: new Map([[end, scope]]) });
    }

    static succeed(scope: Scope): ControlFlow {
        return ControlFlow.of('zero', scope.withStatus(succeeded));
    }

    static fail(scope: Scope, status = Scope.failed): ControlFlow {
        return ControlFlow.of('nonzero', scope.withStatus(status));
    }

    static decide(truth: Option.Option<boolean>, scope: Scope): ControlFlow {
        return Option.match(truth, { onNone: () => ControlFlow.join([ControlFlow.succeed(scope), ControlFlow.fail(scope)]), onSome: (holds) => (holds ? ControlFlow.succeed(scope) : ControlFlow.fail(scope)) });
    }

    static unknownStatus(scope: Scope): ControlFlow {
        return ControlFlow.decide(Option.none(), scope);
    }

    static join(flows: readonly ControlFlow[]): ControlFlow {
        const [only = ControlFlow.none, ...others] = flows.filter(({ ends }) => ends.size > 0);
        const merged = () =>
            Map.groupBy(
                [only, ...others].flatMap(({ ends }) => [...ends]),
                ([end]) => end,
            )
                .entries()
                .map(([end, reached]) => [end, reached.map(([, scope]) => scope).reduce((left, right) => left.join(right))] as const);
        return others.length === 0 ? only : new ControlFlow({ ends: new Map(merged()) });
    }

    reach(...ends: readonly End[]): Option.Option<Scope> {
        return scopeReducer.combineAll(ends.map((end) => Option.fromUndefinedOr(this.ends.get(end))));
    }

    map(change: (scope: Scope) => Scope): ControlFlow {
        return new ControlFlow({ ends: new Map(this.ends.entries().map(([end, scope]) => [end, change(scope)])) });
    }

    // --- [ENDS]

    route(arms: Readonly<Partial<Record<End, (scope: Scope) => ControlFlow>>>): ControlFlow {
        return ControlFlow.join([...this.ends].map(([end, scope]) => arms[end]?.(scope) ?? ControlFlow.of(end, scope)));
    }

    follow<E, R>(next: (scope: Scope) => Effect.Effect<ControlFlow, E, R>, ...ends: readonly End[]): Effect.Effect<ControlFlow, E, R> {
        const others = [...this.ends].filter(([end]) => !ends.includes(end));
        const left = new ControlFlow({ ends: new Map(others) });
        return Option.match(this.reach(...ends), { onNone: () => Effect.succeed(this), onSome: (scope) => (others.length === 0 ? next(scope) : Effect.map(next(scope), (flow) => ControlFlow.join([left, flow]))) });
    }

    branch<E, R>(zero: (scope: Scope) => Effect.Effect<ControlFlow, E, R>, nonzero: (scope: Scope) => Effect.Effect<ControlFlow, E, R>): Effect.Effect<ControlFlow, E, R> {
        const unmet = Option.match(this.reach('nonzero'), { onNone: () => Effect.succeed(ControlFlow.none), onSome: nonzero });
        const met = this.route({ nonzero: () => ControlFlow.none }).follow(zero, 'zero');
        return this.ends.has('nonzero') ? Effect.zipWith(met, unmet, (first, second) => ControlFlow.join([first, second])) : met;
    }

    negate(): ControlFlow {
        return this.route({ zero: (scope) => ControlFlow.fail(scope, failed), nonzero: ControlFlow.succeed });
    }

    settleStatus(...ends: readonly End[]): ControlFlow {
        return this.route(Struct.Record(ends, settle));
    }

    contain(outer: Scope): ControlFlow {
        return ControlFlow.join([...this.ends.values()].map((scope) => settle(scope).map(({ status }) => outer.withStatus(status))));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const settle = (scope: Scope): ControlFlow => Option.match(scope.succeeded, { onNone: () => ControlFlow.unknownStatus(scope), onSome: (holds) => ControlFlow.of(holds ? 'zero' : 'nonzero', scope) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { ControlFlow };
