---
name: coding
description: "Use when writing or reviewing C++ or Objective-C++, covering functional design with value types and results, ownership, coroutines, compile-time evaluation, memory layout, concurrency, and C interfaces"
---

# [CPP_CODING]

Covers C++ and Objective-C++ design from signature shape to C boundaries, with the standard library as vocabulary and a package for each member the library lacks.

[REFERENCES]:
- [01]-[FUNCTIONS](references/functions.md): Combinators, functions as data, specialization, adapters, dispatch, and the composition root
- [02]-[EXPRESSIONS](references/expressions.md): Initialization, exhaustive switches, member `visit`, bindings, and recursion
- [03]-[TYPES](references/types.md): Constrained and tagged values, sum types, enumerations, and resource owners
- [04]-[IMMUTABLE_DATA](references/immutable-data.md): Snapshots, values and entities, shared versions, and persistent structures
- [05]-[OWNERSHIP](references/ownership.md): Borrowing members as views, optional borrows, stored borrows, captures, and caller arenas
- [06]-[RESULTS](references/results.md): Validation, workflows, accumulation, foreign failures, messages, entry points, and defects
- [07]-[EFFECTS](references/effects.md): Isolation, injection, scopes, and the form deferred work takes
- [08]-[SENDERS](references/senders.md): Deferral, environment, scopes, policies, and agents through `stdexec`
- [09]-[COROUTINES](references/coroutines.md): Tasks, captures, suspension points, and generators
- [10]-[STATE](references/state.md): Transitions, caches, callback owners, event sourcing, and loops
- [11]-[LANGUAGE_FEATURES](references/language-features.md): Type parameters, static requirements, free functions, construction, literals, call sites
- [12]-[ATTRIBUTES](references/attributes.md): Attributes a declaration takes, keeps out, or leaves to its project, each with its reason
- [13]-[COMPILE_TIME](references/compile-time.md): Checked literals, computed tables, constraints, and packs
- [14]-[SEQUENCES](references/sequences.md): Projections, reductions, orders, view pipelines, positions, and moved elements
- [15]-[MEMORY](references/memory.md): Measurement, layout, columns, handles, buffers, kernels, lanes, and checked arithmetic
- [16]-[CONCURRENCY](references/concurrency.md): Parallel loops, guarded state, workers, deadlines, and atomics
- [17]-[MODULES](references/modules.md): Headers, module units, partitions, and the global module fragment
- [18]-[C_ABI](references/c-abi.md): C interfaces from header and units to the choices and decisions of a design
- [19]-[CURRENT_FORMS](references/current-forms.md): Members replacing older forms, the libraries holding each, and packages for absent ones
- [20]-[PLATFORMS](references/platforms.md): Toolchains, hosts, and Objective-C++
- [21]-[CHECKS](references/checks.md): Warning, clang-tidy check, query check, hardening trap, or review enforcing each rule

## [01]-[FUNCTIONS]

Function signatures are contracts: parameter types describe every value a function accepts, and its return type every outcome its caller handles. Callables take the form their use states:

| [INDEX] | [USE]                                       | [FORM]                                                               |
| :-----: | :------------------------------------------ | :------------------------------------------------------------------- |
|  [01]   | Called before return                        | Template parameter constrained by `std::invocable`, `std::predicate` |
|  [02]   | Called before return, body in a source unit | `std::function_ref<R(Args...)>`, or its package                      |
|  [03]   | Stored beside callables of other types      | `std::function<R(Args...)>` in one member or container               |
|  [04]   | Stored by a consumer that can be a template | Type parameter of its owner                                          |
|  [05]   | Chosen at compile time                      | Template constrained by a concept                                    |
|  [06]   | Arriving at run time                        | Interface of pure virtual members behind `std::unique_ptr`           |
|  [07]   | Leading arguments fixed                     | `std::bind_front`, lambda capturing by value                         |
|  [08]   | Crossing a C interface                      | Function pointer beside a `void*` context                            |

- Members differing only in a number, flag, or applied function are one member taking it as a parameter
- Parameters order dependencies and configuration, then policy, then the value, and `std::bind_front` specializes them at a composition root
- Grouped inputs and outputs are named aggregates, and `std::pair` and `std::tuple` stay out of signatures
- Operations reading no private member are free functions in their type's namespace, found by argument-dependent lookup
- Results reach a reader, and a discarded outcome is a finding through `[[nodiscard]]` on its class or through `bugprone-unused-return-value`
- Use `references/functions.md` for combinators, functions as data, adapters, dispatch, and the composition root

### [01.1]-[HONEST_SIGNATURES]

Functions honor their signature when each declared input yields a declared output, with no exception, sentinel, or output parameter as an outcome the signature omits:
- `std::uint32_t -> Extent` is dishonest where zero fails, and `std::expected<Extent, Error>` as its return states every outcome
- Absence is `std::optional` or `std::optional<T&>`, never `-1`, `nullptr`, `npos`, zero, or an empty string standing for it
- Values reach callers through the return, an aggregate grouping more than one, and a `T&` parameter changes a caller's object in place alone
- Effects reporting failure return `std::expected<void, E>`, and `void` stays on an effect that cannot fail
- Raw `T*` stays at a C interface, and signatures elsewhere take views, borrows, or owners

### [01.2]-[PURITY]

Functions are pure when their result depends on their arguments alone and evaluation changes nothing outside them, and a pure call's result replaces the call. Side effects are writes to members, statics, or globals, writes through a reference parameter, I/O, and reads of ambient input:
- Ambient inputs (clocks, `std::getenv`, `std::random_device`, global locale, working directory) are read at a composition root and passed
- Mutation of a local that never escapes is no side effect, and a function filling the value it returns stays pure
- Function-local `static` state, `mutable` lambdas, and namespace-scope objects with dynamic initialization or exit-time destruction stay out

### [01.3]-[HIGHER_ORDER_FUNCTIONS]

Higher-order functions own stable control flow and their caller supplies the varying rule: `std::ranges::count_if` owns iteration and its predicate owns inclusion, `std::optional::or_else` owns absence and its callable owns the fallback. Call sites select the form:
- `std::bind_front` specialization where it shortens every call site
- `std::array` of function pointers where behaviors share a signature and vary as data
- `std::ranges::all_of`, `any_of`, or `none_of` where a short-circuiting boolean answers
- Ordered table of predicate and result pairs with an explicit fallback for a first-match decision over values
- Returned lambda narrowing a wide API to one operation
- Ordinary function where a helper outgrows the duplication it removes or hides ordering, effects, absence, or termination

## [02]-[EXPRESSIONS]

Expressions evaluate to values and statements perform effects: a loop whose body performs an effect per element stays a statement, and a choice between values is an expression. Values are built in one expression naming each field at creation:
- Aggregates initialize by designated initializers naming every field in declaration order
- Values computed in steps come from a lambda called in place, never a local declared and assigned later
- Locals nothing moves from are `const auto`, a type spelled where an initializer leaves its width or signedness unstated
- Choices among values are one conditional expression, chained `?:` for ordered cases, or a `switch` inside a lambda called in place
- Switches over an enumeration return from every enumerator with no `default`, so an added enumerator fails the build
- Variants fold through member `visit` over one overload per alternative, and `std::get` and `std::get_if` stay out
- Structured bindings name fields a scope reads and `_` fields it discards, and a binding in an `if` condition tests its object
- Text differing by case is one expression choosing complete values or one `std::format` call, never fragments joined
- Use `references/expressions.md` for initialization, switches, `visit`, bindings, and recursion

### [02.1]-[RECURSION]

Recursive functions need a base case returning the final value, a recursive case moving closer to it, and a return on every path. Depth and successor sharing select the form:

| [INDEX] | [APPROACH]                          | [USE_WHEN]                            | [COST]                             |
| :-----: | :---------------------------------- | :------------------------------------ | :--------------------------------- |
|  [01]   | Direct recursion                    | Depth small and bounded by data shape | Unbounded depth grows the stack    |
|  [02]   | `[[clang::musttail]] return f(...)` | Tail call, unbounded depth            | Caller and callee signatures match |
|  [03]   | Loop over a `std::vector` stack     | Non-tail recursion, unbounded depth   | Frames become heap entries         |
|  [04]   | Fold over a sequence                | One state threaded over elements      | Intermediate states are discarded  |
|  [05]   | Loop collecting a local             | Intermediate states a reader consumes | Bound in the loop's condition      |
|  [06]   | Walk with a visited set             | Shared or cyclic successors           | Graph built before the walk        |

- Depth and loop counts an untrusted input drives hold a bound its caller passes

## [03]-[TYPES]

Each state a consumer inspects is one alternative, and a constructor or factory is the only path to a value:

| [INDEX] | [CONCERN]                                 | [TYPE]                                                                 |
| :-----: | :---------------------------------------- | :--------------------------------------------------------------------- |
|  [01]   | Closed set of labels                      | `enum class` over the narrowest underlying type its values fit         |
|  [02]   | Closed set of cases with data             | `std::variant` of aggregates                                           |
|  [03]   | Value with an invariant                   | Class with a private constructor and an `expected` factory             |
|  [04]   | Literal with an invariant                 | `consteval` constructor                                                |
|  [05]   | Record without an invariant               | Aggregate with public fields, designated initializers                  |
|  [06]   | Quantities sharing a representation       | Tagged wrapper per meaning, or a unit type                             |
|  [07]   | Duration or instant                       | `std::chrono` duration, `time_point` of `steady_clock` for an interval |
|  [08]   | Owned resource                            | Standard owner, else a move-only class releasing once                  |
|  [09]   | History or snapshot shared across threads | `std::shared_ptr<const T>`, or a persistent structure                  |

- Concepts have one owner: fields shapes share sit in one aggregate, and one exhaustive switch over a case returns the facts every reader derives from
- Cases count as a product of fields, one more per `std::optional`, and a state no consumer reads leaves the type
- Constructed objects are usable: collaborators, limits, and policy arrive as constructor parameters, and no `init` or setter sequence follows
- Types hold members that own their resources and declare no special member, and a hand-written owner alone declares all five
- Hand-written owners empty a moved-from source through `std::exchange`
- Types other objects point into (registered, intrusive, self-referential) delete copy and move with `= delete("<reason>")`
- Members are declared in lifetime order, an owner before each member borrowing from it
- Options are one aggregate with a default member initializer per field, set by designated initializers at its call
- `struct` holds fields no rule relates, `class` holds an invariant its private fields keep
- Flags with companion fields meaningful in one state become one alternative per state
- Layout and trait facts a wire format or a host relies on are a `static_assert` beside the type
- Unscoped `enum` stays inside `extern "C"`, and type tests (`dynamic_cast`, `typeid`, `std::is_same_v` branches) become an overload of a `visit`
- Use `references/types.md` for each form

### [03.1]-[IMMUTABILITY]

Values are `const` once built, and a change builds a successor from an old value and the information the change needs:
- Fields stay non-`const`, as a `const` member deletes assignment, and immutability comes from `const` objects and functions returning successors
- Transitions take the old value by value and return their changed copy, so a caller done with it moves it in and pays no copy
- `const` reaches the object alone: a pointer, `std::span`, or `std::shared_ptr<T>` member leaves its target writable
- Snapshots shared across threads hold values or `std::shared_ptr<const T>`, swapped under a mutex or held in a persistent structure
- Use `references/immutable-data.md` for snapshots, values and entities, shared versions, and persistent structures

## [04]-[OWNERSHIP]

Signatures state what a function does with each argument:

| [INDEX] | [USE]                                      | [PARAMETER]                                                              |
| :-----: | :----------------------------------------- | :----------------------------------------------------------------------- |
|  [01]   | Read                                       | `const T&`, by value for a trivially copyable type of 2 pointers or less |
|  [02]   | Read a sequence, text, or grid             | `std::span<const T>`, `std::string_view`, `std::mdspan`                  |
|  [03]   | Kept in a new object, move cheap           | By value, moved once into place                                          |
|  [04]   | Kept in an existing object, or move copies | `const T&`, with a `T&&` overload where a caller's temporary pays for it |
|  [05]   | Changed in place                           | `T&`                                                                     |
|  [06]   | Absent or present borrow                   | `std::optional<T&>`                                                      |
|  [07]   | Forwarded by generic code                  | `T&&` with `std::forward`                                                |

Stored relations take the type naming them:

| [INDEX] | [RELATION]                               | [TYPE]                                                            |
| :-----: | :--------------------------------------- | :---------------------------------------------------------------- |
|  [01]   | Sole owner                               | Value member, `std::unique_ptr` for an incomplete or virtual type |
|  [02]   | Owners with unrelated lifetimes          | `std::shared_ptr<const T>`                                        |
|  [03]   | C handle                                 | `std::unique_ptr<T, Deleter>`, filled through `std::out_ptr`      |
|  [04]   | Element of a pool reusing its slots      | Index with a generation                                           |
|  [05]   | Borrow in a class deleting copy and move | `T&` member                                                       |
|  [06]   | Borrow in a copyable holder              | `std::reference_wrapper<T>`, `std::span`, `std::string_view`      |
|  [07]   | Borrow a holder's move detaches          | `std::optional<T&>`, emptied by the move                          |

- Members lending part of their object return a view (`std::span`, `std::string_view`, `std::mdspan`, `std::optional<T&>`)
- Lending members mark their object parameter `[[clang::lifetimebound]]`, one explicit object parameter serving `const` and mutable objects
- Element references, iterators, and views end at their container's next insertion, erase, or move, and an index or key survives it
- `-Wlifetime-safety` of LLVM's clang reports a borrow outliving its owner, a container changed while a view of it is read, and a view of a local returned
- Lambdas stored, posted, or returned capture by value or by move in an init-capture, `[&]` staying for a lambda called before its scope ends
- Callbacks an object registers with a longer-lived source are removed by a handle it holds as a member
- Callees reading a shared object take `const T&`, as a `std::shared_ptr` copy is an atomic increment per call
- Objects a host adopts leave through `std::unique_ptr::release` at the call handing them over, and `new` appears nowhere else
- Use `references/ownership.md` for borrowing members, optional borrows, stored borrows, captures, and arenas

## [05]-[RESULTS]

Every fallible function returns an outcome type, and one type serves one concern:

| [INDEX] | [TYPE]                             | [CONCERN]                                        |
| :-----: | :--------------------------------- | :----------------------------------------------- |
|  [01]   | `std::optional<T>`                 | Absence without a reason                         |
|  [02]   | `std::optional<T&>`                | Borrow a lookup can miss                         |
|  [03]   | `std::expected<T, E>`              | One failure a caller branches on                 |
|  [04]   | `std::expected<void, E>`           | Effect that reports failure and returns no value |
|  [05]   | `std::expected<T, std::vector<E>>` | Every failure of independent checks              |

### [05.1]-[COMPOSITION]

Dependent steps bind and stop at their first failure, and independent checks all run and return every failure:

| [INDEX] | [STEP]                        | [MEMBER]               |
| :-----: | :---------------------------- | :--------------------- |
|  [01]   | `T -> U`                      | `transform`            |
|  [02]   | `T -> expected<U, E>`         | `and_then`             |
|  [03]   | `E -> F`                      | `transform_error`      |
|  [04]   | `E -> expected<T, F>`         | `or_else`              |
|  [05]   | Value at the composition root | `value_or`, `error_or` |

```cpp
#include <charconv>
#include <cstdint>
#include <expected>
#include <memory>
#include <string_view>
#include <system_error>

namespace imaging {

enum class Error : std::uint8_t {
    Malformed,
    OutOfRange,
};

constexpr auto parse_size(std::string_view text) noexcept -> std::expected<std::uint32_t, Error> {
    std::uint32_t size{};
    const auto [end, code] = std::from_chars(std::to_address(text.begin()), std::to_address(text.end()), size);
    return code == std::errc::result_out_of_range                      ? std::unexpected{Error::OutOfRange}
           : code != std::errc{} || end != std::to_address(text.end()) ? std::unexpected{Error::Malformed}
                                                                       : std::expected<std::uint32_t, Error>{size};
}

constexpr auto validate_size(std::uint32_t size) noexcept -> std::expected<std::uint32_t, Error> {
    return size >= 2 && size <= 256 ? std::expected<std::uint32_t, Error>{size} : std::unexpected{Error::OutOfRange};
}

constexpr auto lattice_samples(std::string_view text) noexcept -> std::expected<std::uint64_t, Error> {
    return parse_size(text).and_then(validate_size).transform([](std::uint32_t size) { return std::uint64_t{size} * size * size; });
}

static_assert(lattice_samples("33").value_or(0) == 35'937 && !lattice_samples("1") && !lattice_samples("3x"));

}
```

`lattice_samples` counts the samples a Cube LUT's `LUT_3D_SIZE` value declares. `parse_size` keeps a number past `std::uint32_t` apart from malformed text through the `ec` of `std::from_chars`, `validate_size` binds on a parsed size alone, and `transform` cubes it in `std::uint64_t`. Each step stays inside `std::expected`, as an unwrap followed by a rewrap restates its failure handling.

### [05.2]-[ERRORS]

Error types follow how their callers respond:

| [INDEX] | [FORM]                           | [FITS]                                     | [COST]                                        |
| :-----: | :------------------------------- | :----------------------------------------- | :-------------------------------------------- |
|  [01]   | Enumeration per package          | Failures a boundary maps onto one code set | Callers handle cases a function never returns |
|  [02]   | Enumeration per operation family | Failures differing by operation            | `transform_error` at each composition         |
|  [03]   | `std::variant` of error types    | Failures holding different data            | Visit at the root, wide error types           |
|  [04]   | `std::error_code`                | Failure crossing an OS or library boundary | Category per library                          |

- Enumerators name a response a caller gives, and an error with a subject is an aggregate of both
- One `std::formatter` per error type derives its text from label and fields, and a call site formats the value alone
- Foreign failures stay `std::error_code`, compared against `std::errc` where a caller branches
- Calls into a throwing dependency take its non-throwing overload, else one function catches at the call and returns `std::expected`
- `throw` and members reporting by throwing (`at`, `value`, `std::stoi`) stay out of every unit
- No exception crosses a module interface, a C interface, a thread entry, a coroutine frame, or a destructor
- `noexcept` states a fact about every callee, and an exception leaving a `noexcept` function ends the process
- Operations that can fail run each check before their first write, a failure leaving its subject as it was
- Use `references/results.md` for validation, workflows, accumulation, messages, entry points, and defects

### [05.3]-[DEFECTS]

Expected failures are values, and a defect is a state its caller cannot act on (a precondition its caller's bug alone violates, a broken invariant, an enumeration past its cases):
- Defects end the process where they are found, through `__builtin_verbose_trap("<package>", "<message>")`, constant text a debugger and a crash report show
- Native code a CoreCLR process loads on macOS ends a defect through `std::abort` after writing its message, as the runtime resumes a trap forever
- Checks run where a value enters and in every build, and a hot loop takes them once per span
- Preconditions an input can violate stay `std::expected`
- Constant evaluation fails at a call to a declared, undefined function, as `throw` fails to compile where exceptions are off
- Libraries catch no trap and install no handler, and a host reports through its own crash handler

### [05.4]-[ANTI_PATTERNS]

| [INDEX] | [WRONG_FORM]                                                        | [CORRECT_FORM]                                |
| :-----: | :------------------------------------------------------------------ | :-------------------------------------------- |
|  [01]   | `has_value()` test, then `*result`, between pipeline steps          | `transform`, `and_then`, one test at an entry |
|  [02]   | `if (!step) return std::unexpected{step.error()};` per step         | `and_then` chain                              |
|  [03]   | `bool` return beside an output parameter                            | `std::expected<T, E>`                         |
|  [04]   | `value_or` with an arbitrary default hiding absence                 | `std::expected` naming the error              |
|  [05]   | Message text built at the failing call                              | Error value, text from its `std::formatter`   |
|  [06]   | Separate result and error fields, or a default on failure           | One `std::expected`                           |
|  [07]   | Fields meaningful together under one flag                           | `std::optional` of an aggregate, or a variant |
|  [08]   | Error code compared against an integer or message text              | `std::errc` or the error enumerator           |
|  [09]   | `std::expected` of a failure no caller can act on                   | Trap naming the defect                        |
|  [10]   | `assert`, `std::terminate`, or `abort` with no message for a defect | Trap naming the defect, in every build        |
|  [11]   | `catch` in `main` returning a status with no text                   | `what()` printed, then the status             |

Entry points (`main`, a C entry, a host callback) test an outcome once and read `*result` or `error()` to translate it to their caller's vocabulary, as imperative code at the boundary.

## [06]-[EFFECTS]

Programs keep I/O at a small boundary around a pure core: each decision is a pure function, and a C entry, composition root, or host callback performs the effects it returns:
- Dependencies take the narrowest form a consumer reads: a value for a snapshot, a callable run on demand, an interface each implementation fills
- Configuration is one aggregate passed by `const&`
- Deferred work takes the form its surrounding code runs on: a host's task system, a worker thread, a sender, or a coroutine
- Work every exit of a scope owes (a release, a rollback, a notification) is a destructor's, of an owner declared where that work becomes owed
- State a computation threads (a cache, an editing session, a random engine) is a value its caller passes, a transition returning its successor
- Libraries return outcomes and hold no hidden fallback, and the application composes retry, timeout, fallback, compensation, and caching around them
- Retries wrap a failure its source documents as transient, on a schedule and under a bound the application passes
- Library code prints and logs nothing, and its host renders the outcomes it receives
- Symbols and classes bind at link time, never through a name string (`dlsym`, `NSClassFromString`, `NSSelectorFromString`)
- Use `references/effects.md` for isolation, injection, scopes, and the form of deferred work
- Use `references/senders.md` for deferral, environments, scopes, policies, and agents through `stdexec`
- Use `references/state.md` for transitions, caches, callback owners, event sourcing, and loops

## [07]-[COROUTINES]

Coroutine frames outlive the call that made them, so nothing a frame reads belongs to its caller:
- Coroutines take parameters by value, as a reference can end before the frame resumes
- Coroutine lambdas with captures take an explicit object parameter by value (`this auto`), which copies the closure into the frame
- No lock, reference into a container, iterator, or view is held across a suspension point
- Tasks return `std::expected`, and no exception leaves a frame
- Reviews list each suspension point, what can run while it is suspended, and each value read before it and used after
- Use `references/coroutines.md` for tasks, captures, suspension points, and generators

## [08]-[SEQUENCES]

Containers follow their most frequent operation:

| [INDEX] | [OPERATION]                                | [CONTAINER]                                                     |
| :-----: | :----------------------------------------- | :-------------------------------------------------------------- |
|  [01]   | Ordered reads, appends                     | `std::vector`, reserved once at a known count                   |
|  [02]   | Count fixed at compile time                | `std::array`                                                    |
|  [03]   | Keyed lookups, read more than written      | `std::flat_map`, `std::flat_set`                                |
|  [04]   | Keyed lookups under steady insert or erase | `std::unordered_map`, `std::map` where key order is read        |
|  [05]   | Lookups a measurement names                | Open addressing (`ankerl::unordered_dense`, `boost::unordered`) |
|  [06]   | Constant lookups                           | Sorted `constexpr` `std::array`, `std::ranges::equal_range`     |
|  [07]   | Insertion and removal at both ends         | `std::deque`                                                    |
|  [08]   | Grid, or fixed-width chunks of a buffer    | One `std::vector` under a `std::mdspan`                         |

- Views transform and one `std::ranges::to` collects, as a collection between stages is a second pass
- Algorithms take a member pointer as projection in place of a comparator lambda reading one member
- Reductions take their named member (`max`, `count_if`, `any_of`, `contains`), and `fold_left` where no member names one and its accumulator is trivially copyable
- Accumulators owning storage are a local the loop fills and the function returns, as a fold moves them in and out at each step
- Parallel sequences come from `zip`, neighbors from `pairwise` or `adjacent`, and runs of one key from `chunk_by`
- Views borrow their range, and a pipeline over a temporary or a local returns collected values
- Views compute on each pass, and a result more than one consumer reads is collected once
- Order a consumer reads never comes from iterating an unordered container
- String-keyed hash maps take a transparent hash with `std::equal_to<>`, and a `std::string_view` finds without allocating
- Elements leave an owned sequence through `std::views::as_rvalue`
- `for` over a range stays where its body performs an effect per element
- Use `references/sequences.md` for projections, reductions, orders, pipelines, positions, and moves

## [09]-[MEMORY]

Code a measurement names changes in order: remove work, copies, and allocations, densify layout, fuse passes, then widen to more threads:
- Element types are small trivially copyable aggregates stored contiguously, their fields in descending alignment
- Fields one pass reads without their neighbors are an array of their own, and cold fields sit behind an index
- Allocations happen outside a loop: capacity is reserved once, and scratch storage belongs to a caller or a type and clears per call
- Functions take a `std::pmr::memory_resource` parameter where their caller picks the source of temporary storage
- Strings a C call or a formatter fills grow through `resize_and_overwrite`, which writes no zero fill
- Queues, caches, and buffers kept across calls hold a bound their owner passes
- Text on a hot path formats through `std::format_to_n` into caller storage and parses through `std::from_chars`
- Cold work on a hot path (an error, a log line, first-use work) is a `[[gnu::cold]]` function the path calls
- Run-time dispatch takes a batch: a virtual member or stored callable receives a `std::span`, never one element per call
- Values written by different threads are `alignas(std::hardware_destructive_interference_size)`, a layout kept off every C interface
- Pointer arithmetic and raw subscripts stay out under `-Wunsafe-buffer-usage`, and a hardened library traps an index past a `std::span`
- Object bytes are read through `std::bit_cast` and `std::as_bytes`, wire order through `std::byteswap` against `std::endian`
- Use `references/memory.md` for measurement, layout, columns, handles, buffers, kernels, lanes, and byte formats

## [10]-[CONCURRENCY]

Shared state has one owner, and work has a scope that joins it:
- Parallel loops run on threads their process keeps: an engine's task system, a caller's pool, or the process-wide parallel scheduler
- State and its `std::mutex` are one type, each field marked `__attribute__((guarded_by(mutex_)))`, and `-Wthread-safety` proves each access
- Members taking the lock state `__attribute__((locks_excluded(mutex_)))`, so a call made while holding it is a finding
- Locked calls return a copy or a moved value, as a view or pointer into guarded state outlives its lock
- Critical sections call no callback or host function
- Waits on one value with no deadline are `std::atomic<T>::wait` on an epoch each wake source advances, and writers notify after their store
- Waits with a deadline or over more than one field are a `std::condition_variable_any` over an annotated guard, its stop token waking it
- Predicates state `__attribute__((requires_capability(mutex_)))` after a lambda's captures, so `-Wthread-safety` reads each guarded field
- Threads serving requests until their owner ends are a `std::jthread` member declared after the state it reads, taking a `std::stop_token`
- Stop requests flow from an owner to each worker it started
- Elements disjoint by index need no lock, and a shared counter is a `std::atomic`
- Values another thread can change are loaded once into a local, then tested and used from it
- Atomic orders are `relaxed` where a value publishes no other data, `release` with `acquire` where it does, `seq_cst` for one shared order
- Real-time paths sending no Objective-C message are `noexcept [[clang::nonblocking]]`, as `-Wfunction-effects` reports each send, lock, or allocation
- Use `references/concurrency.md` for parallel loops, guarded state, workers, deadlines, and atomics

## [11]-[COMPILE_TIME]

Functions a constant expression can evaluate are `constexpr`, and a value that must exist before run time comes from `consteval`:
- Templates constrain each parameter by the narrowest standard concept their body calls, a declared concept on its second use
- Types a template rejects fail its constraint, and the rejection is an overload no call selects and a `requires` expression can read
- Template bodies reading no template parameter are a non-template function the template calls, one instance serving every type
- Tables a formula fills are `constexpr` values built by a lambda called in place
- Objects with static storage are `constexpr`, `constinit` where they change
- Packs index by position, bind through a structured binding pack, and reduce through a fold expression
- Use `references/compile-time.md` for checked literals, computed tables, constraints, and packs

## [12]-[VALUES]

Values take the type stating their meaning, decoded once where they enter:

| [INDEX] | [VALUE]         | [TYPE]                                                                |
| :-----: | :-------------- | :-------------------------------------------------------------------- |
|  [01]   | Quantity        | Unit type (`mp-units`), or an aggregate with the operations it allows |
|  [02]   | Instant or date | `std::chrono` `sys_time`, `sys_days`, `steady_clock` for an interval  |
|  [03]   | Identifier      | Distinct type over its bytes, compared bytewise                       |
|  [04]   | Text            | `std::string` in UTF-8, `std::string_view` borrowed                   |
|  [05]   | Decimal amount  | Decimal type (`boost-decimal`), never binary floating point           |
|  [06]   | Path, version   | `std::filesystem::path`, parsed version type                          |
|  [07]   | Size            | `std::size_t` for storage, `std::uint64_t` for a file or wire size    |

- Text a C call reads ends in a terminator its type states (`std::string::c_str()`), as a `std::string_view` states none
- Formatted text takes no locale (`std::format` without `L`) and is never compared or parsed back
- Case folding, normalization, and collation come from a Unicode library, as `<cctype>` reads one byte in one locale

## [13]-[NUMERICS]

Numeric facts come from the package or standard header that states them:

| [INDEX] | [FACT]                    | [MEMBER]                                                          |
| :-----: | :------------------------ | :---------------------------------------------------------------- |
|  [01]   | Constant                  | `<numbers>` (`std::numbers::pi_v<T>`)                             |
|  [02]   | Linear algebra            | `Eigen`, or the platform's BLAS and LAPACK                        |
|  [03]   | Special function, root    | `boost-math`                                                      |
|  [04]   | Transform                 | `fftw3`, or the platform's FFT                                    |
|  [05]   | Arbitrary precision       | `boost-multiprecision`                                            |
|  [06]   | Geometric predicate       | `CGAL`                                                            |
|  [07]   | Bit work                  | `<bit>` (`std::bit_ceil`, `std::countr_zero`)                     |
|  [08]   | Interpolation, distance   | `std::lerp`, `std::midpoint`, `std::hypot`                        |
|  [09]   | Small difference          | `std::expm1`, `std::log1p`                                        |
|  [10]   | Overflow, narrowing, sign | `ckd_add`, `ckd_sub`, `ckd_mul`, `std::in_range`, `std::cmp_less` |

- Computed values compare within `max(absolute, relative * max(abs(a), abs(b)))` of caller tolerances, as an absolute bound alone fails at large magnitudes and a relative one at zero
- `==` on computed floating-point values is a finding (`-Wfloat-equal`), and ULP distances stay in tests
- Long sums are pairwise or compensated, and an update cancelling large terms takes the form that does not (Welford's, `expm1`)
- Code states whether it needs fused or separate rounding: `std::fma` fuses everywhere, and `-ffp-contract` decides `a * b + c` per target and build
- `-ffast-math` stays off where code reads NaN, infinity, or signed zero, or relies on source order of a sum
- Sizes and offsets multiply in their wide type, each operand widened before its operation
- Saturation clamps in the wide type before one narrowing, as saturating members differ by library
- Use `references/memory.md` for checked arithmetic and byte order

## [14]-[MODULES]

Headers are self-contained, and named modules build where every toolchain of their consumers scans them. Each kind of module unit has one job:

| [INDEX] | [UNIT]                 | [DECLARATION]             | [HOLDS]                                               |
| :-----: | :--------------------- | :------------------------ | :---------------------------------------------------- |
|  [01]   | Primary interface      | `export module m;`        | `export import :part;` for every interface partition  |
|  [02]   | Interface partition    | `export module m:part;`   | Exported declarations of one concept                  |
|  [03]   | Internal partition     | `module m:part;`          | Declarations units of `m` import and no consumer sees |
|  [04]   | Implementation unit    | `module m;`               | Definitions of functions an interface declares        |
|  [05]   | Global module fragment | `module;` then `#include` | Every header: other packages' and C                   |

- Packages a toolchain without module scanning also builds declare their interface in headers and import no named module
- Exported names are declarations a consumer writes, and everything else stays attached to its module and unexported
- Source unit functions, variables, and types no header declares sit in an anonymous namespace
- Header definitions are `inline`, `constexpr`, `consteval`, templates, or members, and headers hold no anonymous namespace
- Use `references/modules.md` for headers, each unit, and the global module fragment

## [15]-[C_ABI]

C interfaces are plain C headers a binding generator and each unit of the library parse alike, with no C++ type, and every entry of one library takes the same form per decision:
- Entries state one transfer of ownership per pointer, one way to report failure, one thread contract, and a version their bindings compare
- Definitions are `noexcept`, and no C++ or Objective-C exception crosses an entry
- Aggregates standing for a C++ or SDK type assert its layout where they convert
- Callers of a callback read their state again after it, and a context ends once, after the last call in flight
- Use `references/c-abi.md` for the choices with their tradeoffs and the decisions a design answers

## [16]-[PLATFORMS]

Compilers, libraries, and hosts decide which members code can name:
- Members come from the newest standard every toolchain building the code implements, and `references/current-forms.md` states each member's libraries
- Code loaded by a host takes that host's compiler, standard library, language standard, containers, naming, and exception and RTTI settings
- Standard library types cross no boundary between toolchains, each toolchain building its own copy of a package
- Use `references/current-forms.md` for current forms, library differences, C++20 forms, and packages for absent members
- Use `references/platforms.md` for toolchains and hosts

### [16.1]-[OBJECTIVE_CPP]

Objective-C++ units build under ARC (`-fobjc-arc`), follow every rule above, and hold Objective-C objects in C++ types:
- Objective-C objects a C++ member holds are strong references: copying its value retains, and its destructor releases
- References back to an owner are `__weak` members, which read `nil` once that owner ends, loaded once into a strong local per scope
- Core Foundation results of a `Create` or `Copy` function enter ARC through `CFBridgingRelease`
- Headers a C++ unit includes name no Objective-C type, and an owner defined in a `.mm` unit holds them
- Loops and thread entries creating Objective-C temporaries run inside `@autoreleasepool`
- Completion handlers run once on every path (`-Wcompletion-handler`)
- `@throw` and `@try` stay out, as Objective-C exceptions are programmer errors, and an `NSError**` result decodes into `std::expected` at its call
- Objects a host lends for one call stay in locals of the call receiving them
