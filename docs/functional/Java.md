# [JAVA]

Shapes, signatures, control flow, failure, effects, and derivation in Java 27 with preview features over Vavr and higher-kinded-j.

## [01]-[SHAPES]

Each concept has one owner: a sealed interface holds its cases and operations, a record holds one invariant, and generated optics hold updates:
- Cases nested in a sealed interface infer `permits`, and factories typed as the interface keep inference off the narrowest case
- `Id<T>` never reads `T`, so `Id<Order>` refuses an `Id<Item>`, and one declaration types every key
- Compact constructors reject defects, and a `Money(String decimal)` prologue computes `exact` before `this(exact.longValueExact())`
- `ZERO` and `plus` make `Money` a monoid, so totals are `foldLeft(Money.ZERO, Money::plus)` and empty input needs no branch
- `@GenerateFocus` (on `Account` and `Address` too) writes navigators, `@GenerateLenses` (on `Item` too) lenses, `@GeneratePrisms` prisms
- `@GenerateTraversals` covers Vavr `List` fields, optics replace withers with data last (`CITY.modify(f, order)`), `PAID.modify` skips other cases

```java
@GeneratePrisms
sealed interface Status {
    @GenerateLenses
    record Paid(Money total) implements Status {}
    record Open() implements Status {}
}

@GenerateFocus
@GenerateTraversals
record Order(Id<Order> id, Account account, List<Item> items, Status status) {
    static final FocusPath<Order, String> CITY = OrderFocus.account().address().city();
    static final AffinePath<Order, Money> PAID = OrderFocus.status().via(StatusPrisms.paid()).then(PaidLenses.total());
    static final Traversal<Order, Money> PRICES = OrderTraversals.items().andThen(ItemLenses.price());
}

record Money(long cents) {
    static final Money ZERO = new Money(0);

    Money {
        if (cents < 0) throw new IllegalArgumentException("cents " + cents);
    }

    Money plus(Money other) {
        return new Money(Math.addExact(cents, other.cents));
    }
}
```

## [02]-[FUNCTIONS]

Functional interfaces extending `Function1` are algebras: lambdas are their values, defaults their combinators, statics their constructors:
- `QUANTITY` is a point-free value, and `Function1` gives every `Parse` its `andThen`, `compose`, `memoized`, and `partial(isDefinedAt)`
- Parameters run from most stable to the data, so `Function3.of(Pricing::quote).apply(rate, fee)` returns the data-last stage
- Unbound `Money::plus` is a `BinaryOperator` for folds and bound `fee::plus` a `UnaryOperator` stage, both from one method
- `stages.foldLeft(Function1.identity(), Function1::andThen)` composes a configured `Seq` of stages into one function
- `tupled()` reads a `zip` row, `reversed()` flips arguments, and `Function1.lift` makes a partial function total over `Option`
- Dependencies take the narrowest shape: a `Function<Class<?>, Parse<?>>` parameter accepts `map::get`, a cache, or a lambda
- Overload sets collapse into one method over a sealed or bounded parameter (`<R extends Record>`), long parameter lists into one record

```java
@FunctionalInterface
interface Parse<A> extends Function1<String, Validation<Fault, A>> {
    static <A> Parse<A> of(String field, CheckedFunction1<String, A> read) {
        return raw -> Try.of(() -> read.apply(raw)).toValidation(_ -> new Invalid(field, raw));
    }

    default <B> Parse<B> map(Function<? super A, ? extends B> f) {
        return raw -> apply(raw).map(f);
    }

    default Parse<A> ensure(String field, Predicate<? super A> test) {
        return raw -> apply(raw).flatMap(a -> Validation.cond(test.test(a), a, new Invalid(field, raw)));
    }
}

static final Parse<Quantity> QUANTITY =
        Parse.of("quantity", Integer::parseInt).ensure("quantity", n -> n > 0).map(Quantity::new);
```

## [03]-[BRANCHING]

Branches are `switch` expressions over a sealed sum, a local record pairing sums, or a primitive, exhaustive with no `default` arm:
- `case 200, 204 -> OK; case int code when code >= 500 -> RETRY; case int _ -> FAIL;` mixes constants with a primitive pattern
- `switch (express) { case true -> AIR; case false -> GROUND; }` covers a `boolean`, and `count instanceof int exact` binds a lossless narrowing
- `Either.cond(test, right, left)`, `Validation.cond`, and `Option.when(test, value)` replace ternaries building carriers
- `Predicates.allOf`, `anyOf`, `noneOf`, `instanceOf`, and `isIn` compose conditions as values in place of `&&` chains
- Range chains become a `NavigableMap` from floor to enum constant built from `values()`, read by `floorEntry`
- Lone `if` stays for a compact-constructor rejection, and a ternary for one boolean choosing between values of one type

```java
static Either<Fault, Cart> step(Cart cart, Command command) {
    record Step(Cart cart, Command command) {}
    return switch (new Step(cart, command)) {
        case Step(Empty _, Add(var item)) -> Either.right(new Active(List.of(item)));
        case Step(Active(var items), Add(var item)) -> Either.right(new Active(items.append(item)));
        case Step(Active(var items), Pay(var paid))
                when items.map(Item::price).foldLeft(Money.ZERO, Money::plus).equals(paid) -> Either.right(new Closed(paid));
        case Step(Active _, Pay(var paid)) -> Either.left(new Invalid("paid", paid));
        case Step(Empty _, Pay _), Step(Closed _, _) -> Either.left(new Invalid("command", command));
    };
}
```

## [04]-[ITERATION]

Loops become Gatherer stages holding the state a loop kept in locals, Vavr sequence operations, or one fold method on a recursive sum:
- `windowSliding(2)` pairs neighbors, `windowFixed(n)` chunks, `scan` emits each running state, `fold` the last, and `andThen` fuses stages
- `Gatherer.of(Integrator.of((_, item, down) -> down.push(item) && !last.test(item)))` emits through a match and stops upstream
- `Stream.iterate(seed, hasNext, next)` and `List.unfoldRight(seed, next)` unfold, `iterate(x, f).gather(windowSliding(2))` meets a fixed point
- `zip(Stream.iterate(base, next))` pairs with a lazy Vavr `Stream`, `zipWithIndex` replaces counters, and `slideBy(key)` groups runs
- `groupingBy(key, () -> new EnumMap<>(Section.class), downstream)` sections in one pass, and `teeing(a, b, Summary::new)` runs both collectors in it
- `Gatherers.mapConcurrent(n, f)` runs at most `n` virtual threads at once and emits in encounter order
- `Trampoline.defer(() -> next)` and `run()` from higher-kinded-j make deep and mutual recursion stack-safe
- Recursive sums declare one `fold(one, many)` folding parts first, and no consumer recurses
- `bundle.fold(Item::price, totals -> totals.foldLeft(Money.ZERO, Money::plus))` totals a tree of `One` and `Many` cases

## [05]-[FAILURE]

Expected failures are `Fault` values inside Vavr carriers, defects stay unchecked exceptions, and checked exceptions convert where they throw:
- `Validation.combine(a, b, c).ap(Line::new)` returns every `Fault` of up to 8 independent inputs, and `flatMap` chains dependent ones
- `Either.traverse` and `sequence` collect every `Left`, and `traverseRight` and `sequenceRight` stop at the first one
- `filterOrElse(test, toLeft)` refines, `orElse(supplier)` falls back, `mapLeft` and `bimap` reshape, `peekLeft` observes, and `fold` eliminates
- `Try` wraps one throwing call: `toEither(f)` or `toValidation(f)` leaves it, and `Try.withResources(open).of(use)` closes each resource
- `attempt` converts only the expected type, as `recover(Class, f)` handles that class and `get()` rethrows every other cause

```java
sealed interface Fault {
    record Invalid(String field, Object raw) implements Fault {}
    record Rejected(String message) implements Fault {}

    static Fault of(Exception cause) {
        return new Rejected(Objects.requireNonNullElseGet(cause.getMessage(), cause::toString));
    }

    static <A, B> Function1<A, Either<Fault, B>> attempt(
            Class<? extends Exception> expected, CheckedFunction1<? super A, ? extends B> call) {
        return input -> Try.<B>of(() -> call.apply(input))
                .<Either<Fault, B>>map(Either::right)
                .recover(expected, cause -> Either.left(Fault.of(cause)))
                .get();
    }
}
```

## [06]-[EFFECTS]

Cores return values, shells alone run I/O, bind context, and own threads, and dependencies arrive as records of functions:
- `decide(State, Command)` returns `Either<Fault, Seq<Event>>`, `evolve(State, Event)` returns `State`, and the shell replays with `foldLeft`
- `StructuredTaskScope<T, R, R_X>` types `join`: `allSuccessfulOrThrow` a `List<T>` in fork order, `anySuccessfulOrThrow` the first success
- `CompletionException::new` sets the unchecked exception `join` throws, and forks return `Either`, so a defect alone cancels siblings
- `ScopedValue.where(ACCOUNT, account).call(op)` binds for `op` and every fork inside it, and rethrows the checked type of `op`
- `LazyConstant.of(f)`, `List.ofLazy(size, f)`, and `Map.ofLazy(keys, f)` compute once on first read, and the JIT folds `static final` ones

```java
record Checkout(Function<Id<Order>, Either<Fault, Money>> total, Function<Account, Either<Fault, Money>> limit) {
    static final ScopedValue<Account> ACCOUNT = ScopedValue.newInstance();

    Either<Fault, Money> approve(Id<Order> id) throws InterruptedException {
        try (var scope = StructuredTaskScope.open(
                Joiner.awaitAllSuccessfulOrThrow(CompletionException::new),
                config -> config.withTimeout(Duration.ofSeconds(2)))) {
            var due = scope.fork(() -> total.apply(id));
            var cap = scope.fork(() -> limit.apply(ACCOUNT.get()));
            scope.join();
            return due.get().flatMap(sum -> cap.get()
                    .filterOrElse(max -> sum.cents() <= max.cents(), max -> new Invalid("limit", max))
                    .map(_ -> sum));
        }
    }
}
```

## [07]-[DENSITY]

Near-identical declarations collapse into one table keyed by type, one derivation from the declaration, or one annotation processor:
- Enum constants holding method references (`ADD(Math::addExact)`) replace a class or `switch` arm per operation
- `getPermittedSubclasses()`, `getRecordComponents()`, and `values()` enumerate a declaration, so registries and decoders derive from it
- `lookup.findConstructor(type, methodType(void.class, componentTypes))` builds any record from the caller's `MethodHandles.lookup()`
- One `decode(Class<R>, cells)` zips component types with cells, `Validation.traverse` parses each through a `Function<Class<?>, Parse<?>>`
- `distinctBy(Item::sku).toLinkedMap(Item::sku, Item::price)` replaces each first-wins `toMap` into a `LinkedHashMap`
- On-demand imports shadow `import module java.base;`, so `io.vavr.collection.*` turns unqualified `List`, `Stream`, and `TreeMap` into Vavr's

## [08]-[SMELLS]

Each smell beside its rebuild:

| [INDEX] | [SMELL]                                                   | [REBUILD]                                        |
| :-----: | :-------------------------------------------------------- | :----------------------------------------------- |
|  [01]   | Boolean flag parameter selecting behavior                 | Enum or sealed parameter matched by `switch`     |
|  [02]   | Parallel lists or accumulators filled by one loop         | One `Seq` of records, each list a `map`          |
|  [03]   | Fields cleared and a step counter mutated per run         | Per-run record threaded by `scan` or `foldLeft`  |
|  [04]   | Nested `Map.entry` read as `getKey().getKey()`            | Local record with named components               |
|  [05]   | `.<Result<T>>map(Success::new)` type witness per call     | Factories typed as the sealed interface          |
|  [06]   | `try`/`catch` inside lambdas                              | `attempt(IOException.class, call)` or `Parse.of` |
|  [07]   | `ofNullable(e.getMessage()).orElseGet(e::toString)` again | One `Fault.of(cause)`                            |
|  [08]   | Nested ternary chain validating one value                 | `Parse` chain of `ensure` steps                  |
|  [09]   | `IntStream.range` reading `get(i - 1)`                    | `windowSliding(2)`                               |
|  [10]   | `IntStream.range` pairing a list with generated values    | `zip(Stream.iterate(base, next))`                |
|  [11]   | Cells decoded by magic index                              | One `decode` over record components              |
|  [12]   | Outcomes filtered once per enum constant                  | One `groupingBy` into an `EnumMap`               |
|  [13]   | Same first-wins `Collectors.toMap` repeated               | `distinctBy(key).toLinkedMap(key, value)`        |
|  [14]   | `CompletableFuture` with `orTimeout` and `whenComplete`   | `StructuredTaskScope`, `Joiner`, `withTimeout`   |
|  [15]   | Cache read with early returns and `put` in a lambda       | `memoized()`, or `Map.ofLazy` over known keys    |
|  [16]   | `java.util.function.Function` beside a domain `Function`  | Vavr `Function1`, a subtype with no name clash   |
