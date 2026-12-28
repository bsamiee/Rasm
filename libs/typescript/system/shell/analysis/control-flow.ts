import { Combiner, Data, Effect, HashMap, Iterable, Option, Predicate } from 'effect';
import type { AnalysisContext } from '#/analysis/context';
import { Parameter } from '#/evaluation/parameter';
import { Scope } from '#/evaluation/scope';

// --- [VALUES] --------------------------------------------------------------------------

const outcomes = Option.makeReducer(Combiner.make((left: AnalysisContext, right: AnalysisContext) => left.join(right)));
const succeeded = Parameter.of('0');
const failed = Parameter.of('1');

// --- [TYPES] ---------------------------------------------------------------------------

type End = 'zero' | 'nonzero' | 'returns' | 'exits' | { readonly _tag: 'breaks' | 'continues'; readonly level: number };

class ControlFlow extends Data.Class<{ readonly ends: HashMap.HashMap<End, AnalysisContext> }> {
    static readonly none = new ControlFlow({ ends: HashMap.empty() });

    static of(end: End, context: AnalysisContext): ControlFlow {
        return new ControlFlow({ ends: HashMap.make([end, context]) });
    }

    static succeed(context: AnalysisContext, scope = context.scope): ControlFlow {
        return ControlFlow.of('zero', context.with({ scope: scope.withStatus(succeeded) }));
    }

    static fail(context: AnalysisContext, status = Scope.failed): ControlFlow {
        return ControlFlow.of('nonzero', context.with({ scope: context.scope.withStatus(status) }));
    }

    static unknownStatus(context: AnalysisContext, scope = context.scope): ControlFlow {
        return new ControlFlow({ ends: HashMap.make(['zero', context.with({ scope: scope.withStatus(succeeded) })] as const, ['nonzero', context.with({ scope: scope.withStatus(Scope.failed) })] as const) });
    }

    static decide(truth: Option.Option<boolean>, context: AnalysisContext): ControlFlow {
        return Option.match(truth, { onNone: () => ControlFlow.unknownStatus(context), onSome: (holds) => (holds ? ControlFlow.succeed(context) : ControlFlow.fail(context, failed)) });
    }

    static fromStatus(context: AnalysisContext): ControlFlow {
        return Option.match(context.scope.succeeded, { onNone: () => ControlFlow.unknownStatus(context), onSome: (holds) => ControlFlow.of(holds ? 'zero' : 'nonzero', context) });
    }

    // --- [OUTCOMES]

    static join(flows: Iterable<ControlFlow>): ControlFlow {
        return Iterable.reduce(flows, ControlFlow.none, (left, right) => {
            const first = HashMap.isEmpty(left.ends) ? right : left;
            const combine = () => HashMap.reduce(right.ends, left.ends, (ends, context, end) => HashMap.modifyAt(ends, end, (prior) => outcomes.combine(prior, Option.some(context))));
            return first === right || HashMap.isEmpty(right.ends) ? first : new ControlFlow({ ends: combine() });
        });
    }

    reach(...ends: readonly End[]): Option.Option<AnalysisContext> {
        return outcomes.combineAll(ends.length === 0 ? Iterable.map(HashMap.values(this.ends), Option.some) : ends.map((end) => HashMap.get(this.ends, end)));
    }

    map(change: (context: AnalysisContext, end: End) => AnalysisContext): ControlFlow {
        return new ControlFlow({ ends: HashMap.map(this.ends, change) });
    }

    // --- [TRANSITIONS]

    route(arms: Readonly<Partial<Record<Extract<End, string>, (context: AnalysisContext) => ControlFlow>>>): ControlFlow {
        return ControlFlow.join(Iterable.map(this.ends, ([end, context]) => (Predicate.isString(end) ? arms[end]?.(context) : undefined) ?? ControlFlow.of(end, context)));
    }

    without(...ends: readonly End[]): ControlFlow {
        return new ControlFlow({ ends: HashMap.removeMany(this.ends, ends) });
    }

    follow<E, R>(next: (context: AnalysisContext) => Effect.Effect<ControlFlow, E, R>, ...ends: readonly End[]): Effect.Effect<ControlFlow, E, R> {
        return Option.match(this.reach(...ends), { onNone: () => Effect.succeed(this), onSome: (context) => Effect.map(next(context), (flow) => ControlFlow.join([this.without(...ends), flow])) });
    }

    branch<E, R>(zero: (context: AnalysisContext) => Effect.Effect<ControlFlow, E, R>, nonzero: (context: AnalysisContext) => Effect.Effect<ControlFlow, E, R>): Effect.Effect<ControlFlow, E, R> {
        const follow = (end: End, arm: typeof zero) => Option.match(HashMap.get(this.ends, end), { onNone: () => Effect.succeed(ControlFlow.none), onSome: arm });
        return Effect.zipWith(follow('zero', zero), follow('nonzero', nonzero), (met, unmet) => ControlFlow.join([this.without('zero', 'nonzero'), met, unmet]));
    }

    negate(): ControlFlow {
        return this.route({ zero: (context) => ControlFlow.fail(context, failed), nonzero: ControlFlow.succeed });
    }

    settleStatus(end: End): ControlFlow {
        return Option.match(HashMap.get(this.ends, end), { onNone: () => this, onSome: (context) => ControlFlow.join([this.without(end), ControlFlow.fromStatus(context)]) });
    }

    contain(outer: AnalysisContext): ControlFlow {
        return ControlFlow.join(Iterable.map(HashMap.values(this.ends), (after) => ControlFlow.fromStatus(outer.inherit(after).with({ scope: outer.scope.withStatus(after.scope.status) }))));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ControlFlow };
