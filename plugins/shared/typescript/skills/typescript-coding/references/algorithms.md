# [ALGORITHMS]

## [01]-[GRAPHS]

`Graph` walks, orders, and measures networks, and a cycle comes back as the path that closes it:

```ts
import { Array, Graph, Option, Result } from 'effect';

const buildOrder = <N, E>(graph: Graph.DirectedGraph<N, E>) =>
    Option.match(Graph.findCycle(graph), {
        onNone: () => Result.succeed(Array.fromIterable(Graph.values(Graph.topo(graph)))),
        onSome: ({ path }) => Result.fail(Array.getSomes(Array.map(path, (index) => Graph.getNode(graph, index)))),
    });
```

- `Graph.fromSnapshot({ type, nodes, edges })` builds from stored rows, `directed`, `undirected`, and `mutate` from batched edits
- `Graph.dfs`, `bfs`, `dfsPostOrder`, and `topo` return lazy walkers, read by `Graph.values`, `indices`, or `entries`
- `Graph.successors` and `predecessors` read direct neighbors, and `stronglyConnectedComponents` groups nodes of a cycle
- Paths: `Graph.dijkstra`, `astar`, `bellmanFord`, `floydWarshall`, `simplePaths`, `allShortestPaths`
- Structure: `Graph.transitiveReduction`, `minimumSpanningForest`, `maximumFlow`, `minimumCut`, `bridges`, `articulationPoints`
- `Graph.toMermaid` and `Graph.toGraphViz` print a graph

## [02]-[TRIES_AND_HASH_RINGS]

`Trie` finds the longest registered prefix of a key, and `HashRing` keeps most keys on their shard as shards join or leave:

```ts
import { Array, Data, HashRing, PrimaryKey, Trie } from 'effect';

const ownerOf =
    <A>(routes: Trie.Trie<A>) =>
    (path: string) =>
        Trie.longestPrefixOf(routes, path);

class Shard extends Data.Class<{ readonly name: string }> implements PrimaryKey.PrimaryKey {
    [PrimaryKey.symbol]() {
        return this.name;
    }
}
const assign = (names: ReadonlyArray<string>, slots: number) =>
    HashRing.getShards(
        HashRing.addMany(
            HashRing.make<Shard>(),
            Array.map(names, (name) => new Shard({ name })),
        ),
        slots,
    );
```

- `Trie.keysWithPrefix`, `valuesWithPrefix`, and `entriesWithPrefix` list completions
- `HashRing.add`, `addMany`, and `remove` mutate their ring, `{ weight }` sizing a node's share, and `HashRing.get` routes one key
- Use `typescript:effect` for path and ignore patterns

## [03]-[CODE_GENERATION]

`Codegen.Module` names declarations, writes imports, and orders definitions by their dependencies:

```ts
import { Codegen, Schema, SchemaRepresentation, UndefinedOr, pipe } from 'effect';

const decoderModule = (name: string, schema: Schema.Top) =>
    pipe({ module: new Codegen.Module(), ...SchemaRepresentation.toRepresentation(schema.ast) }, ({ module, representation, references }) =>
        UndefinedOr.map(module.addSchemas({ [name]: representation }, { references }).get(name), (binding) =>
            pipe(module.declare(`decode${name}`), (decode) =>
                module
                    .define(
                        decode,
                        [Codegen.code`export const ${decode} = ${Codegen.importNamed('effect', 'Schema')}.decodeUnknownResult(${binding})`],
                        [binding],
                    )
                    .print(),
            ),
        ),
    );
```

- `module.declare(name)` renames on a collision, `{ exact: true }` throws on one, and `module.scope(parent)` opens a nested scope
- `Codegen.importNamed`, `importNamespace`, and `importDefault` add their import as a template uses them
- Bindings print inside `Codegen.code` alone, and string coercion throws
- `Codegen.join`, `indent`, `literal`, `propertyKey`, and `docComment` build fragments

## [04]-[TREE_FOLDS_AND_LINKS]

Folds take one function per tree case, so each evaluation is a record and recursion stays in one place:

```ts
import { BigInt, Data, HashMap, Match, Option, Result } from 'effect';

type Sum = Data.TaggedEnum<{ Literal: { value: bigint }; Name: { id: string }; Add: { terms: ReadonlyArray<Sum> } }>;

const fold = <B>(algebra: {
    readonly Literal: (leaf: Data.TaggedEnum.Value<Sum, 'Literal'>) => B;
    readonly Name: (leaf: Data.TaggedEnum.Value<Sum, 'Name'>) => B;
    readonly Add: (terms: ReadonlyArray<B>) => B;
}): ((tree: Sum) => B) => Match.typeTags<Sum, B>()({ ...algebra, Add: ({ terms }) => algebra.Add(terms.map(fold(algebra))) });

const evaluate = (scope: HashMap.HashMap<string, Result.Result<bigint, string>>) =>
    fold<Result.Result<Option.Option<bigint>, string>>({
        Literal: ({ value }) => Result.succeedSome(value),
        Name: ({ id }) => Option.match(HashMap.get(scope, id), { onNone: () => Result.succeedNone, onSome: Result.map(Option.some) }),
        Add: (terms) => Result.map(Result.all(terms), (known) => Option.map(Option.all(known), BigInt.sumAll)),
    });
```

`Result<Option<A>, E>` joins partial knowledge by `Result.all` and `Option.all`: a refusal wins, then an unknown, then the value.

Foreign trees that hold no parent get their links from one lazy walk, and a `Map` keys nodes by reference:

```ts
import { Array, Option } from 'effect';

interface Node {
    readonly children: ReadonlyArray<Node>;
}
const links = (node: Node): IteratorObject<readonly [child: Node, parent: Node]> =>
    node.children.values().flatMap((child) => Iterator.concat([[child, node]] as const, links(child)));

const ancestors = (parents: ReadonlyMap<Node, Node>) => (node: Node) =>
    Array.unfold(node, (at) => Option.map(Option.fromUndefinedOr(parents.get(at)), (up) => [up, up]));
```

- `new Map(links(root))` indexes a tree, and `Array.reduceRight` over the same links derives facts from the leaves up
- Collections over a foreign tree take a visit returning `{ emit, recurse }` per node, joined by `flatMap` over children while `recurse` holds
- Package walkers stopping on a `false` return serve walks that collect nothing
- Trees deeper than the call stack fold into `Effect` with children through `Effect.forEach`, as the fiber holds each level
- `Array.mapAccum` threads an environment through child lists as `(state, node) => [next, value]`
- `HashSet` of visited names stops recursive name resolution at a cycle, which becomes a refusal

## [05]-[FIXED_POINTS_AND_SPAN_EDITS]

Fixed points end once a step returns an equal state, and edits splice in one pass after a check of neighbors:

```ts
import { Array, Equal, Function, Iterable, Number, Option, Order, Predicate, Result, pipe } from 'effect';

const converge = <S>(initial: S, step: (state: S) => S) =>
    pipe(
        Iterable.unfold(
            Option.some(initial),
            Option.map((state) => [state, Option.liftPredicate(step(state), Predicate.not(Equal.equals(state)))]),
        ),
        Iterable.reduce(initial, Function.SK),
    );

const splice = (source: string, edits: ReadonlyArray<{ readonly start: number; readonly end: number; readonly text: string }>) =>
    pipe(Array.sort(edits, Order.Struct({ start: Number.Order, end: Number.Order })), (sorted) =>
        Option.match(
            Array.findFirst(Array.window(sorted, 2), ([left, right]) => right.start < left.end),
            {
                onNone: () =>
                    pipe(
                        Array.mapAccum(sorted, 0, (at, { start, end, text }) => [end, source.slice(at, start) + text]),
                        ([cursor, chunks]) => Result.succeed(chunks.join('') + source.slice(cursor)),
                    ),
                onSome: Result.fail,
            },
        ),
    );
```

- `Iterable.scan` in place of `Iterable.reduce` keeps a value per round
- Steps that can oscillate hold a `HashSet` of earlier states and end on a repeat
