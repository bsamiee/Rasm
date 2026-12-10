# [JAVA]

Shapes, signatures, control flow, failure, effects, and derivation in Java 27 with preview features over Vavr and higher-kinded-j.

## [01]-[SHAPES]

Each concept has one declaration: a sealed interface holds its cases and operations, records hold components, and processors write updates:
- Declarations exist for an invariant a constructor or decoder enforces, a case consumers match, or operations they own
- Types read once, argument-only records, owner mirrors (DTO, Patch), case lists beside an enum, and values derivable from one in scope are deleted
- Values read together form one component or parameter (a command with arguments), and a sum no consumer matches is one record with empty components
- One richer type replaces siblings differing by type (phantom `Id<T>`), payload (a sealed sum), or method (enum constants, `ADD(Math::addExact)`)
- Cases nested in a sealed interface infer `permits`, and one `switch (this)` per operation replaces overrides in a sum's cases or an enum's constants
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
- Parameters run from most stable to the data, so `Function3.of(Pricing::quote).apply(rate, fee)` returns the data-last stage
- `FunctionN` has `curried()`, `tupled()`, `reversed()`, and `memoized()`, and its `lift` and `liftTry` return total forms over `Option` or `Try`
- Dependencies take the narrowest function type, which a lookup, cache, or lambda fits, and caches hold only calls costlier than the work they feed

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

Branches are exhaustive `switch` expressions over a sealed sum, a `Pair` of sums, or a primitive under `--enable-preview`, with no `default` arm:
- One arm lists every pattern sharing a result, `_` marks each unread component, and record patterns infer type arguments (`case Leaf(var value)`)
- `Fault.within` refines inside `Either`, so `Pay` takes one arm in place of a guard and its negation
- `case 200, 204 -> OK; case int code when code >= 500 -> RETRY; case int _ -> FAIL;` mixes constants with a primitive pattern
- `switch (express) { case true -> AIR; case false -> GROUND; }` replaces a ternary, and `count instanceof int exact` binds a lossless narrowing
- Ranked tests of unlike lookups chain `Option.when(a, x).orElse(() -> Option.when(b, y))`, as guards on the selector's own type form an `if` chain
- `Either.cond`, `Validation.cond`, and `Option.when` build carriers from a test, and `Option.when(test, x).forEach(effect)` replaces a lone `if`
- Two-way choices without preview keep `?:`, and one effect without Vavr, around a checked exception, or longer as `Option.when` keeps a lone `if`
- Range chains read `floorEntry` on a `NavigableMap` of `values()`, and prefix chains take the first constant matching, an empty prefix declared last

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

Core loops become Gatherer stages holding the state a loop kept in locals, Vavr sequence operations, or one fold method on a recursive sum:
- `bundle.fold(Item::cents, Monoid.of(0L, Math::addExact)::combineAll)` totals a `Tree<Item>`, and the monoid's identity covers an empty node
- One `groupBy(key)` replaces a scan per key, and `Iterable<T> all = () -> xs.stream().flatMap(f).iterator()` restarts shared stages per pipeline
- `collect(supplier, add, combine)` fills a mutable target (`BitSet::new, BitSet::set, BitSet::or`), and `Map::putAll` as both merges maps last-wins
- `windowSliding(2)` pairs neighbors, `windowFixed(n)` chunks, `scan` emits each running state, `fold` the last, and `andThen` fuses stages
- `Gatherer.ofSequential` replaces recursion over `subList` and `Stream.concat`, its state an `AtomicReference` or an `ArrayDeque` the finisher drains
- `Stream.iterate(seed, hasNext, next)` and `List.unfoldRight(seed, next)` unfold, `iterate(x, f).gather(windowSliding(2))` meets a fixed point
- `For(xs, ys).yield(f)` replaces nested loops, `zipWithIndex` and `zip(Stream.iterate(base, next))` replace counters, and `slideBy(key)` groups runs
- Graph walks iterate levels through `filter(seen::add)` before costlier tests, and higher-kinded-j `Trampoline.defer` makes deep recursion stack-safe

```java
sealed interface Tree<A> {
    record Leaf<A>(A value) implements Tree<A> {}
    record Node<A>(List<Tree<A>> children) implements Tree<A> {}

    default <B> B fold(Function1<? super A, ? extends B> leaf, Function1<? super List<B>, ? extends B> node) {
        return switch (this) {
            case Leaf(var value) -> leaf.apply(value);
            case Node(var children) -> node.apply(children.map(child -> child.fold(leaf, node)));
        };
    }
}
```

## [05]-[FAILURE]

Expected failures are `Fault` cases in Vavr or local sealed carriers, defects propagate, and input and I/O exceptions convert where they throw:
- Fault cases hold the values that failed, so consumers match `Exceeded(amount, bound)` and render messages from its fields at the boundary
- `For(first, a -> next(a), (a, b) -> last(a, b)).yield(f)` chains dependent steps with every bound value in scope, in place of nested `flatMap`
- `Either.traverse`, `sequence`, and a local carrier's `zip` and `all` collect every failure, `traverseRight` and `sequenceRight` stop at the first
- Nullable results enter `Either` by `Option.of(x).toEither(fault)`, and a local carrier by `case null` and `case T found` arms of one `switch`
- `Try` wraps one throwing call: `toEither(f)` or `toValidation(f)` leaves it, and `Try.withResources(open).of(use)` closes each resource
- Pipeline stages throwing a checked type take `CheckedFunction1.of(f).unchecked()` inside one `Try`, or commons-io `IOStream` inside one `catch`
- Handlers name each type bad input raises, undeclared ones included (`ParseException | TokenMgrError`), and `recover(Class, f).get()` rethrows others
- Transactions run in the owner's overload that commits on return and aborts on a throw, in place of hand-placed commit and abort marks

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

Cores return values, and shells alone run I/O, bind context, open each fork scope in `try`-with-resources, and run effect loops as statements:
- `decide(State, Command)` returns `Either<Fault, Seq<Event>>`, `evolve(State, Event)` returns `State`, and shells rebuild state by `foldLeft`
- `StructuredTaskScope<T, R, R_X>` types `join`: `allSuccessfulOrThrow` returns a `List<T>` in fork order, `anySuccessfulOrThrow` the first success
- `CompletionException::new` sets the unchecked exception `join` throws, and forks return `Either`, so a defect alone cancels siblings
- `ScopedValue.where(ACCOUNT, account).call(op)` binds for `op` and every fork inside it, and rethrows the checked type of `op`
- `Gatherers.mapConcurrent(n, f)` runs at most `n` virtual threads in encounter order, and its threads inherit no `ScopedValue` binding
- Preview `LazyConstant.of(f)`, `List.ofLazy(size, f)`, and `Map.ofLazy(keys, f)` compute once on first read, and the JIT can fold `static final` ones
- Without `--enable-preview`, one `whenComplete` or `handle` stage reads each `CompletableFuture` outcome in place of a `StructuredTaskScope`
- Bytes decode once in their writer's charset, and a reader on `charset.newDecoder()` reports malformed input that a `Charset` argument replaces

```java
record Checkout(Function1<Id<Cart>, Either<Fault, Long>> total, Function1<Account, Either<Fault, Long>> limit) {
    static final ScopedValue<Account> ACCOUNT = ScopedValue.newInstance();

    Either<Fault, Long> approve(Id<Cart> id) throws InterruptedException {
        try (var scope = StructuredTaskScope.open(
                Joiner.awaitAllSuccessfulOrThrow(CompletionException::new),
                config -> config.withTimeout(Duration.ofSeconds(2)))) {
            Subtask<Either<Fault, Long>> due = scope.fork(() -> total.apply(id));
            Subtask<Either<Fault, Long>> cap = scope.fork(() -> limit.apply(ACCOUNT.get()));
            scope.join();
            return due.get().flatMap(sum -> cap.get().flatMap(max -> Fault.within(sum, max)));
        }
    }
}
```

## [07]-[DENSITY]

Near-identical declarations collapse into one generic method, one table keyed by type or label, one derivation from the declaration, or one processor:
- `getPermittedSubclasses()`, `getRecordComponents()`, and `values()` enumerate a declaration, so registries and decoders derive from it
- `@GenerateAssembly` replaces `Validation.combine(a, b).ap(Item::new)`, positional and capped at 8 inputs, with stages in component order
- Each stage prefixes its `FieldError` paths with its component name, and `assemble()` returns a constructor throw as a `FieldError`
- `@GenerateMapping` derives `build` and accumulating `parse` against a wire record another system owns, with `StandardCodecs` leaves
- Files open with `import module java.base;`, single-type imports name types outside it, and `io.vavr.collection.*` shadows its `List` and `Stream`
- Calls take the nearest member accepting the value held and returning the value read (an inherited getter, `Iterables.filter(xs, T.class)`)
- Calls omit each cast, argument, fallback, and stage a callee makes redundant (`distinct` into `TreeSet`), and new libraries join only to delete code
- `var` declares a local whose initializer names its type (`new`, a cast, a static factory such as `List.of`), and other locals declare their type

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

| [INDEX] | [SMELL]                                                 | [REBUILD]                                                    |
| :-----: | :------------------------------------------------------ | :----------------------------------------------------------- |
|  [01]   | `instanceof` per result and a second pass over failures | Accumulating `zip` or `traverse`, or one `flatMap` per side  |
|  [02]   | Boolean flag or protocol word selecting behavior        | Enum or sealed case matched by `switch`                      |
|  [03]   | Local record or nested `Map.entry` pairing values       | Higher-kinded-j `Pair` and its record pattern                |
|  [04]   | Parallel lists or accumulators filled by one loop       | One `Seq` of records and one pipeline over an accessor table |
|  [05]   | `Collectors.toMap` with a merge function and a supplier | `distinctBy(key).toLinkedMap(key, value)`, `TreeSet` by key  |
