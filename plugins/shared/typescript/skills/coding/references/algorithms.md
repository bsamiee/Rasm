# [ALGORITHMS]

## [01]-[GRAPHS]

Represent directed and undirected networks with `Graph`, reading outgoing neighbors through `Graph.successors` and incoming neighbors through `Graph.predecessors`:

```ts
import { Boolean, Graph } from 'effect';

const dependencies = Graph.directed<string, string>((mutable) => {
    const core = Graph.addNode(mutable, 'core');
    const schema = Graph.addNode(mutable, 'schema');
    const app = Graph.addNode(mutable, 'app');
    Graph.addEdge(mutable, app, schema, 'imports');
    Graph.addEdge(mutable, schema, core, 'imports');
});

const order = Boolean.match(Graph.isAcyclic(dependencies), {
    onFalse: () => [],
    onTrue: () => [...Graph.values(Graph.topo(dependencies))],
});
const directDependencies = Graph.successors(dependencies, 2);
const dependents = Graph.predecessors(dependencies, 0);
```

- Build graphs via `Graph.fromSnapshot({ type: 'directed', nodes, edges })` or batched edits in `Graph.directed`, `undirected`, and `mutate`
- Use `Graph.successors` for outgoing edges and `Graph.predecessors` for incoming edges on directed graphs; omit deprecated `Graph.neighborsDirected`
- Traverse via `Graph.dfs`, `bfs`, `dfsPostOrder`, and `topo`, reading lazy walkers via `Graph.values`, `indices`, or `entries`
- Check cycles before `Graph.topo` via `Graph.isAcyclic` or `Graph.findCycle`, resolving cyclic layers via `Graph.stronglyConnectedComponents`
- Compute paths via `Graph.dijkstra`, `astar`, `bellmanFord`, `floydWarshall`, `simplePaths`, and `allShortestPaths`
- Analyze structure via `Graph.transitiveReduction`, `minimumSpanningForest`, `maximumFlow`, `minimumCut`, `bridges`, and `articulationPoints`
- Export visual diagnostics directly through `Graph.toMermaid` and `Graph.toGraphViz`

## [02]-[TRIES_HASH_RINGS_AND_PATH_FILTERS]

Use specialized indexing and matching structures in `effect` instead of regex loops, linear scans, or ad-hoc modulo sharding:

```ts
import { Glob, HashRing, IgnoreFile, PathFilter, PrimaryKey, Trie } from 'effect';

const routes = Trie.make(['/api', 'api'], ['/api/v2', 'api-v2'], ['/assets', 'static']);
const owner = Trie.longestPrefixOf(routes, '/api/v2/items');

const makeShard = (name: string): PrimaryKey.PrimaryKey & { readonly name: string } => ({
    name,
    [PrimaryKey.symbol]: () => name,
});

const ring = HashRing.make<ReturnType<typeof makeShard>>().pipe(
    HashRing.addMany([makeShard('s1'), makeShard('s2')], { weight: 1 }),
);

const ignoreRules = IgnoreFile.gitignore('dist/\n*.log\n!important.log\n');
const sourceMatcher = Glob.make('src/**/*.ts');
const kept = Glob.match(sourceMatcher, 'src/index.ts') && !PathFilter.excludes(ignoreRules, 'src/index.ts');
```

- Query prefix ownership via `Trie.longestPrefixOf` and candidates via `Trie.keysWithPrefix`, `valuesWithPrefix`, and `entriesWithPrefix`
- Route keys stably across dynamic shards with `HashRing.make`, `add`, `addMany`, `remove`, and `get` over `PrimaryKey` nodes
- Match glob patterns through compiled `Glob.make` / `Glob.match` / `Glob.escape` in place of hand-written wildcard regexes
- Parse ignore rules via `IgnoreFile.gitignore` and `dockerignore`, composing via `PathFilter.select`, `include`, `exclude`, `concat`, and `restrict`

## [03]-[CODE_GENERATION]

Generate collision-free TypeScript modules with `Codegen`, preserving identifier bindings, imports, and initialization order automatically:

```ts
import { Codegen, Option, Schema, SchemaRepresentation } from 'effect';

const module = new Codegen.Module();
const representation = SchemaRepresentation.toRepresentation(Schema.NonEmptyString.ast);
const schemas = module.addSchemas({ Title: representation.representation }, { references: representation.references });
const titleBinding = Option.fromUndefinedOr(schemas.get('Title'));
const helper = Codegen.importNamed('effect', 'Option');
const entry = module.declare('parseTitle');

const source = Option.match(titleBinding, {
    onNone: () => '',
    onSome: (binding) =>
        module
            .define(entry, [Codegen.code`export const ${entry} = (value: unknown) => ${helper}.some(${binding})`], [binding])
            .print(),
});
```

- Allocate declarations via `module.declare(preferredName)` and nested scopes via `module.scope(parent)` for deterministic disambiguation
- Declare imports via `Codegen.importNamed`, `importNamespace`, and `importDefault` without hand-merging import statements
- Assemble fragments via `Codegen.code`, `join`, `indent`, `deferred`, `literal`, `propertyKey`, and `docComment`
- Emit schemas directly from AST representations with `module.addSchemas`, supplying eager initialization dependencies to `module.define`

## [04]-[PURE_TREE_INDEXING_AND_EVALUATION]

Index foreign syntax trees purely without mutable push accumulators, carrying state explicitly through recursive evaluators and abstract domains:

```ts
import { Array, Data, Equal, Match, Option } from 'effect';

interface SyntaxNode {
    readonly kind: string;
    readonly children: readonly SyntaxNode[];
}

interface NodeLink {
    readonly node: SyntaxNode;
    readonly parent: Option.Option<SyntaxNode>;
    readonly index: number;
}

const collectLinks = (node: SyntaxNode, parent: Option.Option<SyntaxNode> = Option.none(), index = 0): readonly NodeLink[] => [
    { node: Equal.byReferenceUnsafe(node), parent, index },
    ...Array.flatMap(node.children, (child, childIndex) => collectLinks(child, Option.some(node), childIndex)),
];

type DomainValue = Data.TaggedEnum<{
    readonly Known: { readonly value: bigint };
    readonly Unknown: object;
    readonly Refused: { readonly reason: string };
}>;
const DomainValue = Data.taggedEnum<DomainValue>();

const liftBinary = (left: DomainValue, right: DomainValue, apply: (a: bigint, b: bigint) => DomainValue): DomainValue =>
    Match.value([left, right] as const).pipe(
        Match.when([{ _tag: 'Refused' }, Match.any], ([refused]) => refused),
        Match.when([Match.any, { _tag: 'Refused' }], ([, refused]) => refused),
        Match.when([{ _tag: 'Known' }, { _tag: 'Known' }], ([a, b]) => apply(a.value, b.value)),
        Match.orElse(() => DomainValue.Unknown()),
    );
```

- Derive bottom-up tree facts in one `Array.reduceRight` pass over pre-order links, and unfold ancestor chains via `Array.unfold` over a parent `Map`
- Thread evaluation environments explicitly as `(node, state) => readonly [nextState, value]`, folding child lists with `Array.mapAccum`
- Guard recursive name resolution with a visited `HashSet` in place of arbitrary depth counters, returning `Refused` on cycles
- Model partial knowledge as a `Data.TaggedEnum` (`Known`, `Unknown`, `Refused`), joining branches via `Option.makeReducer(Combiner.make(join))`

## [05]-[FIXED_POINTS_AND_SPAN_REWRITING]

Run iterative convergence loops with `Stream.paginate` (zero stack growth) and validate batched source edits before splicing once:

```ts
import { Array, Effect, Equal, Option, Result, Stream } from 'effect';

interface SpanEdit {
    readonly start: number;
    readonly end: number;
    readonly replacement: string;
}

const converge = <S>(initial: S, step: (state: S) => S) =>
    Stream.paginate(initial, (current) => {
        const next = step(current);
        return Effect.succeed([[next], Option.liftPredicate(next, (candidate) => !Equal.equals(candidate, current))] as const);
    }).pipe(Stream.runLast);

const applySpans = (source: string, edits: readonly SpanEdit[]): Result.Result<string, number> =>
    Result.gen(function* () {
        const sorted = edits.toSorted((left, right) => left.start - right.start || left.end - right.end);
        const overlap = Array.findFirst(Array.window(sorted, 2), ([left, right]) => right.start < left.end);
        yield* Option.match(overlap, { onNone: () => Result.void, onSome: ([, right]) => Result.fail(right.start) });
        const [cursor, chunks] = Array.mapAccum(sorted, 0, (at, { start, end, replacement }) => [end, `${source.slice(at, start)}${replacement}`]);
        return `${chunks.join('')}${source.slice(cursor)}`;
    });
```

- Track visited states in a `HashSet` during worklist fixed points, halting cyclic rewrites deterministically without divergence
- Read converged values with `Stream.runLast` or aggregate per-round diagnostics with `Stream.runFold`
- Validate every span edit and reject overlaps before splicing once with `Array.mapAccum`, avoiding quadratic string rebuilding
- Use `Equal.equals` on immutable state values to detect convergence reliably across nested collections and tagged unions
