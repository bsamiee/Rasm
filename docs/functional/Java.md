# [JAVA]

Functional, expression-oriented Java with preview features over the JDK, Guava, commons-lang3, and commons-io.

Files a host compiles without `--enable-preview` take each final form and follow the jars the host loads:
- Forks take a virtual-thread `ExecutorService` in a `try` header, lazy values `Suppliers.memoize`, and primitive patterns a box (`case Integer c`)
- Calls use members of the host's jars (`javap -cp <jar> <type>`), and packages take names no host jar holds, as the host loads its own copy first

## [01]-[SHAPES]

Each concept has one declaration: a sealed interface holds its cases and operations, records hold immutable components, and a `final class` holds state:

```java
sealed interface Cart {
    record Active(Item first, List<Item> rest) implements Cart {
        public Active {
            rest = List.copyOf(rest);
        }
    }
    record Closed(long total) implements Cart {}
    record Empty() implements Cart {}

    default long total() {
        return switch (this) {
            case Active(var first, var rest) -> rest.stream().mapToLong(Item::cents).reduce(first.cents(), Math::addExact);
            case Closed(var total) -> total;
            case Empty _ -> 0L;
        };
    }
}

record Id<T>(UUID value) {}
record Item(Id<Item> sku, long cents) {}
```

- Sums exist where more than one operation or caller matches their cases, and a case known at construction computes its fields there into one record
- Inputs parse once at their reader into domain types, wire fields through one decoder adapter per type, and argument-only records and owner copies go
- One richer type replaces siblings differing by type (phantom `Id<T>`), payload (a sealed sum), or method (enum constants, `ADD(Math::addExact)`)
- Cases nested in a sealed interface infer `permits`, and one `switch (this)` per operation replaces overrides in cases or enum constants
- Record components generate accessors, so an interface member named like a component returns its exact type, and other projections take a new name
- Component types hold invariants before constructors do (`first` beside `rest`), and compact constructors refuse by throwing calls (`checkIndex`)
- Canonical constructors are at least as visible as their record, so a type only its factory can build is a `final class`
- Records hold immutable values copied at construction, and state a call fills, opens, or closes is a private field of a `final class`
- Kind enums beside `Optional` components become one case per kind holding its required fields, and `Optional` stays a return or independent fact
- Constructors validate and derive before `super(...)`, in place of a static factory building collaborators for a private constructor
- Quantities a host types (addresses, offsets) compare and add through that type, as a raw `long` loses its unsigned order and overflow check
- Components stay typed until one renderer formats them at the report, fallbacks resolving at construction, so readers compare values
- Types one class reads nest in it as `private`, nested types callers construct are `public`, and a `protected` record refuses `new` in other packages

## [02]-[FUNCTIONS]

Functional interfaces are algebras: lambdas are their values, defaults their combinators, and statics their constructors:

```java
@FunctionalInterface
interface Rule extends Function<Cart, Result<Cart>> {
    default Rule then(Rule next) {
        return cart -> apply(cart).flatMap(next);
    }

    static Rule under(long limit) {
        return cart -> Result.cond(cart.total() <= limit, cart, new Fault.Exceeded(cart.total(), limit));
    }
}
```

- Parameters run from most stable to the data, so a static returning a function of the rest (`Rule.under(limit)`) passes as a stage
- Dependencies take the narrowest function type, which a lookup, cache, or lambda fits, and caches hold only calls costlier than the work they feed
- Faults and constants pass as values, and a `Supplier` defers only a call that costs work or fails where its test is false
- Arguments are a name, literal, method reference, or one flat pipeline, and a `switch`, nested pipeline, or lambda past one call is a local or method
- Zero-argument lambdas infer a call's type argument from their body (`attempt(() -> parse(text))`), a witness widening a case to its sum alone
- `var` declares a local whose initializer names its type (`new`, a cast, a static factory such as `List.of`), and other locals declare their type

## [03]-[BRANCHING]

Switches earn their place by a pattern that tells cases apart (type, constant, record shape, `null`), exhaustive with no `default` arm over a sealed sum, and one boolean test chooses by `?:`:

```java
static Result<Cart> step(Cart cart, Command command) {
    record Step(Cart cart, Command command) {}
    return switch (new Step(cart, command)) {
        case Step(Empty _, Add(var item)) -> new Success<>(new Active(item, List.of()));
        case Step(Active(var first, var rest), Add(var item)) -> new Success<>(new Active(first, Stream.concat(rest.stream(), Stream.of(item)).toList()));
        case Step(Active active, Pay(var paid)) -> Result.cond(active.total() <= paid, new Closed(paid), new Exceeded(active.total(), paid));
        case Step(Empty _, Pay _), Step(Closed _, _) -> new Failure<>(new Rejected(cart, command), List.of());
    };
}
```

- One arm lists every pattern sharing a result, `_` marks each unread component, and record patterns infer type arguments (`case Success(var value)`)
- Decisions over more than one value switch on a local record pairing them, which allocates nothing once inlined
- Nullable host returns, message text included, enter one `switch` with `case null`, and a value in an `Optional` stays there through `map` and `or`
- `case 200, 204 -> OK; case int c when c >= 500 -> RETRY` mixes constants with a primitive pattern, and `n instanceof int exact` narrows losslessly
- Carriers hold a value a consumer reads, so a test that only gates an effect builds no `Optional` or stream
- Range chains read `floorEntry` on a `NavigableMap` built from `values()`

## [04]-[ITERATION]

Traversals take the member naming their shape, and a custom `Gatherer` holds state no member carries:

| [INDEX] | [SHAPE]        | [MEMBER]                                                      | [SELECTION]                                          |
| :-----: | :------------- | :------------------------------------------------------------ | :--------------------------------------------------- |
|  [01]   | Neighbors      | `Gatherers.windowSliding(2)`, `windowFixed(n)`                | Last fixed window holds the remainder                |
|  [02]   | Running state  | `Gatherers.scan`, `Gatherers.fold`                            | `scan` emits each state, `fold` the last             |
|  [03]   | Unfold         | `Stream.iterate(seed, hasNext, next)`                         | `windowSliding(2)` of equal pairs ends a fixed point |
|  [04]   | Reach          | `Traverser.forGraph(next).breadthFirst(starts)`               | Lazy, each node once, starts first                   |
|  [05]   | Both outputs   | `Collectors.teeing(left, right, merge)`                       | One pass feeds each collector                        |
|  [06]   | Groups, counts | `flatteningToImmutableSetMultimap`, `toImmutableMultiset`     | Absent keys read empty or zero, `inverse()` flips    |
|  [07]   | Positions      | `Streams.mapWithIndex`, `Streams.zip` of Guava                | Index or a second stream beside each element         |
|  [08]   | Type selection | `Streams.instancesOf(T.class, items)` of commons-lang3        | Streams take `filter(T.class::isInstance)`           |
|  [09]   | Sums           | `mapToLong(f).sum()`, `reduce(seed, Math::addExact)`          | Primitive streams add without boxes                  |
|  [10]   | One or least   | `MoreCollectors.onlyElement()`, `Comparators.least(k, order)` | Second element throws, `least` keeps `k`             |

- Recursive sums fold through one `fold(leaf, node)` method holding the recursion, which follows the depth a parser bounds
- Reachability over a relation, closures included, is `Traverser`, and walks reporting depth unfold levels holding frontier and visited set
- One walk feeds `teeing` through `flatMapping(this::kind, toList())` per output, each projection a method returning the stream of its kind
- `takeWhile`, `windowSliding`, `scan`, or a regex comes first, and `Gatherer.ofSequential` holds other state, `ofGreedy` unless its integrator stops
- Stream stages compute values, as a stream may skip a stage its result does not read (`count()` over a sized source runs no `map`)
- Effects a report lists run in one stage returning an outcome per item (`REMOVED`, `KEPT`, `ABSENT`), and a failure stays in the carrier
- Streams are consumed once by their receiver, so fields, components, and values read twice hold a `List`

## [05]-[FAILURE]

Expected failures are `Fault` cases in one sealed carrier, defects propagate, and input and I/O exceptions convert where they throw:

```java
sealed interface Fault {
    record Exceeded(long amount, long bound) implements Fault {}
    record Rejected(Cart cart, Command command) implements Fault {}
    record Late(Duration deadline) implements Fault {}
    record Thrown(Throwable cause) implements Fault {}
}

sealed interface Result<T> {
    record Success<T>(T value) implements Result<T> {}
    record Failure<T>(Fault first, List<Fault> rest) implements Result<T> {}
    record Parts<T>(List<T> values, List<Fault> faults) {}

    static <T> Result<T> cond(boolean test, T value, Fault fault) {
        return test ? new Success<>(value) : new Failure<>(fault, List.of());
    }

    static <T> Result<T> attempt(Callable<? extends T> call, Class<?>... expected) {
        try {
            return new Success<>(call.call());
        } catch (Throwable thrown) {
            return Arrays.stream(expected).anyMatch(type -> type.isInstance(thrown))
                    ? new Failure<>(new Fault.Thrown(thrown), List.of())
                    : ExceptionUtils.rethrow(thrown);
        }
    }

    static <T> Parts<T> partition(Stream<Result<T>> results) {
        return results.collect(teeing(flatMapping(Result::values, toList()), flatMapping(Result::faults, toList()), Parts::new));
    }

    default <U> Result<U> flatMap(Function<? super T, ? extends Result<U>> next) {
        return switch (this) {
            case Success(var value) -> next.apply(value);
            case Failure(var first, var rest) -> new Failure<>(first, rest);
        };
    }

    default Stream<T> values() {
        return this instanceof Success(var value) ? Stream.of(value) : Stream.empty();
    }

    default Stream<Fault> faults() {
        return this instanceof Failure(var first, var rest) ? Stream.concat(Stream.of(first), rest.stream()) : Stream.empty();
    }
}
```

- Fault cases hold the values that failed and render once at the report, where a held `Throwable` has a null `getMessage()` when thrown without one
- `all` gates a batch, `partition` splits a reported batch, and `zip` joins a pair, each keeping every fault, and `flatMap` stops at the first
- Carriers open once, by one `switch` or `partition`, as an empty stand-in for a failure (an empty map, `allMatch` over values) reads as success
- Signatures hold one carrier level, context joining a fault where its stage fails (`mapFaults`), and optional steps keep a carrier of their own
- One `attempt` wraps one unit of work, dependent checked calls running as statements of a method declaring `throws`
- Handlers name the narrowest supertype bad input raises beside an `Error` a generated parser throws (`TokenMgrError`), and other throws propagate
- Stream stages throwing `IOException` run through commons-io `IOStream.adapt(stream).map(f)` inside one `attempt`
- Transactions take the owner's overload that aborts on a throw through a block returning a value, as a void lambda binds the overload that commits
- Repeated keys group by `Multimaps.index`, each key holding a second value a fault naming it, as `toMap` throws its own text and a merge hides it
- Decoders stop at the first malformed leaf, so input reporting every bad field parses each into a carrier joined by `zip`

## [06]-[EFFECTS]

Cores return values, and shells run I/O, bind context, and own every fork and resource in a `try` header:

```java
record Checkout(Function<Id<Cart>, Cart> load, Function<Account, Long> limit) {
    static final ScopedValue<Account> ACCOUNT = ScopedValue.newInstance();

    Result<Cart> approve(Id<Cart> id, Duration deadline) throws ExecutionException, InterruptedException {
        try (var scope = StructuredTaskScope.open(config -> config.withTimeout(deadline))) {
            Subtask<Cart> cart = scope.fork(() -> load.apply(id));
            Subtask<Long> cap = scope.fork(() -> limit.apply(ACCOUNT.get()));
            scope.join();
            return Rule.under(cap.get()).apply(cart.get());
        } catch (ExecutionException failed) {
            return switch (failed.getCause()) {
                case CancelledByTimeoutException _ -> new Failure<>(new Late(deadline), List.of());
                default -> throw failed;
            };
        }
    }
}
```

- `decide(State, Command)` returns a carrier of events, `evolve(State, Event)` returns `State`, and shells fold events through `Gatherers.fold`
- `open(config)` reads mixed forks by `Subtask::get`, `allSuccessfulOrThrow()` returns one type in fork order, `anySuccessfulOrThrow()` the first
- Forks return a carrier for failures they expect, as a throw cancels every sibling, and a deadline's `CancelledByTimeoutException` becomes a `Fault`
- Shells bind context (an account, a host's task monitor) once, and a core taking it as a parameter is a missed binding
- `ScopedValue.where(KEY, value).call(op)` binds for `op` and every fork inside it, and rethrows the checked type of `op`
- `Gatherers.mapConcurrent(n, f)` runs at most `n` virtual threads in encounter order, and its threads inherit no `ScopedValue` binding
- Lazy constants compute once behind a `static final` field, and a throw or `null` fails every later read, so fallible work returns a carrier
- `orTimeout` ends a future and leaves its task running, so a timeout closes the task's channel before the executor's `close` waits on it
- Acquisitions sit in a `try` header, a handle with another release name closing through a method reference (`AutoCloseable _ = probe::dispose`)
- Loops whose body blocks or writes and yields nothing are a `while` or `for` in the shell calling one named method
- Batches over heavy host results take a reader `Function<HostResult, T>` and keep only `T`, each result read inside its callback
- Bytes decode once in their writer's charset, and a reader on `charset.newDecoder()` reports malformed input that a `Charset` argument replaces

## [07]-[DENSITY]

Near-identical declarations collapse into one generic method, one table keyed by type or label, one derivation from the declaration, or one interface default:
- `getPermittedSubclasses()`, `getRecordComponents()`, and `values()` enumerate a declaration, so registries and decoders derive from it
- Enums sharing behavior implement one interface of defaults, its static lookup generic over `<E extends Enum<E> & I>`, and keyed lookups read one map
- Entry points a host instantiates extend one abstract base with a `final` run and one abstract step returning the data its frame renders
- Host methods off by one input are overridden to adapt that input and call `super`
- Text with more than one delimiter is one `Pattern` read by named group, and delimited rows zip with an enum of their columns
- Files open with `import module java.base;`, single-type imports name types outside it, and one file imports one library per simple name
- Calls omit each cast, argument, fallback, and stage a callee makes redundant (`distinct` into `TreeSet`), and new libraries join only to delete code
- Options a host stores apply only where a caller sets them, as a restated default overrides the stored value

Calls take the member accepting the value held and returning the value read, from the host type, its superclass, the JDK, then the host's libraries:

| [INDEX] | [HAND_WRITTEN]                             | [MEMBER]                                         |
| :-----: | :----------------------------------------- | :----------------------------------------------- |
|  [01]   | Declared three-argument function           | `TriFunction<T, U, V, R>` of commons-lang3       |
|  [02]   | `toCollection(() -> new TreeSet<>(order))` | `ImmutableSortedSet.toImmutableSortedSet(order)` |
|  [03]   | `compare(a, b) >= 0 ? a : b`               | `Comparators.max(a, b, order)`                   |
|  [04]   | `partitioningBy(set::contains)` read twice | `Sets.intersection`, `Sets.difference`           |
|  [05]   | Keys iterated, each value looked up        | `Maps.transformEntries(map, f)`                  |
|  [06]   | Nested `Stream.concat`                     | `Streams.concat(a, b, c)` of Guava               |
|  [07]   | `BufferedReader` line loop                 | `Reader.readAllLines()`, `readAllAsString()`     |
|  [08]   | `createDirectories(path.getParent())`      | `PathUtils.createParentDirectories(path)`        |
|  [09]   | Case-folded name scan over an enum         | `EnumUtils.getEnumIgnoreCase(type, text)`        |

## [08]-[SMELLS]

Each smell beside its rebuild:

| [INDEX] | [SMELL]                                                          | [REBUILD]                                      |
| :-----: | :--------------------------------------------------------------- | :--------------------------------------------- |
|  [01]   | `Optional.of(x).filter(test).ifPresent(f)`, stream of one        | Effect run under its test in the shell         |
|  [02]   | Guarded `case T x when ..` beside `case T _` on the selector     | `?:` over the test                             |
|  [03]   | `flatMap(Result::values)` and `flatMap(Result::faults)` per list | One `partition` into `Parts`                   |
|  [04]   | `Result<Result<T>>`, or a map of results each caller unpacks     | One carrier level, `Parts<T>` for a batch      |
|  [05]   | `attempt(a).flatMap(x -> attempt(() -> b(x)))`                   | One `attempt` over a method declaring `throws` |
|  [06]   | `Stream.generate` or `IntStream.range` ending in `forEach`       | Loop statement calling one method              |
|  [07]   | `() -> new Fault(..)` passed as a supplier                       | Fault passed as a value                        |
|  [08]   | Split rejoined by its separator, carrier opened where built      | Both steps deleted                             |
|  [09]   | `x.orElse(null)` feeding `case null` or `instanceof`             | `map(f).orElseGet(g)` on the `Optional`        |
|  [10]   | Cells read by index (`cells.get(6)`, `skip(i).findFirst()`)      | Enum of columns zipped with the split row      |
|  [11]   | `getOrDefault(key, List.of())` after `groupingBy`                | Multimap, whose absent keys read empty         |
|  [12]   | Boolean parameter or protocol word selecting behavior            | Enum or sealed case matched by `switch`        |
|  [13]   | Nested `Map.entry` pairing values read together                  | Nested record with named components            |
|  [14]   | Failure text joined by `\n`, split by `lines()` downstream       | Fault cases rendered once at the report        |
