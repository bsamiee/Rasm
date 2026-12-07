# [EXPRESSIONS]

## [01]-[PIPELINES_AND_COMPOSITION]

Compose transformations left-to-right with `pipe` for values and `flow` for point-free functions, exposing dual data-first and data-last signatures with `Function.dual`:

```ts
import { Array, Function, Option, String, flow, pipe } from 'effect';

const normalizeTags = (tags: readonly string[]): readonly string[] =>
    pipe(tags, Array.map(flow(String.trim, String.toLowerCase)), Array.filter(String.isNonEmpty), Array.dedupe);

const clampStep: {
    (max: number): (value: number) => number;
    (value: number, max: number): number;
} = Function.dual(2, (value: number, max: number): number => Math.min(value, max));

const sample = pipe([' Alpha ', '', 'alpha', 'Beta'], normalizeTags, Array.head, Option.getOrElse(() => 'default'));
```

- Prefer `flow` when its first step fixes input type (`flow(String.trim, String.toLowerCase)`); opening `flow` with `Array.map` widens to `any`
- Use `Function.dual(arity, body)` or predicate `Function.dual(isDataFirst, body)` for operations called standalone and inside `pipe`
- Partially apply data-last combinators (`Array.map(f)`, `Record.get(key)`, `Struct.get('id')`) instead of writing forwarding lambdas `(x) => x.id`
- Keep every function body a single expression or linear generator; avoid `let` reassignment, early-return cascades, and nested ternaries

## [02]-[PATTERN_MATCHING]

Replace `if`/`else`, `switch`, and nested ternaries with total `Match` matchers that check exhaustiveness at compile time:

```ts
import { Boolean, Filter, Match } from 'effect';

type Command =
    | { readonly _tag: 'Create'; readonly title: string }
    | { readonly _tag: 'Rename'; readonly id: string; readonly title: string }
    | { readonly _tag: 'Delete'; readonly id: string; readonly force: boolean };

const describeCommand = Match.type<Command>().pipe(
    Match.tagsExhaustive({
        Create: ({ title }) => `create:${title}`,
        Rename: ({ id, title }) => `rename:${id}:${title}`,
        Delete: ({ id, force }) => Boolean.match(force, { onFalse: () => `delete:${id}`, onTrue: () => `purge:${id}` }),
    }),
);

const classifyScore = Match.fn((score: number) => score).pipe(
    Match.whenFilter(Filter.fromPredicate((n: number) => n >= 90), () => 'high'),
    Match.whenFilter(Filter.fromPredicate((n: number) => n >= 50), () => 'medium'),
    Match.orElse(() => 'low'),
);
```

Select the `Match` entry point matching discrimination shape:
- `Match.type<T>()` builds a reusable compiled matcher once at module scope; `Match.value(x)` matches an immediate value
- `Match.typeTags<T>()` and `Match.valueTags(x, handlers)` dispatch directly on `_tag` without chaining `.pipe(Match.tagsExhaustive(...))`
- `Match.discriminatorsExhaustive('kind')(handlers)` matches unions keyed on custom discriminant properties
- `Match.literalsExhaustive(handlers)` and `Match.literals(handlers)` match finite literal unions with zero string fallthrough
- `Match.fn((...args) => target)` matches a projected value while forwarding every original argument to each arm handler
- `Match.whenFilter(filter, handler)` narrows via `Filter` without shrinking `Remaining`; close with `Match.orElse`, `Match.option`, or `Match.result`
- `Match.whenAnd`, `Match.whenOr`, `Match.tagStartsWith`, and `Match.not` combine structural patterns without nested conditionals
- Close exhaustive matchers (`Remaining` is `never`) with `Match.exhaustive`, and partial ones with `orElse`, `orElseAbsurd`, `option`, or `result`

## [03]-[FILTERS_AND_PREDICATES]

Model validation, narrowing, and partitioning as composable `Filter` and `Predicate` algebras in place of ad-hoc boolean functions:

```ts
import { Array, Filter, Predicate, pipe } from 'effect';

interface Task {
    readonly _tag: 'Task';
    readonly priority: number;
    readonly label: string;
}

type Entry = Task | { readonly _tag: 'Note'; readonly body: string };

const isUrgentTask = Predicate.Struct({
    priority: (n: number) => n >= 8,
    label: Predicate.isString,
});

const parseHighPriorityLabel = pipe(
    Filter.tagged<Entry>()('Task'),
    Filter.compose(Filter.fromPredicate(isUrgentTask)),
    Filter.map((task) => task.label),
);

const selectLabels = (inputs: readonly Entry[]) => Array.filterMap(inputs, parseHighPriorityLabel);
```

- Combine `Predicate` guards with `and`, `or`, `not`, `compose`, `mapInput`, `Predicate.Struct`, and `Predicate.Tuple`
- Use `Predicate.isTagged`, `hasProperty`, `isObject`, and `isNotUndefined` for structural narrowing at unknown boundaries
- Build narrowing parsers with `Filter.make`, `fromPredicate`, `fromPredicateOption`, `tagged`, `reason`, `has`, `equals`, and `instanceOf`
- Compose filters with `Filter.compose`, `composePassthrough`, `or`, `zip`, `zipWith`, `andLeft`, and `andRight`
- Lift effectful narrowing through `Filter.makeEffect`, and convert filters back via `Filter.toOption`, `Filter.toResult`, or `Filter.toPredicate`

## [04]-[DISPATCH_AND_RULE_TABLES]

Express static multi-way dispatch and ordered decision rules as data tables in place of branching trees:

```ts
import { Array, Option } from 'effect';

type Tier = 'free' | 'pro' | 'enterprise';

const Quotas = {
    free: { maxProjects: 3, rateLimit: 60 },
    pro: { maxProjects: 50, rateLimit: 600 },
    enterprise: { maxProjects: 500, rateLimit: 6000 },
} as const satisfies Record<Tier, { readonly maxProjects: number; readonly rateLimit: number }>;

const Rules: readonly (readonly [(n: number) => boolean, string])[] = [
    [(n) => n === 0, 'empty'],
    [(n) => n < 10, 'small'],
    [(n) => n < 100, 'medium'],
];

const classifyCount = (count: number): string =>
    Option.getOrElse(
        Array.findFirst(Rules, ([matches]) => matches(count)).pipe(Option.map(([, label]) => label)),
        () => 'large',
    );
```

- Key dispatch records by exact union members with `satisfies Record<Key, Handler>`, failing compilation whenever a new variant lacks an entry
- Evaluate ordered predicate rules through `Array.findFirst`, passing either a predicate or a mapping function `(rule) => Option<B>`
- Keep lookup tables immutable and derived from domain types in place of repeating keys in parallel switch statements

## [05]-[EFFECT_FUNCTIONS_AND_ITERATION]

Wrap effectful functions with `Effect.fn`, `Effect.fnUntraced`, or `Effect.fnUntracedEager`, attaching post-processing combinators as trailing arguments:

```ts
import { Effect } from 'effect';

const loadItem = Effect.fn('Catalog.loadItem')(
    function* (id: string) {
        const normalized = yield* Effect.succeed(id.trim());
        return { id: normalized };
    },
    (effect, id) => Effect.annotateLogs(effect, { itemId: id }),
);

const computeFast = Effect.fnUntracedEager(function* (value: number) {
    const doubled = yield* Effect.succeed(value * 2);
    return doubled + 1;
});
```

- Use `Effect.fn('Service.operation')` on public service operations and boundary workflows for automatic span tracing and stack attribution
- Use `Effect.fnUntraced` for internal helpers where span overhead adds noise
- Use `Effect.fnUntracedEager` on hot synchronous paths: yielded sync steps run eagerly at call time and defer on the first async boundary
- Pass trailing transforms (`Effect.scoped`, `withSpan`, `annotateLogs`, `mapError`) to `Effect.fn` in place of nesting `pipe` inside bodies

Select stack-safe iteration and recursion combinators over imperative loops:

| [INDEX] | [ITERATION_SHAPE]         | [COMBINATOR]                                                |
| :-----: | :------------------------ | :---------------------------------------------------------- |
|  [01]   | Transform every element   | `Array.map`, `Array.flatMap`, `Array.filterMap`             |
|  [02]   | Stateful pass over array  | `Array.mapAccum`, `Array.reduce`, `reducer.combineAll`      |
|  [03]   | Generate from seed        | `Array.unfold` (pure), `Stream.paginate` (effectful)        |
|  [04]   | Effectful batch traversal | `Effect.forEach` with `{ concurrency }`, `Stream.mapEffect` |
|  [05]   | Effectful recurrence      | `Effect.repeat` with `Schedule`, `Stream.paginate`          |
