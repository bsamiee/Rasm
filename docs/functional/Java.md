# [JAVA]

Shapes, signatures, control flow, failure, effects, and derivation in Java 27 with preview features over Vavr and higher-kinded-j.

## [01]-[SHAPES]

Each concept has one declaration: a sealed interface holds its cases and operations, records hold components, and processors write updates:
- Declarations exist for an invariant a decoder enforces, a case consumers match, or a concept's operations, and every other shape stays inferred
- One generic declaration replaces thin siblings: `Id<T>` never reads `T`, so `Item(Id<Item> sku, long cents)` refuses an `Id<Cart>`
- Cases nested in a sealed interface infer `permits`, and a default method's `switch (this)` keeps each operation beside the cases it matches
- Invariants belong to the decoder that builds a record, so canonical constructors hold no `if`, and `Math.addExact` throws on overflow
- `@GeneratePrisms` writes `CartPrisms.active()`, and `@GenerateFocus` (on `Item` too) writes `ActiveFocus.items()` and `ItemFocus.cents()`
- `FocusPath.<Cart>identity().then(CartPrisms.active())` focuses active carts, so `modifyAll` reprices them and returns other cases unchanged
- Generated navigators open `java.util` collections, and `each(EachInstances.fromIterableCollecting(List::ofAll))` opens a Vavr `List`

```java
@GeneratePrisms
sealed interface Cart {
    @GenerateFocus
    record Active(List<Item> items) implements Cart {}
    record Closed(long total) implements Cart {}
    record Empty() implements Cart {}

    default long total() {
        return switch (this) {
            case Active(var items) -> items.foldLeft(0L, (sum, item) -> Math.addExact(sum, item.cents()));
            case Closed(var total) -> total;
            case Empty() -> 0L;
        };
    }
}

record Id<T>(UUID value) {}
```

## [02]-[FUNCTIONS]

Functional interfaces extending `Function1` are algebras: lambdas are their values, defaults their combinators, statics their constructors, and `compose`, `memoized`, and `partial` come from `Function1`:
- `then` is Kleisli composition, and `all` folds from `Either::right`, so an empty `Seq` accepts every cart and no rule needs a class
- `FunctionN.of(method)` lifts a method once: `apply` with fewer arguments returns the rest, `curried()` one-argument stages, `tupled()` a row reader
- Parameters run from most stable to the data, so `Function3.of(Pricing::quote).apply(rate, fee)` returns the data-last stage
- `stages.foldLeft(Function1.identity(), Function1::andThen)` composes plain stages as `all` composes rules
- `Function1.lift(f)` and `liftTry(f)` make a throwing function total over `Option` or `Try`
- Dependencies take the narrowest function type, so a map lookup, a cache, or a lambda fits one `Function1` parameter
- Overload sets collapse into one method over a sealed or bounded parameter (`<R extends Record>`), and long parameter lists into one record

```java
@FunctionalInterface
interface Rule extends Function1<Cart, Either<Fault, Cart>> {
    default Rule then(Rule next) {
        return cart -> apply(cart).flatMap(next);
    }

    static Rule all(Seq<Rule> rules) {
        return rules.foldLeft(Either::right, Rule::then);
    }
}
```

## [03]-[BRANCHING]

Branches are `switch` expressions over a sealed sum, a `Pair` of sums, or a primitive, exhaustive with no `default` arm, one arm listing every pattern sharing a result:
- `Pair.of(cart, command)` is a higher-kinded-j record, so patterns match a cart and a command (`Add(Item item)` or `Pay(long paid)`)
- `Fault.within` refines inside `Either`, so `Pay` takes one arm in place of a guard and its negation
- `case 200, 204 -> OK; case int code when code >= 500 -> RETRY; case int _ -> FAIL;` mixes constants with a primitive pattern
- `switch (express) { case true -> AIR; case false -> GROUND; }` replaces a ternary, and `count instanceof int exact` binds a lossless narrowing
- `Either.cond`, `Validation.cond`, and `Option.when` build carriers from a test, and `Option.when(test, x).forEach(effect)` replaces a lone `if`
- `Predicates.allOf`, `anyOf`, `noneOf`, `instanceOf`, and `isIn` compose conditions as values in place of `&&` chains
- Range chains become a `NavigableMap` from floor to enum constant built from `values()`, read by `floorEntry`

```java
static Either<Fault, Cart> step(Cart cart, Command command) {
    return switch (Pair.of(cart, command)) {
        case Pair(Empty _, Add(var item)) -> Either.right(new Active(List.of(item)));
        case Pair(Active(var items), Add(var item)) -> Either.right(new Active(items.append(item)));
        case Pair(Active active, Pay(var paid)) -> Fault.within(active.total(), paid).map(Closed::new);
        case Pair(Empty _, Pay _), Pair(Closed _, _) -> Either.left(new Rejected(cart, command));
    };
}
```

## [04]-[ITERATION]

Loops become Gatherer stages holding the state a loop kept in locals, Vavr sequence operations, or one fold method on a recursive sum:
- `bundle.fold(Item::cents, totals -> totals.fold(0L, Math::addExact))` totals a `Tree<Item>`, and one `Tree<A>` serves every hierarchy
- `windowSliding(2)` pairs neighbors, `windowFixed(n)` chunks, `scan` emits each running state, `fold` the last, and `andThen` fuses stages
- `Gatherer.of(Integrator.of((_, item, down) -> down.push(item) && !last.test(item)))` emits through a match and stops upstream
- `Stream.iterate(seed, hasNext, next)` and `List.unfoldRight(seed, next)` unfold, `iterate(x, f).gather(windowSliding(2))` meets a fixed point
- `zip(Stream.iterate(base, next))` pairs with a lazy Vavr `Stream`, `zipWithIndex` replaces counters, and `slideBy(key)` groups runs
- `groupingBy(key, () -> new EnumMap<>(Section.class), downstream)` sections in one pass, and `teeing(a, b, Summary::new)` runs both collectors in it
- `Gatherers.mapConcurrent(n, f)` runs at most `n` virtual threads at once and emits in encounter order
- `Trampoline.defer(() -> next)` and `run()` from higher-kinded-j make deep and mutual recursion stack-safe

```java
sealed interface Tree<A> {
    record Leaf<A>(A value) implements Tree<A> {}
    record Node<A>(List<Tree<A>> children) implements Tree<A> {}

    default <B> B fold(Function1<? super A, ? extends B> leaf, Function1<? super List<B>, ? extends B> node) {
        return switch (this) {
            case Leaf<A>(var value) -> leaf.apply(value);
            case Node<A>(var children) -> node.apply(children.map(child -> child.fold(leaf, node)));
        };
    }
}
```

## [05]-[FAILURE]

Expected failures are `Fault` cases inside Vavr carriers, defects stay unchecked exceptions, and checked exceptions convert where they throw:
- Fault cases hold the values that failed, so consumers match `Exceeded(amount, bound)` and render messages from its fields at the boundary
- `within` owns the comparison `step` and `approve` share, and its `Supplier` arguments build only the side the test selects
- `Validation.combine(a, b, c).ap(Line::new)` returns every `Fault` of up to 8 independent inputs, and `flatMap` chains dependent ones
- `Either.traverse` and `sequence` collect every `Left`, and `traverseRight` and `sequenceRight` stop at the first one
- `filterOrElse(test, toLeft)` refines, `orElse(supplier)` falls back, `mapLeft` and `bimap` reshape, `peekLeft` observes, and `fold` eliminates
- `Try` wraps one throwing call: `toEither(f)` or `toValidation(f)` leaves it, and `Try.withResources(open).of(use)` closes each resource
- `attempt` converts `IOException` alone, as `recover(Class, f)` handles that class and `get()` rethrows every other cause

```java
sealed interface Fault {
    record Exceeded(long amount, long bound) implements Fault {}
    record Rejected(Cart cart, Command command) implements Fault {}
    record Unavailable(IOException cause) implements Fault {}

    static Either<Fault, Long> within(long amount, long bound) {
        return Either.cond(amount <= bound, () -> amount, () -> new Exceeded(amount, bound));
    }

    static <A, B> Function1<A, Either<Fault, B>> attempt(CheckedFunction1<? super A, ? extends B> call) {
        return input -> Try.<B>of(() -> call.apply(input))
                .<Either<Fault, B>>map(Either::right)
                .recover(IOException.class, cause -> Either.left(new Unavailable(cause)))
                .get();
    }
}
```

## [06]-[EFFECTS]

Cores return values, shells alone run I/O, bind context, and own threads, and dependencies arrive as records of functions:
- Shells replay a command log through the pure `step` with `foldLeft` over `flatMap`, skipping every command after the first fault
- `StructuredTaskScope<T, R, R_X>` types `join`: `allSuccessfulOrThrow` returns a `List<T>` in fork order, `anySuccessfulOrThrow` the first success
- `CompletionException::new` sets the unchecked exception `join` throws, and forks return `Either`, so a defect alone cancels siblings
- `ScopedValue.where(ACCOUNT, account).call(op)` binds for `op` and every fork inside it, and rethrows the checked type of `op`
- `StructuredTaskScope` forks inherit `ScopedValue` bindings and `Gatherers.mapConcurrent` threads do not, so a concurrent stage reads them first
- `LazyConstant.of(f)`, `List.ofLazy(size, f)`, and `Map.ofLazy(keys, f)` compute once on first read, and the JIT folds `static final` ones

```java
record Checkout(Function1<Id<Cart>, Either<Fault, Long>> total, Function1<Account, Either<Fault, Long>> limit) {
    static final ScopedValue<Account> ACCOUNT = ScopedValue.newInstance();

    Either<Fault, Long> approve(Id<Cart> id) throws InterruptedException {
        try (var scope = StructuredTaskScope.open(
                Joiner.awaitAllSuccessfulOrThrow(CompletionException::new), config -> config.withTimeout(Duration.ofSeconds(2)))) {
            var due = scope.fork(() -> total.apply(id));
            var cap = scope.fork(() -> limit.apply(ACCOUNT.get()));
            scope.join();
            return due.get().flatMap(sum -> cap.get().flatMap(max -> Fault.within(sum, max)));
        }
    }
}
```

## [07]-[DENSITY]

Near-identical declarations collapse into one table keyed by type, one derivation from the declaration, or one annotation processor:
- Enum constants holding method references (`ADD(Math::addExact)`) replace a class or `switch` arm per operation
- `getPermittedSubclasses()`, `getRecordComponents()`, and `values()` enumerate a declaration, so registries and decoders derive from it
- `decode(Class<R>, cells)` zips record components with cells, `Validation.traverse` parses each by `Class<?>`, and `findConstructor` builds `R`
- `distinctBy(Item::sku).toLinkedMap(Item::sku, Item::cents)` replaces each first-wins `toMap` into a `LinkedHashMap`
- On-demand imports shadow `import module java.base;`, so `io.vavr.collection.*` turns unqualified `List`, `Stream`, and `TreeMap` into Vavr's

## [08]-[SMELLS]

Each smell beside its rebuild:

| [INDEX] | [SMELL]                                                  | [REBUILD]                                       |
| :-----: | :------------------------------------------------------- | :---------------------------------------------- |
|  [01]   | One record per entity key                                | `Id<T>` with an unread type parameter           |
|  [02]   | Class hierarchy with a kind field and `instanceof` chain | Sealed interface of records                     |
|  [03]   | Raw or DTO record mirroring a domain record              | Decoder into the domain record                  |
|  [04]   | Compact constructor with `if` and `throw`                | Refusal in the decoder                          |
|  [05]   | Wither method per record component                       | Generated `Focus` path or lens                  |
|  [06]   | Strategy interface with a class per variant              | Lambdas of one `@FunctionalInterface`           |
|  [07]   | Boolean flag parameter selecting behavior                | Enum or sealed parameter matched by `switch`    |
|  [08]   | Local record or nested `Map.entry` pairing values        | `Pair` and its record pattern                   |
|  [09]   | Validator chain with early returns                       | `Rule.all` over a `Seq` of rules                |
|  [10]   | Recursive walker per tree type                           | `fold` on one generic `Tree<A>`                 |
|  [11]   | Parallel lists or accumulators filled by one loop        | One `Seq` of records, each list a `map`         |
|  [12]   | Fields cleared and a step counter mutated per run        | Per-run record threaded by `scan` or `foldLeft` |
|  [13]   | `IntStream.range` reading `get(i - 1)`                   | `windowSliding(2)`                              |
|  [14]   | `IntStream.range` pairing a list with generated values   | `zip(Stream.iterate(base, next))`               |
|  [15]   | String field name or message inside a fault              | Fault case holding the failed values            |
|  [16]   | `try`/`catch` inside lambdas                             | `attempt(call)` or `Function1.liftTry`          |
|  [17]   | `CompletableFuture` with `orTimeout` and `whenComplete`  | `StructuredTaskScope`, `Joiner`, `withTimeout`  |
|  [18]   | Cache read with early returns and `put` in a lambda      | `memoized()`, or `Map.ofLazy` over known keys   |
|  [19]   | Cells decoded by magic index                             | One `decode` over record components             |
|  [20]   | Outcomes filtered once per enum constant                 | One `groupingBy` into an `EnumMap`              |
|  [21]   | Same first-wins `Collectors.toMap` repeated              | `distinctBy(key).toLinkedMap(key, value)`       |
