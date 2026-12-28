import { Combiner, Data, Effect, HashMap, Iterable, Option, Predicate } from 'effect';
import { Parameter } from '#/evaluation/parameter';
import { Scope } from '#/evaluation/scope';

// --- [VALUES] --------------------------------------------------------------------------

const scopes = Option.makeReducer(Combiner.make((left: Scope, right: Scope) => left.join(right)));
const succeeded = Parameter.of('0');
const failed = Parameter.of('1');

// --- [TYPES] ---------------------------------------------------------------------------

type End = 'zero' | 'nonzero' | 'returns' | 'exits' | { readonly _tag: 'breaks' | 'continues'; readonly level: number };

class ControlFlow extends Data.Class<{ readonly ends: HashMap.HashMap<End, Scope> }> {
    static readonly none = new ControlFlow({ ends: HashMap.empty() });

    static of(end: End, scope: Scope): ControlFlow {
        return new ControlFlow({ ends: HashMap.make([end, scope]) });
    }

    static succeed(scope: Scope): ControlFlow {
        return ControlFlow.of('zero', scope.withStatus(succeeded));
    }

    static fail(scope: Scope, status = Scope.failed): ControlFlow {
        return ControlFlow.of('nonzero', scope.withStatus(status));
    }

    static unknownStatus(scope: Scope): ControlFlow {
        return ControlFlow.join([ControlFlow.succeed(scope), ControlFlow.fail(scope)]);
    }

    static decide(truth: Option.Option<boolean>, scope: Scope): ControlFlow {
        return Option.match(truth, { onNone: () => ControlFlow.unknownStatus(scope), onSome: (holds) => (holds ? ControlFlow.succeed(scope) : ControlFlow.fail(scope, failed)) });
    }

    static fromStatus(scope: Scope): ControlFlow {
        return Option.match(scope.succeeded, { onNone: () => ControlFlow.unknownStatus(scope), onSome: (holds) => ControlFlow.of(holds ? 'zero' : 'nonzero', scope) });
    }

    // --- [SCOPES]

    static join(flows: Iterable<ControlFlow>): ControlFlow {
        return Iterable.reduce(flows, ControlFlow.none, (left, right) => (HashMap.isEmpty(left.ends) ? right : new ControlFlow({ ends: HashMap.reduce(right.ends, left.ends, (ends, scope, end) => HashMap.modifyAt(ends, end, (prior) => scopes.combine(prior, Option.some(scope)))) })));
    }

    reach(...ends: readonly End[]): Option.Option<Scope> {
        return scopes.combineAll(ends.length === 0 ? Iterable.map(HashMap.values(this.ends), Option.some) : ends.map((end) => HashMap.get(this.ends, end)));
    }

    map(change: (scope: Scope, end: End) => Scope): ControlFlow {
        return new ControlFlow({ ends: HashMap.map(this.ends, change) });
    }

    // --- [TRANSITIONS]

    route(arms: Readonly<Partial<Record<Extract<End, string>, (scope: Scope) => ControlFlow>>>): ControlFlow {
        return ControlFlow.join(Iterable.map(this.ends, ([end, scope]) => (Predicate.isString(end) ? arms[end]?.(scope) : undefined) ?? ControlFlow.of(end, scope)));
    }

    without(...ends: readonly End[]): ControlFlow {
        return new ControlFlow({ ends: HashMap.removeMany(this.ends, ends) });
    }

    follow<E, R>(next: (scope: Scope) => Effect.Effect<ControlFlow, E, R>, ...ends: readonly End[]): Effect.Effect<ControlFlow, E, R> {
        return Option.match(this.reach(...ends), {
            onNone: () => Effect.succeed(this),
            onSome: (scope) => {
                const remaining = this.without(...ends);
                return HashMap.isEmpty(remaining.ends) ? next(scope) : Effect.map(next(scope), (flow) => ControlFlow.join([remaining, flow]));
            },
        });
    }

    branch<E, R>(zero: (scope: Scope) => Effect.Effect<ControlFlow, E, R>, nonzero: (scope: Scope) => Effect.Effect<ControlFlow, E, R>): Effect.Effect<ControlFlow, E, R> {
        const follow = (end: End, arm: typeof zero) => Option.match(HashMap.get(this.ends, end), { onNone: () => Effect.succeed(ControlFlow.none), onSome: arm });
        return Effect.zipWith(follow('zero', zero), follow('nonzero', nonzero), (met, unmet) => ControlFlow.join([this.without('zero', 'nonzero'), met, unmet]));
    }

    negate(): ControlFlow {
        return this.route({ zero: (scope) => ControlFlow.fail(scope, failed), nonzero: ControlFlow.succeed });
    }

    settleStatus(end: End): ControlFlow {
        return Option.match(HashMap.get(this.ends, end), { onNone: () => this, onSome: (scope) => ControlFlow.join([this.without(end), ControlFlow.fromStatus(scope)]) });
    }

    contain(outer: Scope): ControlFlow {
        return ControlFlow.join(Iterable.map(HashMap.values(this.ends), ({ status }) => ControlFlow.fromStatus(outer.withStatus(status))));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ControlFlow };
