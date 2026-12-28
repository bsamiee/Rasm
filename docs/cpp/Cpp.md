# [CPP]

Meaning, lifetime and cost of C++2d as the workspace compiles it. Use [functional C++](../functional/Cpp.md) for the shape of code and [architecture](../architecture/Cpp.md) for files and names.

## [01]-[TOOLCHAIN]

Clang 23 builds every unit outside the `unreal` family with `-std=c++2d` and `-fexperimental-library` against its own libc++ headers. Windows builds pair it with Microsoft's STL, so a portable unit uses what both libraries declare. `<version>` defines a `__cpp_lib_*` macro for each library feature.

| [INDEX] | [LANGUAGE_FEATURE]                                       | [STATE]                                                  |
| :-----: | :------------------------------------------------------- | :------------------------------------------------------- |
|  [01]   | `Ts...[I]`, `args...[I]`                                 | Compiles                                                 |
|  [02]   | `const auto& [head, ...tail] = record`                   | Compiles inside a template                               |
|  [03]   | `if (auto [a, b] = record)`, `constexpr auto& [a, b]`    | Compiles. The condition tests the record                 |
|  [04]   | `template for`                                           | Compiles over tuples and braced lists. An array fails    |
|  [05]   | Constraints subsuming through `(Concept<Ts> && ...)`     | Compiles                                                 |
|  [06]   | `#embed`, `= delete("reason")`, `_`, `[[indeterminate]]` | Compiles                                                 |
|  [07]   | Concepts as template arguments                           | Compiles                                                 |
|  [08]   | `pre`, `post`, `contract_assert`                         | Fails. Return a refusal or call `__builtin_verbose_trap` |
|  [09]   | `^^entity` and `<meta>`                                  | Fails. Use binding packs, column tables or `magic_enum`  |
|  [10]   | `throw` during constant evaluation                       | Fails. Call `std::abort()` in the refused branch         |
|  [11]   | `break label;`, `match`                                  | Fails. Return from a function, visit a variant           |

Facilities libc++ lacks take the form beside them:

| [INDEX] | [MISSING]                                                                | [USE]                                                                                                  |
| :-----: | :----------------------------------------------------------------------- | :----------------------------------------------------------------------------------------------------- |
|  [01]   | `views::chunk`, `slide`, `cartesian_product`, `cache_latest`, `as_input` | [Iteration forms](../functional/Cpp.md#04-iteration)                                                   |
|  [02]   | `std::function_ref`, `move_only_function`, `copyable_function`           | Constrained parameter, member of type `F`, `std::function`                                             |
|  [03]   | `std::bind_back<fn>`                                                     | `bind_back(fn, last)`. `bind_front<fn>` exists                                                         |
|  [04]   | `std::indirect`, `polymorphic`                                           | `std::vector<Node>` in an arm, `std::unique_ptr`                                                       |
|  [05]   | `std::inplace_vector`, `hive`                                            | `boost::container::static_vector`, keyed `std::vector`                                                 |
|  [06]   | `std::submdspan`                                                         | `layout_stride::mapping` from the slice's first element                                                |
|  [07]   | `std::simd`, `std::linalg`                                               | Vectorizable loop, `<simd/simd.h>` on Apple, Eigen                                                     |
|  [08]   | `std::start_lifetime_as`                                                 | `std::bit_cast` of copied bytes, `__builtin_assume_aligned` in a `static_cast` for bytes read in place |
|  [09]   | `std::generator`, `std::execution` senders                               | `std::jthread` with a stop token, Dispatch queues                                                      |
|  [10]   | `std::atomic<std::shared_ptr<T>>`, hazard pointers, `<rcu>`              | `std::shared_ptr<const T>` copied under a mutex                                                        |

## [02]-[CLOSURES_AND_CALLABLES]

`[&]` grants implicit reference capture where the language requires it, including for some entities in a discarded `if constexpr` arm. Simple copy capture of a reference copies its referent. `[value = ref]` deduces a value member and `[&value = ref]` borrows the referent. Copying a span, cursor or reference wrapper keeps the original dependency. [Lambda captures](https://eel.is/c++draft/expr.prim.lambda.capture).

| [INDEX] | [FORM]                                               | [CONTRACT]                                                                   |
| :-----: | :--------------------------------------------------- | :--------------------------------------------------------------------------- |
|  [01]   | `[]`                                                 | No captures. Converts to a function pointer and can be a template argument   |
|  [02]   | `[=]`                                                | Implicit `this` capture under it is deprecated                               |
|  [03]   | `[this]`, `[*this]`                                  | Pointer to the original object, or a copy of it                              |
|  [04]   | `[... held = std::move(args)]`, `[&... held = args]` | Pack of stored values, or of borrows. A simple capture writes `[args...]`    |
|  [05]   | `[]<typename T>(T&& x) requires C<T>`                | Explicit template head with a trailing constraint                            |
|  [06]   | `[](this const auto& self, const Node& node)`        | Names the closure for recursion. Cannot be `mutable` or convert to a pointer |
|  [07]   | `[state]() mutable`                                  | Permits changes to the captured copy                                         |
|  [08]   | `[](auto x) static`                                  | Static call operator with no object parameter, for an empty capture list     |
|  [09]   | `[] [[nodiscard]] (auto x)`                          | Front attribute belongs to the call operator                                 |
|  [10]   | `[]() noexcept -> decltype(auto)`                    | `return (member);` returns a reference, `return member;` its type            |

Explicit object member functions state their receiver as the first parameter. They cannot be virtual or take trailing qualifiers, and their address is an ordinary function pointer. The receiver's category decides which captured arguments a call can borrow or consume:

```cpp
template <typename... Input>
constexpr auto bind_arguments(Input&&... input) {
    return [... held = std::forward<Input>(input)]<typename Self, typename Operation>(this Self&&, Operation&& operation) -> decltype(auto)
        requires std::invocable<Operation, decltype(std::forward_like<Self>(held))...>
    { return std::invoke(std::forward<Operation>(operation), std::forward_like<Self>(held)...); };
}
```

Bind a `unique_ptr<Reading>`. `std::as_const(bound)(observer)` hands an observer a const reference, and a consumer taking the pointer by value is refused there. `std::move(bound)(consume)` presents xvalues, so the consumer takes ownership. A reference returned from a temporary binder dangles.

| [INDEX] | [REPRESENTATION]                  | [OWNERSHIP_AND_DISPATCH]                                           |
| :-----: | :-------------------------------- | :----------------------------------------------------------------- |
|  [01]   | Constrained callable parameter    | Concrete type, inlined. The caller or the parameter owns its state |
|  [02]   | Class template member `F`         | Stored callable with move-only captures, one type per closure      |
|  [03]   | `std::function`                   | Owned, erased and copyable. An empty call throws                   |
|  [04]   | Object pointer and entry function | Erased context across a C boundary, with a disposer                |

## [03]-[TEMPLATE_SELECTION]

Deduction, viability and ordering are distinct. `std::type_identity_t<T>` makes a parameter a non-deduced context, so a second operand converts after the first fixes `T`. A constrained candidate drops out when its requirement substitutes invalidly in the immediate context. Instantiating a helper's body can still be a hard error. [Deduction](https://eel.is/c++draft/temp.deduct), [Requires expressions](https://eel.is/c++draft/expr.prim.req).

```cpp
struct Marker {
    std::array<std::byte, 4> bytes;

    friend constexpr auto encode(const Marker& value) noexcept { return std::span{value.bytes}; }
};

template <typename Value>
concept Encodable = requires(const Value& value) {
    { std::views::all(encode(value)) } -> std::ranges::contiguous_range;
    requires std::same_as<std::ranges::range_value_t<decltype(encode(value))>, std::byte>;
};

template <typename Value>
concept Fixed_encoding = Encodable<Value> && requires(const Value& value) { requires(decltype(std::span{encode(value)})::extent != std::dynamic_extent); };

template <Encodable... Fields>
constexpr auto pack_record(const Fields&... fields) {
    return std::views::concat(encode(fields)..., std::span<const std::byte, 0>{}) | std::ranges::to<std::vector>();
}

template <Fixed_encoding... Fields>
constexpr auto pack_record(const Fields&... fields) {
    std::array<std::byte, (0UZ + ... + decltype(std::span{encode(fields)})::extent)> bytes;
    std::ranges::copy(std::views::concat(encode(fields)..., std::span<const std::byte, 0>{}), bytes.begin());
    return bytes;
}
```

Argument-dependent lookup selects each encoder from the field's type. A record of fixed encodings selects the array overload, as its fold subsumes the shared `Encodable` atom. Repeating the requires-expression in place of the concept would create a distinct atom and an ambiguity. The empty span supplies `concat`'s one input for an empty pack. Alignment, framing and byte order stay requirements of the format.

| [INDEX] | [MECHANISM]                           | [SELECTION_BOUNDARY]                                                           |
| :-----: | :------------------------------------ | :----------------------------------------------------------------------------- |
|  [01]   | Class template partial specialization | Decomposes a family such as `std::span<Element, Extent>`                       |
|  [02]   | Function template overload            | Takes part in selection. A specialization defines what selection already chose |
|  [03]   | `if constexpr`                        | Discards an arm after selection, while an overload changes viability           |
|  [04]   | Deduction guide                       | Chooses the class template specialization before the object is initialized     |
|  [05]   | Hidden friend                         | Associates an unqualified operation with its argument's type                   |
|  [06]   | `extern template`                     | Suppresses implicit instantiation where another unit holds the definition      |
|  [07]   | `if consteval`                        | Splits constant evaluation from run time                                       |
|  [08]   | Immediate escalation                  | Function templates turn immediate around a call needing constant arguments     |

Probing an incomplete type fixes a concept's answer for the program, so test a type after its definition. A template argument turns a value into identity: `Tile{16, 4}` names one instantiation for every caller, and a label or address added to `Tile` creates another with the same machine code. Equal character arrays reached through separate pointers are different arguments, while an owned array inside a structural class compares by content. [Template argument equivalence](https://eel.is/c++draft/temp.type).

## [04]-[ALGEBRAIC_DECISIONS]

Subscribers can share the generation they await. One resolution removes them all and returns a batch of owned deliveries, and an obsolete completion has none:

```cpp
template <typename Generation, typename Subscriber, typename Outcome>
auto resolve(std::multimap<Generation, Subscriber>& pending, const Generation& generation, Outcome outcome) {
    const auto [first, last] = pending.equal_range(generation);
    auto deliveries = std::views::zip(std::ranges::subrange(first, last) | std::views::values, std::views::repeat(std::move(outcome)))
                      | std::ranges::to<std::vector<std::tuple<Subscriber, Outcome>>>();
    pending.erase(first, last);
    return deliveries;
}
```

`zip` stops at the end of the matching range, and collecting copies each subscriber and result before erasure. The lazy zip would keep iterators into erased nodes. Share a large result through `std::shared_ptr<const T>`. A failed allocation leaves the pending entries in place. Extract under the lock and deliver after it, so a call arriving during delivery registers a new generation without touching the batch.

Visiting independent sums takes a callable for every combination, and a product of exclusive variants admits combinations that cannot occur. One variant of legal products avoids both. A throwing replacement can leave a variant `valueless_by_exception()`. An `&&`-qualified transition restricts the call, and the body still has to move for the state to be consumed.

Eigen keeps operands as an expression tree until assignment. A disjoint destination evaluates directly, and an update of the source needs `eval()` before any coefficient is replaced:

```cpp
constexpr auto skew_component(const auto& input) { return (input - input.transpose()) * 0.5; }

auto remove_symmetric_component(Eigen::MatrixXd& input) -> void { input = skew_component(input).eval(); }
```

On `[[0, 4], [2, 0]]` the skew component is `[[0, 1], [-1, 0]]`. Direct assignment overwrites an off-diagonal coefficient its transposed partner still reads. `auto` over an Eigen expression stores references to its operands, so name the matrix type where the result outlives them. [Eigen aliasing](https://libeigen.gitlab.io/eigen/docs-nightly/group__TopicAliasing.html).

## [05]-[TRAVERSAL]

View composition chooses when work runs and what a reference means. `transform(decode) | filter(accepted)` calls `decode` during the search and again on dereference. A `borrowed_range` can still borrow elements of an owner that dies, and a filter iterator depends on the predicate held by its view. [Range adaptors](https://eel.is/c++draft/range.adaptors).

| [INDEX] | [EXPRESSION]                                        | [EVALUATION]                                                              |
| :-----: | :-------------------------------------------------- | :------------------------------------------------------------------------ |
|  [01]   | `ranges::min_element(records, {}, &Reading::volts)` | Compares projections and returns the record's position                    |
|  [02]   | `views::zip`, `zip_transform`                       | Stop at the shortest input. Equal lengths are a separate check            |
|  [03]   | `views::adjacent<N>`, `pairwise`                    | Overlapping windows of a fixed width                                      |
|  [04]   | `views::chunk_by`                                   | Groups consecutive runs. Global grouping needs order or a keyed reduction |
|  [05]   | `views::concat(a, b)`                               | Joins ranges with a common reference type                                 |
|  [06]   | `ranges::fold_left`, `fold_left_with_iter`          | Accumulate from the left. The second also returns the end it reached      |
|  [07]   | `inclusive_scan`, `exclusive_scan`                  | Store prefixes, and may regroup the operation                             |
|  [08]   | `transform_reduce`                                  | May regroup and permute. Partial results reach both sides                 |
|  [09]   | `ranges::to<Container>`                             | Owned elements when the element type owns them                            |

Means merge as `{weighted_sum, total_weight}` with identity `{0, 0}`, divided once at the end. For values `(10, 4)` with weights `(1, 3)` the merged state `(22, 4)` gives `5.5`, and averaging partition means gives `7`. Signed weights can cancel to zero. Floating-point addition changes with grouping, so fix the merge order where results must repeat.

`and_then` needs one error type, and `transform_error` converts it. A fold over an `expected` accumulator keeps reading its source after a failure, so a search or a stopping driver owns the early exit:

```cpp
auto first_reading(std::ranges::viewable_range auto&& lines, std::optional<std::expected<double, std::errc>> (*decode)(std::string_view), auto accept)
    -> std::expected<std::optional<double>, std::errc> {
    auto readings = std::forward<decltype(lines)>(lines) | std::views::transform(decode) | std::views::join;
    const auto settles = [&accept](const std::expected<double, std::errc>& reading) { return reading.transform(accept).value_or(true); };
    const auto found = std::ranges::find_if(readings, settles);
    return found == std::ranges::end(readings) ? std::expected<std::optional<double>, std::errc>{} : (*found).transform([](double value) { return std::optional{value}; });
}
```

`decode` returns an empty optional for a line without a reading. `join` holds each optional while the search visits it, so reading the match decodes nothing again. `accept` returns `bool` and sees decoded readings alone, and a decoding failure ends the search as the result. The search leaves the cursor on its match and never reads the next line.

## [06]-[LAYOUTS]

`std::mdspan<Element, Extents, Layout, Accessor>` separates shape, the mapping of indices to offsets, and access. `layout_right` makes the last index contiguous and `layout_left` the first, so `[frame, channel]` states interleaved and planar storage without changing the coordinates:

```cpp
template <typename Layout>
auto channel_energy(std::mdspan<const double, std::dextents<std::size_t, 2>, Layout> frames, std::size_t channel) -> double {
    return std::ranges::fold_left(std::views::indices(frames.extent(0)), 0.0, [&](double sum, std::size_t frame) {
        const double sample = frames[frame, channel];
        return sum + sample * sample;
    });
}

auto column(std::mdspan<const double, std::dextents<std::size_t, 2>> frames, std::size_t channel) {
    const std::layout_stride::mapping mapping{std::dextents<std::size_t, 1>{frames.extent(0)}, std::array{frames.stride(0)}};
    return std::mdspan{&frames[0UZ, channel], mapping};
}
```

- Both layouts run one body. The planar traversal reads adjacent samples, and the interleaved one strides over the channels
- `column` slices by hand, with a stride mapping from the slice's first element
- `required_span_size()` is the storage a mapping reaches. `is_unique()` speaks of collisions inside one mapping, never between views
- Vectorization takes a counted loop, contiguous access and a reduction that may regroup
- `-ffp-contract=off` is in force, so a fused multiply-add is written as `std::fma`

## [07]-[LIFETIME_AND_STORAGE]

Storage, lifetime and identity are independent. A generation tells apart successive objects at one address, and a monotonic allocator keeps the bytes of an object long after it died. [Object lifetime](https://eel.is/c++draft/basic.life).

| [INDEX] | [OPERATION]                         | [GUARANTEE]                                                           |
| :-----: | :---------------------------------- | :-------------------------------------------------------------------- |
|  [01]   | `construct_at`, `destroy_at`        | Start and end a lifetime in storage the caller supplies               |
|  [02]   | `std::launder`                      | Usable pointer to an object that exists at the address                |
|  [03]   | `std::bit_cast<T>`, `std::as_bytes` | Convert a representation, or read its bytes, in native byte order     |
|  [04]   | `[[no_unique_address]]`             | Lets an empty member share an address, which changes the ABI          |
|  [05]   | `std::is_sufficiently_aligned<N>`   | Tests alignment, which `assume_aligned<N>` states without a test      |
|  [06]   | `allocate_at_least`                 | Reports the capacity an allocator granted                             |
|  [07]   | `std::out_ptr`, `std::inout_ptr`    | Give a C function a slot, and update the owner as the expression ends |
|  [08]   | `std::atomic_ref`                   | Atomic access to an ordinary object, for every access while it exists |
|  [09]   | `std::is_within_lifetime`           | Tells which union member is active, in constant evaluation alone      |

Decoders establish alignment, extent and valid values before they present a typed view. Records of another byte order or version need their own decoding, even when their size matches. `std::byteswap` reverses an integer, `std::endian` names the native order, and `std::bit_ceil` requires a representable result. Trivial copyability gives byte copies. Moving and destroying an object is no byte copy.

`std::pmr::polymorphic_allocator` dispatches to a resource that must outlive its users. `monotonic_buffer_resource::release()` ends the storage while containers still point into it. Moving between containers with different resources moves each element:

```cpp
class Samples {
public:
    explicit Samples(std::pmr::memory_resource& memory)
        : values_{&memory} {}

    auto append(double sample) -> void { values_.push_back(sample); }

    auto view(this const Samples& self [[clang::lifetimebound]]) noexcept -> std::span<const double> { return self.values_; }

    auto view(this const Samples&&) = delete("a view outlives this temporary");

private:
    std::pmr::vector<double> values_;
};
```

Reallocation in `append` ends the old elements and invalidates every span, though the resource keeps their bytes. The deleted overload refuses a temporary, and `lifetimebound` lets Clang report a span that escapes its owner. A helper taking a const reference must repeat the annotation. Failures of a close or commit belong in an operation the caller sees, with the destructor cleaning up what is unfinished.

## [08]-[CONSTANT_EVALUATION]

Decomposition follows array, tuple or accessible member rules, and a binding pack reaches each field of a record inside a template. Where names and external identities matter, a table of columns drives every reader:

```cpp
template <typename Member>
struct Column {
    std::string_view name;
    Member member;
};

inline constexpr std::tuple columns{Column{"volts", &Reading::volts}, Column{"channel", &Reading::channel}};

auto encode_fields(const Reading& reading, auto emit) -> void {
    template for (constexpr auto column : columns) { emit(column.name, std::invoke(column.member, reading)); }
}
```

Each iteration has its own types, so `emit` receives `double` and `unsigned` without erasure. A stable external name survives a rename of the member. `static_assert` takes any constant with `size()` and `data()` as its message, and `static constexpr` tables sit at namespace scope, where Clang emits their values. `#embed` supplies a file's bytes with `limit`, `prefix`, `suffix` and `if_empty`, and the build must name the file as an input.

## [09]-[CONCURRENCY]

Acquire loads that observe a release store see everything written before that store. Shared ownership keeps a snapshot alive, and a mutable pointee still needs synchronization. A stop request ends no borrow already handed out. [Atomic ordering](https://eel.is/c++draft/atomics.order).

```cpp
template <typename Request>
class Latest {
public:
    auto post(Request request) -> void {
        {
            const std::scoped_lock held{gate_};
            pending_ = std::move(request);
        }
        ready_.notify_one();
    }

    auto next(std::stop_token stop) -> std::optional<Request> {
        std::unique_lock held{gate_};
        return ready_.wait(held, std::move(stop), [this] { return pending_.has_value(); }) ? std::exchange(pending_, std::nullopt) : std::nullopt;
    }

private:
    std::mutex gate_;
    std::condition_variable_any ready_;
    std::optional<Request> pending_;
};
```

- Newer requests replace a waiting one, and `std::nullopt` means stopped, as the predicate holds for every other return
- `std::condition_variable_any` waits on the token itself, so no second flag and no timeout poll the stop
- `std::jthread` requests a stop and joins in its destructor. Joining on the only thread that can serve the worker's request deadlocks
- Name the worker after the state it reads, as members die in reverse order and the join must come first
- Publish a snapshot by copying a `std::shared_ptr<const T>` under a mutex, and read through the copy after unlocking

## [10]-[ABI]

`extern "C"` supplies language linkage alone, and a signature with that linkage can still use C++ types. Layout, exceptions and allocation are separate decisions. Class layout, inline members, allocator arguments and vtables all belong to a C++ type's ABI, even behind a pointer to an implementation. [Language linkage](https://eel.is/c++draft/dcl.link).

Plug-in boundaries return a sized record of function pointers and an opaque context with its own disposer. Producers extend the record after the agreed prefix. Each side releases what it allocated.

## [11]-[ATTRIBUTES_AND_DIAGNOSTICS]

| [INDEX] | [DECLARATION_OR_FLAG]                                      | [EFFECT]                                                                    |
| :-----: | :--------------------------------------------------------- | :-------------------------------------------------------------------------- |
|  [01]   | `[[nodiscard("reason")]]`                                  | Reports a discarded result, or a discarded value of the marked type         |
|  [02]   | `[[assume(condition)]]`                                    | Lets the optimizer rely on the condition. A false one is undefined behavior |
|  [03]   | `[[clang::lifetimebound]]`                                 | Ties the result to the parameter or receiver it points into                 |
|  [04]   | `[[clang::lifetime_capture_by(x)]]`, `[[clang::noescape]]` | States who keeps an argument, or that nobody does                           |
|  [05]   | `[[clang::nonblocking]]`, `[[clang::nonallocating]]`       | Checked through each call under `-Wfunction-effects`                        |
|  [06]   | `capability`, `guarded_by`, `requires_capability`          | Checked locking under `-Wthread-safety`                                     |
|  [07]   | `[[clang::trivial_abi]]`                                   | Passes an owning type in registers, which changes the ABI                   |
|  [08]   | `[[clang::annotate(...)]]`                                 | Attaches constants a generator reads from the syntax tree                   |
|  [09]   | `[[gnu::nothrow]]`                                         | States that nothing propagates, so callers drop unwind code                 |
|  [10]   | `#pragma clang assume_nonnull begin`                       | Makes unmarked pointers `_Nonnull`                                          |
|  [11]   | `-Rpass=`, `-Rpass-missed=`, `-Rpass-analysis=`            | With `loop-vectorize`, what the vectorizer did, refused and why             |

`Samples::view` lets Clang report some escaping spans, and growth still invalidates a legal borrow. Effects belong on the function type when analysis crosses an indirect call. [Clang attributes](https://clang.llvm.org/docs/AttributeReference.html), [Function effects](https://clang.llvm.org/docs/FunctionEffectAnalysis.html), [Thread safety](https://clang.llvm.org/docs/ThreadSafetyAnalysis.html).
