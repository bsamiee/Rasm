# [JAVA]

Shapes, signatures, control flow, failure, effects, and derivation in Java 27 with preview features over Vavr and higher-kinded-j.

## [01]-[SHAPES]

Each concept has one declaration: a sealed interface holds its cases and operations, records hold components, and processors write updates:
- Declarations exist for an invariant a constructor or decoder enforces, a case consumers match, or operations they own
- Types read once, argument-only records, owner mirrors (DTO, Raw, Patch, Options), and case lists beside an enum are deleted, inferred, or derived
- One richer type replaces siblings differing by type (phantom type `Id<T>`), by payload (a sealed sum), or by behavior (an enum of method references)
- Cases nested in a sealed interface infer `permits`, and a default method's `switch (this)` keeps each operation beside the cases it matches
- Component types hold invariants before constructors do, so higher-kinded-j `NonEmptyList` makes an `Active` cart with no items unrepresentable
- Compact constructors refuse through calls that throw (`requireNonNull`, `addExact`, `checkIndex`), and every lens write and assembly runs them
- `@GeneratePrisms` and `@GenerateFocus` write `CartPrisms.active()` and `ActiveFocus.items()`, and their composed `AffinePath` skips other cases

```java
@GeneratePrisms
sealed interface Cart {
    @GenerateFocus
    record Active(NonEmptyList<Item> items) implements Cart {}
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

Functional interfaces extending `Function1` are algebras: lambdas are their values, defaults their combinators, statics their constructors:
- `then` is Kleisli composition, and `all` folds it from `Either::right` as `foldLeft(Function1.identity(), Function1::andThen)` folds plain stages
- Parameters run from most stable to the data, so `Function3.of(Pricing::quote).apply(rate, fee)` returns the data-last stage
- `FunctionN` has `curried()`, `tupled()`, `reversed()`, and `memoized()`, and its `lift` and `liftTry` return total forms over `Option` or `Try`
- Dependencies take the narrowest function type, so a map lookup, a cache, or a lambda fits one `Function1` parameter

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

Branches are exhaustive `switch` expressions over a sealed sum, a `Pair` of sums, or a primitive, with no `default` arm:
- `Pair.of(cart, command)` is a higher-kinded-j record, so patterns match a cart and a command (`Add(Item item)` or `Pay(long paid)`)
- One arm lists every pattern sharing a result, and `_` marks each component an arm leaves unread
- `Fault.within` refines inside `Either`, so `Pay` takes one arm in place of a guard and its negation
- `case 200, 204 -> OK; case int code when code >= 500 -> RETRY; case int _ -> FAIL;` mixes constants with a primitive pattern
- `switch (express) { case true -> AIR; case false -> GROUND; }` replaces a ternary, and `count instanceof int exact` binds a lossless narrowing
- `Either.cond`, `Validation.cond`, and `Option.when` build carriers from a test, and `Option.when(test, x).forEach(effect)` replaces a lone `if`
- Range chains become a `NavigableMap` from floor to enum constant built from `values()`, read by `floorEntry`

```java
static Either<Fault, Cart> step(Cart cart, Command command) {
    return switch (Pair.of(cart, command)) {
        case Pair(Empty _, Add(var item)) -> Either.right(new Active(NonEmptyList.single(item)));
        case Pair(Active(var items), Add(var item)) -> Either.right(new Active(items.append(item)));
        case Pair(Active active, Pay(var paid)) -> Fault.within(active.total(), paid).map(Closed::new);
        case Pair(Empty _, Pay _), Pair(Closed _, _) -> Either.left(new Rejected(cart, command));
    };
}
```

## [04]-[ITERATION]

Loops become Gatherer stages holding the state a loop kept in locals, Vavr sequence operations, or one fold method on a recursive sum:
- `bundle.fold(Item::cents, Monoid.of(0L, Math::addExact)::combineAll)` totals a `Tree<Item>`, and the monoid's identity covers an empty node
- `windowSliding(2)` pairs neighbors, `windowFixed(n)` chunks, `scan` emits each running state, `fold` the last, and `andThen` fuses stages
- `For(rows, columns).yield(Cell::new)` replaces loops nested over a product of sequences
- `Stream.iterate(seed, hasNext, next)` and `List.unfoldRight(seed, next)` unfold, `iterate(x, f).gather(windowSliding(2))` meets a fixed point
- `zip(Stream.iterate(base, next))` pairs with a lazy Vavr `Stream`, `zipWithIndex` replaces counters, and `slideBy(key)` groups runs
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
- `For(first, a -> next(a), (a, b) -> last(a, b)).yield(f)` chains dependent steps with every bound value in scope, in place of nested `flatMap`
- `Either.traverse` and `sequence` collect every `Left`, and `traverseRight` and `sequenceRight` stop at the first one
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
        return input -> Try.of(() -> Either.<Fault, B>right(call.apply(input)))
                .recover(IOException.class, cause -> Either.left(new Unavailable(cause)))
                .get();
    }
}
```

## [06]-[EFFECTS]

Cores return values, and shells alone run I/O, bind context, and own threads:
- `decide(State, Command)` returns `Either<Fault, Seq<Event>>`, `evolve(State, Event)` returns `State`, and shells rebuild state by `foldLeft`
- Forks precede `join`, and Java has no expression form for that sequence, so a shell holds one `try`-with-resources statement per scope
- `StructuredTaskScope<T, R, R_X>` types `join`: `allSuccessfulOrThrow` returns a `List<T>` in fork order, `anySuccessfulOrThrow` the first success
- `CompletionException::new` sets the unchecked exception `join` throws, and forks return `Either`, so a defect alone cancels siblings
- `ScopedValue.where(ACCOUNT, account).call(op)` binds for `op` and every fork inside it, and rethrows the checked type of `op`
- `Gatherers.mapConcurrent(n, f)` runs at most `n` virtual threads in encounter order, and its threads inherit no `ScopedValue` binding
- `LazyConstant.of(f)`, `List.ofLazy(size, f)`, and `Map.ofLazy(keys, f)` compute once on first read, and the JIT can fold `static final` ones

```java
record Checkout(Function1<Id<Cart>, Either<Fault, Long>> total, Function1<Account, Either<Fault, Long>> limit) {
    static final ScopedValue<Account> ACCOUNT = ScopedValue.newInstance();

    Either<Fault, Long> approve(Id<Cart> id) throws InterruptedException {
        try (var scope = StructuredTaskScope.open(
                Joiner.awaitAllSuccessfulOrThrow(CompletionException::new),
                config -> config.withTimeout(Duration.ofSeconds(2)))) {
            var due = scope.fork(() -> total.apply(id));
            var cap = scope.fork(() -> limit.apply(ACCOUNT.get()));
            scope.join();
            return due.get().flatMap(sum -> cap.get().flatMap(max -> Fault.within(sum, max)));
        }
    }
}
```

## [07]-[DENSITY]

Near-identical declarations collapse into one generic method, one table keyed by type, one derivation from the declaration, or one processor:
- Enum constants holding method references (`ADD(Math::addExact)`) replace a class or `switch` arm per operation
- `getPermittedSubclasses()`, `getRecordComponents()`, and `values()` enumerate a declaration, so registries and decoders derive from it
- `@GenerateAssembly` replaces `Validation.combine(a, b).ap(Item::new)`, positional and capped at 8 inputs, with stages in component order
- Each stage prefixes its `FieldError` paths with its component name, and `assemble()` returns a constructor throw as a `FieldError`
- `@GenerateMapping` derives `build` and accumulating `parse` against a wire record another system owns, with `StandardCodecs` leaves
- On-demand imports shadow `import module java.base;`, so `io.vavr.collection.*` turns unqualified `List`, `Stream`, and `TreeMap` into Vavr's

```java
@GenerateAssembly
record Item(Id<Item> sku, long cents) {
    static Validated<NonEmptyList<FieldError>, Item> parse(String sku, String cents) {
        return ItemAssembly.fields()
                .sku(uuid().parse(sku).map(Id::new))
                .cents(longFromString().parse(cents))
                .assemble();
    }
}
```

## [08]-[SMELLS]

Each smell beside its rebuild:

| [INDEX] | [SMELL]                                                  | [REBUILD]                                       |
| :-----: | :------------------------------------------------------- | :---------------------------------------------- |
|  [01]   | One record per entity key                                | `Id<T>` with an unread type parameter           |
|  [02]   | Class hierarchy with a kind field and `instanceof` chain | Sealed interface of records                     |
|  [03]   | Raw or DTO record mirroring a domain record              | Assembly or decoder into the domain record      |
|  [04]   | Compact constructor with `if` and `throw`                | Narrower component type or a throwing check     |
|  [05]   | Withers or a `Patch` record restating components         | Generated `Focus` path or lens                  |
|  [06]   | `switch` or list restating an enum's constants           | Field on each constant, read through `values()` |
|  [07]   | Strategy interface with a class per variant              | Lambdas of one `@FunctionalInterface`           |
|  [08]   | Boolean flag parameter selecting behavior                | Enum or sealed parameter matched by `switch`    |
|  [09]   | Local record or nested `Map.entry` pairing values        | `Pair` and its record pattern                   |
|  [10]   | Recursive walker per tree type                           | `fold` on one generic `Tree<A>`                 |
|  [11]   | Parallel lists or accumulators filled by one loop        | One `Seq` of records, each list a `map`         |
|  [12]   | `CompletableFuture` with `orTimeout` and `whenComplete`  | `StructuredTaskScope`, `Joiner`, `withTimeout`  |
|  [13]   | Cache read with early returns and `put` in a lambda      | `memoized()`, or `Map.ofLazy` over known keys   |
|  [14]   | Same first-wins `Collectors.toMap` repeated              | `distinctBy(key).toLinkedMap(key, value)`       |
