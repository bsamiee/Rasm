# C++

## Closure state and callable types

`[&]` grants implicit reference capture where the language requires capture. Implicit capture is syntactic and can include a potentially referenced entity in a discarded `if constexpr` arm. For capture analysis, `typeid` does not provide the ordinary unevaluated-operand exclusion. Returning the closure, storing it, or suspending its coroutine can extend use past the life of the captured entity. With a reference variable, reference capture follows the referent's lifetime. Simple copy capture of a reference to an object stores a copy of the referred-to object. `[value = ref]` deduces a value member and `[&value = ref]` preserves the borrow. A copy of a span, reference wrapper, cursor, or coroutine handle still carries its original dependency. A nested lambda's capture depends on how the immediately enclosing lambda captured that entity. [Lambda captures](https://eel.is/c++draft/expr.prim.lambda.capture).

| Form | Contract |
|---|---|
| `[]` | No local captures. Eligible closures have a function-pointer conversion and an empty capture list gives a structural closure type |
| `[=]`, `[&, key]`, `[=, &cache]` | Default capture with per-entity exceptions. Implicit `this` capture under `[=]` is deprecated |
| `[this]`, `[*this]` | Pointer to the original object or a copied enclosing object. The copy follows that object's copy semantics |
| `[...held = std::forward<T>(input)]`, `[&...held = input]` | A pack of stored values or a pack of borrows. A simple-capture expansion puts the ellipsis after the name in `[input...]` |
| `[]<class T> requires C<T> (T&& x) requires D<T>` | Explicit template head and trailing associated constraint. `auto` parameters append invented template parameters |
| `[](this auto&& self, auto&& x)` | Explicit object parameter deduces the receiver's category and qualification and gives recursive closures a name |
| `[state]() mutable` | Makes the implicit call operator nonconst and permits changes to its captured copy |
| `[](auto x) static` | Static call operator with an empty capture list and no object parameter |
| `[] [[nodiscard]] (auto x)` | Front attribute appertains to the call operator. Back attributes at their grammar position appertain to its function type |
| `[]() consteval` | Every immediate invocation must satisfy constant evaluation. Pointers to immediate functions have restricted escape |
| `[]() noexcept -> decltype(auto)` | Exception guarantee and expression-based return deduction. `return (member);` can return a reference where `return member;` returns its declared type |

An explicit object member function uses its first parameter to express the receiver contract. Its address has ordinary function-pointer type, and it cannot be virtual or use trailing cv/ref qualifiers. A lambda with an explicit object parameter cannot be `mutable` and loses the implicit captureless conversion to function pointer. A generic captureless lambda under the applicable rules has a conversion function template. A generic or non-generic lambda can use `constexpr`, `consteval`, or conditional `noexcept(noexcept(expression))` under the respective rules. [Closure and conversion grammar](https://eel.is/c++draft/expr.prim.lambda.closure), [Explicit object member functions](https://wg21.link/P0847R7), [Static call operators](https://wg21.link/P1169R4).

A reusable bound argument set can let its receiver category determine which operations can borrow and which can consume. Pass the operation at invocation time so the same stored state serves multiple protocols.

```cpp
#include <functional>
#include <utility>

template<class... Input>
auto bind_arguments(Input&&... input) {
    return [...held = std::forward<Input>(input)]
        <class Operation>(this auto&& self, Operation&& operation) -> decltype(auto)
        requires requires {
            std::invoke(std::forward<Operation>(operation),
                        std::forward_like<decltype(self)>(held)...);
        }
    {
        return std::invoke(std::forward<Operation>(operation),
                           std::forward_like<decltype(self)>(held)...);
    };
}
```

A binder containing a `std::unique_ptr<T>` accepts a `const std::unique_ptr<T>&` observer through a const lvalue and a by-value consumer through an rvalue. An rvalue call makes consumption possible. The implementation of the operation determines whether a move occurs, and the same binder can still be named afterward. A consumer returning a reference into temporary bound state can dangle. A sink and a reusable decorator need different return and retention contracts. For a decorator observing the stored result after invocation, constrain invocation of the observer with the actual stored type and category, commonly `const std::decay_t<std::invoke_result_t<F&, X>>&`. Deal separately with `void`, returned borrows, and prvalues whose type is immovable. Returning a named materialized result can require a move even when initial construction enjoyed guaranteed elision. [Invocation](https://eel.is/c++draft/func.invoke), [`forward_like`](https://eel.is/c++draft/forward), [Copy elision](https://eel.is/c++draft/class.copy.elision).

| Representation | Ownership and dispatch |
|---|---|
| Constrained callable parameter | Concrete callable participates in overload resolution and specialization. The caller or parameter-passing form owns its state |
| `std::function_ref<R(Args...)>` | C++26 borrowed erased call target. A wrapper copy carries the same borrowed callable lifetime |
| `std::move_only_function`, `std::copyable_function` | Owning erased callables with qualified signatures. Calling without a target violates a precondition |
| `std::function` | Legacy copyable ownership with `bad_function_call` for an empty call. Its const call operator can invoke a mutable target |
| Object pointer and entry function | Explicit erased context protocol. The disposer and ABI determine ownership and calling convention |

Erase at a boundary where signature stability or instantiation cost justifies it. Call overhead, allocation, and code duplication are independent costs. A virtual call can devirtualize when the receiver is provable. An erased call can avoid allocation for an eligible small target while still producing an indirect branch. `std::invoke` handles callable objects, pointer-to-member operations, and `std::reference_wrapper` through one protocol. `std::invoke_r<R>` adds an explicit result conversion and `void` handling. [Callable wrappers](https://eel.is/c++draft/func.wrap), [Invocation and result conversion](https://eel.is/c++draft/func.invoke).

## Template identity, viability, and specialization

Deduction, candidate viability, and ordering are distinct. `std::type_identity_t<T>` makes a parameter a non-deduced context, so a second operand can convert after the first fixes `T`. A constrained candidate drops out when its dependent requirement substitutes invalidly in immediate context. Instantiating a side-effecting helper declaration or a body can still cause a hard error. A `requires` expression evaluates dependent requirements in lexical order. A nondependent invalid expression outside a templated declaration remains ill-formed. [Deduction rules](https://eel.is/c++draft/temp.deduct), [Requires expressions](https://eel.is/c++draft/expr.prim.req), [Immediate context](https://wg21.link/P4149R1).

```cpp
#include <concepts>
#include <type_traits>

template<class T>
concept Encodable = requires(const T& value) { encode(value); };

template<class T>
concept FixedEncoding = Encodable<T> && requires {
    typename std::integral_constant<decltype(T::encoded_extent), T::encoded_extent>;
};

template<class... T> requires (Encodable<T> && ...)
void write_record(const T&... fields);

template<class... T> requires (FixedEncoding<T> && ...)
void write_record(const T&... fields);
```

The second overload can prepare one fixed-layout buffer. C++26 fold-expanded constraints can order the overloads via the shared `Encodable` atom, provided the expansions have the required compatible pack structure. Earlier modes can treat each fold as a single unrelated atom. Copying `requires(const T& value) { encode(value); }` into a second concept loses atomic identity even if both expressions accept the same arguments. Requiring `T::encoded_extent` as a constant template argument establishes compile-time usability. The format still owns its unit, admissible extent, and field alignment laws. [Atomic constraints](https://eel.is/c++draft/temp.constr.atomic), [Subsumption](https://eel.is/c++draft/temp.constr.order), [Fold-expanded constraints](https://wg21.link/P2963R3).

| Mechanism | Selection boundary |
|---|---|
| Class or variable template partial specialization | Decomposes an entire representation family such as `std::span<Element, Extent>` |
| Function template overload | Enters candidate selection independently. An explicit function specialization supplies a definition for a selected specialization |
| `if constexpr` | Discards an implementation arm in a dependent specialization. Overloads can change viability, result, and exception guarantee before a body is instantiated |
| Deduction guide | Chooses the class template specialization before initialization of the actual object. A guide is no constructor |
| Policy parameter | Caller selects an orthogonal algorithm, accessor, or layout explicitly |
| Hidden friend and ADL | Associates an unqualified operation with the argument's type. Ordinary lookup and dependent ADL have separate lookup points |
| Customization point object | Protocol fixes candidate selection, constraints, and fallbacks. `ranges::begin` and `ranges::iter_move` use distinct specified rules |
| `extern template` | Suppresses eligible implicit instantiations while an explicit instantiation definition supplies the specialization elsewhere |
| Concept and variable-template template parameters | P2841 extends template-template parameter kinds in C++26. It permits delegation of a template family even when the family itself denotes a concept or variable |
| `if consteval` | Splits execution by manifest constant evaluation and provides an immediate function context in its true arm |
| Immediate escalation | A qualifying function specialization can become immediate by using a value from an immediate call that cannot satisfy the ordinary constant-expression requirement |

Alias templates have no partial specialization mechanism. Put decomposition in the class or variable template that owns the relation. Avoid probing an incomplete type when a concept could acquire a different truth value once its definition is visible, since satisfaction for the same atomic constraint and template arguments must remain consistent. [Partial specialization](https://eel.is/c++draft/temp.spec.partial), [Template specialization](https://eel.is/c++draft/temp.expl.spec), [Constraints](https://eel.is/c++draft/temp.constr), [Deduction guides](https://eel.is/c++draft/temp.deduct.guide), [Immediate functions](https://wg21.link/P2564R3), [Expanded template parameter kinds](https://wg21.link/P2841R7).

A constant template parameter turns a value into specialization identity. Canonicalization belongs before the boundary. For a tiled kernel, `Tile{16, 4}` and `Tile{16, 4}` describe one instantiation independent of caller. Adding a source label or an address to `Tile` can create another instantiation with identical machine behavior. A class-type parameter names a template parameter object. Structural eligibility historically derives from public, nonmutable structural bases and members of a literal class. Equivalence uses the language's memberwise rules, independent of a supplied `operator==`. Captureless closure values can also select policies, and distinct lambda expressions have distinct closure types. [Template parameters](https://eel.is/c++draft/temp.param), [Template argument equivalence](https://eel.is/c++draft/temp.type).

P3861R1 in the revised DIS designates `basic_string_view`, `span`, and qualifying `tuple`, `optional`, and `variant` specializations as structural. The exposition of identity is the API contract. `span` and `basic_string_view` compare pointer and length for specialization identity. Two separately stored equal character arrays can therefore produce two different template arguments. An owned array of characters inside a structural class gives content-based identity without that pointer distinction. Optional references encode referent identity, tuple references compare referents by identity, and variant equivalence includes its index and the active value's equivalence. Designation still leaves constant-expression, pointer-target, and library support requirements in force. [P3861R1 revised DIS wording](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2026/p3861r1.pdf), [Constant template arguments](https://eel.is/c++draft/temp.arg.nontype).

## Algebraic decisions and expression representations

A closed sum makes each phase own its state. A transition computes an instruction before performing an effect. Give the result cases their legal payloads too, so a caller cannot accidentally combine a successful commit with its old cursor. The request identifier is an authority to update a slot even when the payload carries a separate data revision.

```cpp
#include <cstdint>
#include <expected>
#include <variant>

struct RequestId {
    std::uint64_t value;
    bool operator==(const RequestId&) const = default;
};

struct Revision { std::uint64_t value; };
struct Snapshot { Revision revision; };
struct LoadError { int code; };
struct Ready { Revision current; };
struct Pending { Revision current; RequestId request; };
struct Cancel { RequestId request; };

struct Finished {
    RequestId request;
    std::expected<Snapshot, LoadError> outcome;
};

struct Retain {};
struct Restore { Ready next; };
struct Publish { Snapshot snapshot; };
struct Report { Ready next; LoadError error; };

using Phase = std::variant<Ready, Pending>;
using Event = std::variant<Cancel, Finished>;
using Decision = std::variant<Retain, Restore, Publish, Report>;

constexpr auto transition(const Phase& phase, const Event& event) -> Decision {
    struct Decide {
        constexpr auto operator()(Ready, Cancel) const -> Decision { return Retain{}; }
        constexpr auto operator()(Ready, const Finished&) const -> Decision { return Retain{}; }

        constexpr auto operator()(Pending current, Cancel event) const -> Decision {
            return current.request == event.request
                ? Decision{Restore{Ready{current.current}}}
                : Decision{Retain{}};
        }

        constexpr auto operator()(Pending current, const Finished& event) const -> Decision {
            return current.request != event.request
                ? Decision{Retain{}}
                : event.outcome
                    ? Decision{Publish{*event.outcome}}
                    : Decision{Report{Ready{current.current}, event.outcome.error()}};
        }
    };
    return std::visit(Decide{}, phase, event);
}
```

`std::visit` checks every phase × event combination. Explicit overloads expose missing cases when the domain grows, subject to conversions that can make a new alternative invocable. A commit interpreter derives its resulting revision from the published snapshot. Retaining the phase is a distinct result, so ignoring an obsolete completion leaves the in-flight request intact. Associate identifiers with an owner generation or never recycle a number while an old completion can arrive. A variant can become `valueless_by_exception()` when changing to an alternative whose construction throws. Design the domain's permitted operations and alternative moves to fit its failure model. A static protocol can instead expose `Prepared::start() && -> Running` and `Running::finish() &&`, transferring an owned capability at each step. Rvalue qualification still leaves moved-from object semantics to the type. [Variant modifiers and visitation](https://eel.is/c++draft/variant), [Explicit object parameters](https://wg21.link/P0847R7).

A tagless-final encoding makes a rule polymorphic over the representation of its expressions. A native interpreter returns closures that inline into the kernel. A rendering interpreter offers typed diagnostics. A further interpreter can construct a deep embedding for rewrites, serialization, or code generation. The expression algebra enforces operand and result sorts before any interpreter runs.

```cpp
#include <cmath>
#include <format>
#include <string>
#include <string_view>

struct Sample { double previous; double current; };
struct Voltage { double volts; };
struct Predicate { bool matches; };

template<class Sort, class Read>
struct Kernel {
    [[no_unique_address]] Read read;
    auto operator()(const Sample& sample) const -> Sort { return read(sample); }
};

template<class Sort>
struct Text { std::string expression; };

struct Native {
    static auto field(double Sample::*field, std::string_view) {
        auto read = [field](const Sample& row) { return Voltage{row.*field}; };
        return Kernel<Voltage, decltype(read)>{read};
    }

    template<class Left, class Right>
    static auto subtract(Kernel<Voltage, Left> left, Kernel<Voltage, Right> right) {
        auto read = [left, right](const Sample& row) {
            return Voltage{left(row).volts - right(row).volts};
        };
        return Kernel<Voltage, decltype(read)>{read};
    }

    template<class Read>
    static auto exceeds(Kernel<Voltage, Read> input, Voltage limit) {
        auto read = [input, limit](const Sample& row) {
            return Predicate{std::abs(input(row).volts) > limit.volts};
        };
        return Kernel<Predicate, decltype(read)>{read};
    }
};

struct Describe {
    static auto field(double Sample::*, std::string_view name) -> Text<Voltage> {
        return {std::string{name}};
    }

    static auto subtract(Text<Voltage> left, Text<Voltage> right) -> Text<Voltage> {
        return {std::format("({} - {})", left.expression, right.expression)};
    }

    static auto exceeds(Text<Voltage> input, Voltage limit) -> Text<Predicate> {
        return {std::format("abs{} > {} V", input.expression, limit.volts)};
    }
};

template<class Algebra>
auto step_change(Voltage limit) {
    return Algebra::exceeds(
        Algebra::subtract(
            Algebra::field(&Sample::current, "current"),
            Algebra::field(&Sample::previous, "previous")),
        limit);
}
```

`step_change<Native>({0.2})({0.1, 0.4})` produces `Predicate{true}`. `step_change<Describe>({0.2})` produces `abs(current - previous) > 0.2 V`. A predicate cannot feed `subtract` even under text interpretation, and `Native` can compose kernels with unrelated closure types. An expression template can instead keep operation nodes as a nested type and delay evaluation until its destination is known. A transpose assigned into overlapping storage needs a materialization barrier because its earlier writes can clobber later reads. A rewrite that reassociates floating-point operations also needs permission to change rounding, exceptional cases, or signed-zero behavior. [Class and function templates](https://eel.is/c++draft/temp), [Floating-point evaluation](https://eel.is/c++draft/expr.pre), [Eigen aliasing and materialization](https://eigen.tuxfamily.org/dox/group__TopicAliasing.html).

## Traversal, cardinality, and failure

View composition chooses when work executes and what references mean. `transform(decode) | filter(accepted)` can call `decode` during search, then call it again on dereference. `views::cache_latest` addresses repeated dereference by storing the current result and providing single-pass traversal. Iterator copying, advancing, and sharing then obey the caching view's rules. A view can model `borrowed_range` while borrowing elements from an unrelated owner that later dies. A filter iterator can depend on the parent view's predicate even when the base range's iterator is borrowed. [Range adaptors](https://eel.is/c++draft/range.adaptors), [Cache latest](https://wg21.link/P3138R5), [Borrowed ranges](https://eel.is/c++draft/range.range), [Dangling result](https://eel.is/c++draft/range.dangling).

| Expression | Evaluation or representation law |
|---|---|
| `ranges::min_element(records, {}, &Reading::volts)` | Projection participates in comparison while the result still identifies the source record |
| `views::zip`, `views::zip_transform` | Terminate at the shortest input. Equality of lengths is a separate domain invariant |
| `views::adjacent<N>`, `views::pairwise` | Expose overlapping positions. A crossing operation owns whether its result denotes a sample or interpolation |
| `views::chunk_by` | Groups consecutive runs using adjacent pairs. Global grouping needs an ordering guarantee or a keyed reduction |
| `views::concat(v1, v2)` | Joins heterogeneous ranges subject to a common-reference contract and category constraints |
| `views::as_input` | Makes a range single-pass at an adaptor boundary. Earlier C++26 drafts used `to_input` |
| `ranges::fold_left`, `fold_left_with_iter` | Preserve left-to-right accumulation. The second also returns the final iterator or its dangling substitute |
| `inclusive_scan`, `exclusive_scan` | Materialize prefix aggregates with inclusive or exclusive boundaries and specified regrouping freedom |
| `transform_reduce` | Permits regrouping and permutation under its generalized-sum law. The operation must support combinations of partial values and transformed elements |
| `ranges::to<Container>` | Materialization gives reusable owned elements when the destination element type owns them |

A weighted mean has the merge state `{weighted_sum, total_weight}` and identity `{0, 0}` under componentwise addition. Divide only when eliminating the aggregate to a result. Taking a mean of partition means gives incorrect weights. Even the mathematically associative combine can vary under IEEE floating-point regrouping. A deterministic merge tree and a compensated accumulator address different numerical requirements. For sparse or unbounded data, choose between runs, indexed accumulation, hash grouping, ordered maps, and sort-plus-reduce based on the input ordering, retained state, and output ordering. [Numeric operations and regrouping](https://eel.is/c++draft/numeric.ops), [Range fold](https://eel.is/c++draft/alg.fold), [C++26 concat](https://wg21.link/P2542R8), [Rename to as_input](https://wg21.link/P3828R1).

`decode(bytes).and_then(normalize).transform(render)` sequences `expected` results without nesting. `and_then` requires a compatible error type and `transform_error` changes the error representation. `or_else` can recover or change the error channel while preserving the value type. Receiver categories govern the forwarding of held values and errors. `value_or(build_default())` evaluates its argument regardless of presence. `optional::or_else` defers a fallback returning an optional. A fold with an `expected` accumulator can suppress subsequent business operations after an error while still advancing the source. A terminating driver, search, or push consumer must own short-circuiting of the traversal itself. [Expected monadic operations](https://eel.is/c++draft/expected.object.monadic), [Optional monadic operations](https://eel.is/c++draft/optional.monadic).

```cpp
#include <functional>
#include <ranges>
#include <utility>

enum class Demand { more, stop };

auto filter_map(auto decode, auto sink) {
    return [decode = std::move(decode), sink = std::move(sink)]
        (auto&& raw) mutable -> Demand {
        auto value = std::invoke(decode, std::forward<decltype(raw)>(raw));
        return value ? std::invoke(sink, *std::move(value)) : Demand::more;
    };
}

template<std::ranges::input_range Source, class Sink>
auto consume(Source&& source, Sink&& sink) -> Demand {
    for (auto&& value : source) {
        if (std::invoke(sink, std::forward<decltype(value)>(value)) == Demand::stop) {
            return Demand::stop;
        }
    }
    return Demand::more;
}
```

The consumer adapter changes emitted values and keeps evaluation to one decode per delivered source value. The driver advances, dereferences, and stops once the sink has enough. Returning `Demand::stop` prevents acquisition of the following element. Giving the adapter an `expected` decoder without changing its contract would silently discard failures, so make the error an emitted alternative or make it a terminal outcome when failure carries information. A decoder producing references must honor the source's next-increment invalidation. [Input range requirements](https://eel.is/c++draft/range.refinements), [Range-based for](https://eel.is/c++draft/stmt.ranged).

## Views, layout mappings, and lane evaluation

`std::mdspan<Element, Extents, Layout, Accessor>` separates logical shape, mapping of indices to offsets, and access through a data handle. `layout_right` makes the rightmost index contiguous and `layout_left` makes the leftmost contiguous. With indices `[frame, channel]`, those choices express interleaved and planar storage without changing the coordinates. `layout_stride` permits explicitly strided unique mappings. Padded layouts can preserve a known unit-stride dimension and a known or dynamic spacing between rows. `required_span_size()` reports the mapping's offset-domain extent. `is_unique()` speaks to collision within the mapping, `is_exhaustive()` to holes, and `is_strided()` to constant stride in each dimension. Disjointness between views is a separate storage guarantee. [Multidimensional span and mapping requirements](https://eel.is/c++draft/mdspan), [Padded layouts](https://wg21.link/P2642R6), [Aligned accessor](https://wg21.link/P2897R7).

```cpp
#include <cstddef>
#include <functional>
#include <mdspan>
#include <ranges>
#include <variant>

using FrameShape = std::dextents<std::size_t, 2>;
using Frames = std::variant<
    std::mdspan<const float, FrameShape, std::layout_right>,
    std::mdspan<const float, FrameShape, std::layout_left>>;

auto channel_energy(const Frames& frames, std::size_t channel) -> double {
    return std::visit([channel](auto source) {
        const auto lane = std::submdspan(source, std::full_extent, channel);
        return std::ranges::fold_left(
            std::views::iota(std::size_t{0}, lane.extent(0))
                | std::views::transform([lane](std::size_t index) {
                      const double value = lane[index];
                      return value * value;
                  }),
            0.0, std::plus<>{});
    }, frames);
}
```

The layout dispatch runs once. The indexed `submdspan` reduces rank, rebases the data handle through the accessor's offset policy, and derives the slice mapping under its preservation rules. A planar lane can keep unit-stride access, while an interleaved lane traverses a stride tied to channel count. Shaping external bytes and establishing storage size, alignment, channel bounds, and lifetime belong where the view is admitted. The example assumes a valid source and channel. The reduction preserves its numerical accumulation order. A layout-specific vector path needs permission to change that order and must respect the load function's contiguity and alignment constraints. [Submdspan semantics](https://eel.is/c++draft/mdspan.sub), [Range folds](https://eel.is/c++draft/alg.fold).

`std::constant_wrapper` lets slice values carry compile-time evidence through ordinary function arguments. With current C++26 naming, `std::range_slice{std::cw<0zu>, std::cw<4zu>}` describes the first four indices and preserves a static result extent. The analogous slice with runtime bounds produces a dynamic result extent even when the runtime values happen to be zero and four. `std::extent_slice` takes offset, number of retained positions, and stride. `std::range_slice` instead takes a half-open interval and optional stride. Their canonicalization derives the output mapping and can retain contiguous or padded layout properties. [Constant wrapper](https://eel.is/c++draft/const.wrap.class), [Submdspan slicing and extent deduction](https://eel.is/c++draft/mdspan.sub).

`std::simd::vec<T, N>` and its mask type express static lane widths, elementwise computation, and masked selection. Native width can vary with the target and chosen ABI. Keep target-specific types behind source or binary boundaries that can consistently select the target. Tail handling needs a partial load/store, a valid masked operation, or a scalar remainder. An aligned load's flag is a precondition on the address. A gather over interleaved data can erase the expected throughput gain through memory traffic. `std::linalg` expresses BLAS-style operations through multidimensional views and execution-policy customization. A transposed mapping, a packed matrix, and a lazy element expression have different traffic and aliasing behavior. [SIMD synopsis and load/store](https://eel.is/c++draft/simd.syn), [Linear algebra](https://wg21.link/P1673R13), [GCC 16.2 implementation series](https://gcc.gnu.org/gcc-16/changes.html).

## Object lifetime, ownership, and storage reuse

Storage, object lifetime, and identity are independent facts about a reusable slot. A live object can occupy the same address that a stale handle once addressed. Generation counters distinguish logical incarnations when storage is reused. Destruction of an object ends lifetime before its address is recycled. A replacement of the same type can be addressed through existing pointers only when the transparent-replacement conditions apply. Subobject cases and potentially overlapping storage require special attention. [Object lifetime](https://eel.is/c++draft/basic.life), [Object creation and representation](https://eel.is/c++draft/basic.memobj).

| Operation | Required guarantee |
|---|---|
| `construct_at` and `destroy_at` | Start and end typed lifetime in supplied storage under the respective construction and destruction rules |
| Placement new | Selects allocation and constructs at the returned address. Capacity and alignment for ordinary placement remain caller obligations |
| Implicit object creation | Specified operations can implicitly create implicit-lifetime objects. Non-implicit-lifetime subobjects still need construction |
| `start_lifetime_as<T>` and `start_lifetime_as_array<T>` | Begin lifetime over appropriately aligned allocated storage under C++23 rules for eligible types. Representation and object-size constraints remain |
| `std::launder` | Returns a usable pointer to an existing object of the required type when reachability holds |
| `std::bit_cast<T>` and `std::as_bytes` | Distinguish conversion of value representation from access to representation bytes. Neither performs byte-order conversion, format parsing, or portable ABI serialization |
| Pointer-interconvertibility | Permits certain address-preserving pointer reinterpretations among objects and subobjects under specific structural conditions |
| `[[no_unique_address]]` | Marks a potentially overlapping member. Empty-member placement and reuse of tail padding can affect ABI |
| `std::assume_aligned<N>` | Supplies optimizer information for a returned pointer after its alignment is established |
| `std::is_sufficiently_aligned<N>` | C++26 addresses a dynamic alignment question before selecting an over-aligned access path |
| `std::allocation_result`, `allocate_at_least` | Report actual capacity granted with an allocation. Growth policy can consume that extra capacity |
| `std::uses_allocator_construction_args` | Derives allocator-aware constructors and propagates through eligible pairs |
| `std::out_ptr`, `std::inout_ptr` | Give a C API a pointer slot and publish the resulting ownership on adapter destruction. Transfer and freeing of the old pointer follow that API's contract |
| `std::start_lifetime(T&)` and `std::is_within_lifetime` | C++26 starts lifetime for an eligible implicit-lifetime aggregate without initializing its values and provides an immediate query under constant-evaluation rules |
| `std::atomic_ref` | Atomic access to an extant adequately aligned object under access exclusivity and lifetime rules |

A protocol decoder must establish alignment, an appropriate lifetime and valid representations before presenting typed storage. Cross-endian or independently versioned records need dedicated decoding even when native and external sizes happen to match. `std::byteswap` reverses bytes of an eligible integer and `std::endian` exposes the native byte order. `std::bit_ceil` has a representability precondition and `std::has_single_bit` expresses power-of-two membership. Trivial copyability gives particular byte-copy guarantees. C++26 dropped the previously adopted trivial-relocation proposal, so move-plus-destroy and bytewise relocation still need their respective contracts. Clang's `__builtin_trivially_relocate` has an implementation-specific contract and can precede a future standard library facility. [Explicit lifetime management](https://eel.is/c++draft/obj.lifetime), [Bit manipulation](https://eel.is/c++draft/bit), [Clang relocation builtin](https://clang.llvm.org/docs/LanguageExtensions.html#builtin-trivially-relocate), [Trivial relocation removal](https://wg21.link/P3920R0), [Trivial relocation design questions](https://wg21.link/P4197R0).

Allocation policy travels independently from value or identity semantics. `pmr::polymorphic_allocator` dispatches through a resource that must outlive its users' allocations. `monotonic_buffer_resource::release()` invalidates its storage even when owners remain alive, and element destructors belong to the containing objects. Move assignment of an allocator-aware container can require elementwise moves when allocators differ and propagation forbids transferring the old storage. A `unique_ptr` owns pointer disposal, `indirect<T>` owns a deep-copyable value, and `polymorphic<T>` also preserves a copyable dynamic concrete model. `inplace_vector<T,N>` directly owns bounded storage with variable size. `hive<T>` uses blocks and reuses erased slots with distinct reference, iterator, and ordering guarantees. [Allocator requirements](https://eel.is/c++draft/allocator.requirements), [Memory resources](https://eel.is/c++draft/mem.res), [Value-like ownership](https://wg21.link/P3019R14), [Inplace vector](https://eel.is/c++draft/inplace.vector), [Hive](https://eel.is/c++draft/hive).

An owning accessor can permit borrowing on `const &` and delete a `const &&` overload. Helpers accepting `const&` can still pass a temporary indirectly, and a successful call cannot preserve iterators across mutation. A view's referent owner, the range or accessor object, and the invalidating operation are separate sources of obligations. A throwing close or commit needs a caller-visible operation while a destructor performs the unfinished-resource cleanup it can guarantee. The rule of zero works where member types naturally express deep copy, shared identity, transfer, or immobility. A custom destructor can suppress an implicit move. [Special member functions](https://eel.is/c++draft/special), [Object lifetime](https://eel.is/c++draft/basic.life), [Smart pointers](https://eel.is/c++draft/util.smartptr), [Clang lifetime analysis](https://clang.llvm.org/docs/LifetimeSafety.html).

## Declaration-driven code and constant evaluation

A typed member descriptor keeps a stable external name independent of source rename and lets each member retain its own type. `std::apply` unpacks a heterogeneous tuple of descriptors. A comma fold over void expressions sequences visits and ensures built-in comma semantics. A named pointer-to-member is compiler-checked and `std::invoke` uses the actual object type. A reflection-based exporter can derive the names when declaration spelling really is the external contract. Generated tables are warranted for runtime indexing or indirect dispatch. Direct expansion can keep the call and type visible to the optimizer. [Tuple application](https://eel.is/c++draft/tuple.apply), [Fold expressions](https://eel.is/c++draft/expr.prim.fold), [Invocation](https://eel.is/c++draft/func.invoke).

```cpp
#include <cstddef>
#include <functional>
#include <utility>

template<class Record, class Emit>
constexpr void emit_fields(Record& record, Emit&& emit) {
    auto& [...fields] = record;
    (static_cast<void>(std::invoke(emit, fields)), ...);
}

template<std::size_t Index, class... Item>
constexpr decltype(auto) forward_field(Item&&... item) {
    return std::forward<Item...[Index]>(item...[Index]);
}
```

A structured-binding pack decomposes what the tuple protocol, aggregate-like member binding, or arrays expose. Bit-fields resist binding to ordinary references. Pack indexing selects one type or expression at a constant index. It preserves the selected object category when forwarding and can expose a temporary lifetime to the caller. In a structured-binding condition, `if (auto [position, accepted] = result)` tests the hidden decomposition object's contextual bool conversion. That distinction permits a type to decompose into arbitrary fields while owning the decision independently. [Structured-binding packs](https://wg21.link/P1061R10), [Pack indexing](https://wg21.link/P2662R3), [Structured binding as a condition](https://wg21.link/P0963R3).

```cpp
#include <meta>

template<class Record, class Emit>
void export_members(const Record& record, Emit&& emit) {
    constexpr auto members = std::define_static_array(
        std::meta::nonstatic_data_members_of(
            ^^Record, std::meta::access_context::current()));
    template for (constexpr auto member : members) {
        emit(std::meta::identifier_of(member), record.[:member:]);
    }
}
```

Reflection queries consume `std::meta::info` values at compile time. The access context determines what the query sees. Moving a query into a friend or member changes which fields are included. `std::define_static_array` promotes eligible compile-time results to static storage so the expansion can hold a constant span after the query's transient allocation is released. Every instantiated body sees one constant declaration identity. An enumerating expansion can instead take heterogeneous braced expressions, and a destructuring expansion accepts a tuple-like source. An iterating expansion over reflected elements requires its constant source and implementation support. [Reflection](https://wg21.link/P2996R13), [Expansion statements](https://wg21.link/P1306R5), [Static storage promotion](https://wg21.link/P3491R3).

| Facility | Representation decision |
|---|---|
| `^^entity` and `[:reflection:]` | Reflects what language lookup names. A splice injects use of that entity into the surrounding grammatical context |
| `std::meta::substitute` | Produces the reflection of a template specialization from reflected arguments |
| `std::meta::extract<T>` | Obtains a reflected value under the requested type's extraction rules |
| `std::meta::define_aggregate` and `data_member_spec` | Complete a generated class from member descriptions. Member specifications can express eligible layout choices |
| Annotation reflection | Associates semantic metadata with declarations, such as a stable external field ID or omission policy |
| Base subobject splicing | Selects a reflected base subobject even where lookup or conversion alone cannot identify the intended subobject |
| Parameter reflection | Exposes declarations in a function parameter list, independent of runtime argument values |
| Selectively transparent using-declarator | P4466R2 permits reflection through selected namespace using-declarators. Inline and unnamed nesting can be transparent under the paper's namespace and attachment rules |

P4466R2 addresses namespace re-export patterns used to build `import std;`, including implementations that present `std::basic_string` through a using-declarator. Importing a member into a derived class or a name from an unrelated ordinary namespace remains a different case. P3861R1's structural library types simplify composing constant metadata, but a reflected name's pointer identity and text identity remain distinct. A versioned external format can derive typed access through a splice and obtain its stable wire ID from an annotation. Large heterogeneous schemas can yield substantial compile-time work even when they emit compact runtime code. [Selective transparency](https://wg21.link/P4466R2), [Structural library types](https://wg21.link/P3861R1), [Annotation reflection](https://wg21.link/P3394R4), [Base splicing](https://wg21.link/P3293R3), [Parameter reflection](https://wg21.link/P3096R12).

C++26 expands the evaluator's vocabulary with constexpr placement new, constrained casts from `void*`, exception handling during constant evaluation when the exception is handled within the evaluation, and more constexpr container and algorithm operations. Transient allocation can support sorting a schema and deduplicating metadata. Its storage still must satisfy the constant-expression lifetime rules. A generated `static_assert` message is a constant expression with the specified `size()` and `data()` operations. `#embed` supplies file bytes as preprocessing tokens and supports standard parameters such as `limit`, `prefix`, `suffix`, and `if_empty`. The C++29 working draft adds `offset`. Embedded resource dependencies belong in the build graph, and byte-format semantics still govern interpretation of the resource. [Constant expression rules](https://eel.is/c++draft/expr.const), [Constexpr placement new](https://wg21.link/P2747R2), [Constexpr exceptions](https://wg21.link/P3068R6), [User-generated static assertions](https://wg21.link/P2741R3), [Resource inclusion](https://wg21.link/P1967R14), [Embed offset](https://wg21.link/P3540R3).

## Coroutines, sender expressions, and completion ownership

A coroutine's return type selects a promise via `std::coroutine_traits`. `co_await` can first route the expression through `promise.await_transform` and then select `operator co_await`. Its awaiter separates readiness, suspension, and resumption. `await_suspend` can return `void`, `bool`, or a coroutine handle to express different transfer behavior. Suspension precedes that call, so publishing a handle can permit another thread to resume and destroy the frame before `await_suspend` finishes. Ownership must allow that race at the point of publication. `initial_suspend` and `final_suspend` define the coroutine's entry and completion boundaries. Frame allocation can be elided under the stated conditions. [Coroutine definitions](https://eel.is/c++draft/dcl.fct.def.coroutine), [Await expressions](https://eel.is/c++draft/expr.await).

```cpp
#include <generator>
#include <ranges>
#include <vector>

struct Node {
    std::vector<Node> children;
    double peak;
};

auto terminal_nodes(const Node& node) -> std::generator<const Node&> {
    if (node.children.empty()) {
        co_yield node;
    } else {
        for (const Node& child : node.children) {
            co_yield std::ranges::elements_of(terminal_nodes(child));
        }
    }
}

auto terminal_nodes(const Node&&) -> std::generator<const Node&> = delete;
```

Nested `elements_of` delegates to a child generator and flattens its yielded references. The tree must outlive iteration and stay structurally stable across suspension. Deleting the direct temporary overload helps at the API boundary, and a helper still needs to carry the same dependence. A graph version needs a cycle policy, and deep recursion can retain a frame chain. An immediately invoked capturing coroutine lambda can have its closure die as the call expression completes. Ownership by value in coroutine parameters puts the owning objects in the frame. Copying a span, reference parameter, or implicit object pointer still leaves a borrow. `std::generator` is a C++23 library feature shipped by libstdc++ beginning with GCC 14. libc++ continues to track P2502 as incomplete. [Recursive generator](https://eel.is/c++draft/coro.generator), [GCC 14 release changes](https://gcc.gnu.org/gcc-14/changes.html), [libc++ C++23 status](https://libcxx.llvm.org/Status/Cxx23.html).

A sender describes permitted completion signatures in an environment. `connect` binds it to a receiver to construct operation state, and `start` starts that state. Some senders can complete synchronously from `start`, so an ownership protocol that initializes callbacks or publishes state afterward can race even on one thread. `then` transforms a value completion and can translate a thrown invocation into error completion. `let_value` derives a child sender from incoming values, connects it, and starts it. The values passed to the continuation are available through its operation-state lifetime under the algorithm's rules. `starts_on` changes where work starts and `continues_on` transfers completion. `when_all` coordinates multiple child operations and stop propagation. [Senders and receivers](https://eel.is/c++draft/exec), [Then](https://eel.is/c++draft/exec.then), [Let adaptors](https://eel.is/c++draft/exec.let).

```cpp
#include <execution>
#include <utility>

template<class Source, class Decode, class Upload, class Destination>
auto decode_and_upload(Source&& source, Decode decode, Upload upload,
                       Destination delivery) {
    return std::forward<Source>(source)
        | std::execution::then(std::move(decode))
        | std::execution::let_value(std::move(upload))
        | std::execution::continues_on(std::move(delivery));
}
```

The source defines the read operation. `decode` returns the data for a new upload sender. `upload` accepts the decoded lvalue held in operation state and returns that child sender. If the decoder returns `expected<Decoded, Error>`, the expected object is delivered through `set_value` unless another step explicitly routes its failure. A stopped completion expresses a distinct terminal outcome, with request handling governed by the particular scheduler or operation. A cancellation racing with publication needs an ownership or linearization decision about whether a result is installed. `jthread` destruction can request stop and join, which can deadlock when the joining thread supplies progress that the worker needs. [Completion signatures and stop](https://eel.is/c++draft/exec), [Joining threads](https://eel.is/c++draft/thread.jthread.class), [Stop tokens](https://eel.is/c++draft/thread.stoptoken).

P4453R1 gives `execution::task` a way to obtain a separately supplied scheduler allocator through `get_scheduler_allocator(env)`, with fallback to the environment's `get_allocator` query. When the environment already supplies the correct scheduler type, the task directly initializes it from that object. Erasing a scheduler, allocating a coroutine frame, and allocating a scheduler backend's internal state remain distinct allocation sites. The frame allocation protocol uses the coroutine's allocator argument convention. Backend storage and its replacement interface have their own contract. The `std::execution` example uses revised draft names. NVIDIA stdexec offers an independent implementation with its own revision and namespace, while libc++ tracks the standard sender framework as incomplete. [Task allocator revision](https://wg21.link/P4453R1), [Parallel scheduler replacement](https://wg21.link/P2079R10), [NVIDIA stdexec](https://github.com/NVIDIA/stdexec), [libc++ C++26 status](https://libcxx.llvm.org/Status/Cxx26.html).

Acquire/release publication and memory reclamation answer different questions. An acquire load observing a release publication gets the required happens-before relationship for preceding initialization. Shared ownership can keep a snapshot alive, while separately mutable pointees still need synchronization. Hazard pointers couple a reader's candidate observation to a protection record so unlinking and destruction can proceed separately. Read-copy update delays reclamation across a grace period for preexisting readers. A caller that needs a resource retired with its container needs an explicit reclamation boundary, such as the C++29 hazard-pointer cohort. [Atomic ordering](https://eel.is/c++draft/atomics.order), [Safe reclamation](https://eel.is/c++draft/saferecl), [Synchronous hazard-pointer reclamation](https://wg21.link/P3427R9).

## Modules and ABI boundaries

A module interface exports declarations. Named module attachment affects reachability and linkage. `module;` starts a global module fragment for textual dependencies and macro configuration. `export import` re-exports an interface. Interface and implementation partitions belong to the same named module and have distinct visibility rules. A private module fragment requires a primary interface that is the only unit of that module. Header units retain specified macro import behavior and differ from named modules. Clang module maps specify the separate Clang modules extension. [Standard module grammar and linkage](https://eel.is/c++draft/module), [Clang standard modules](https://clang.llvm.org/docs/StandardCPlusPlusModules.html), [Clang module maps](https://clang.llvm.org/docs/Modules.html).

A BMI or PCM is compiler-specific input to a dependent compilation. The compiled module interface and object code can be separately emitted artifacts. Dependency scanning determines producer order from imports, allowing changes to the interface set to propagate through module build edges. `import std;` adds a standard-library module unit, whose tooling support depends on the compiler, library distribution, and build system. A rebuilt interface can preserve source compatibility while exposing changed machine layout or mangling to binary clients. Module attachment, export, ELF or Mach-O symbol visibility, mangling, and versioned binary compatibility have their own contracts. Inline namespaces or ABI tags can distinguish names. Pimpl can hide size and alignment of the implementation, while the public vtable shape, exception policy, allocator expectations, and lifetime protocol still matter. [CMake module dependency scanning](https://cmake.org/cmake/help/latest/manual/cmake-cxxmodules.7.html), [Itanium C++ ABI](https://itanium-cxx-abi.github.io/cxx-abi/abi.html), [libc++ ABI guarantees](https://libcxx.llvm.org/ABIGuarantees.html).

For a stable plugin boundary, a C-linkage entry function can return a sized, versioned record of function pointers and an opaque context with its own disposer. A producer can extend the record after the agreed prefix. Each side respects the negotiated layout and lifetime, and releases native allocations through the side that created them. `extern "C"` supplies language linkage. A signature using that linkage can still use C++ types. Portable data layout, exception behavior, and allocation strategy are separate ABI decisions. [Language linkage](https://eel.is/c++draft/dcl.link), [Itanium ABI data layout](https://itanium-cxx-abi.github.io/cxx-abi/abi.html#layout).

## Attributes, diagnostics, and optimizer contracts

| Declaration or flag | Effect |
|---|---|
| `[[nodiscard("reason")]]` | Requests a diagnostic on eligible discarded results, including designated types returned by value |
| `[[assume(condition)]]` | Permits optimizer reasoning from a stated condition. The operand is unevaluated, and reaching a false assumption has undefined behavior |
| `[[likely]]`, `[[unlikely]]` | Provide relative likelihood information on statements and labels. CFG and profile treatment remain implementation choices |
| `[[indeterminate]]` | C++26 makes the initial bytes of applicable automatic storage indeterminate instead of erroneous. A read still follows the corresponding uninitialized-value rules |
| `[[clang::lifetimebound]]` | Records a result or constructed object's lifetime dependence on a parameter or receiver for diagnostic use |
| `[[clang::lifetime_capture_by(...)]]`, `[[clang::noescape]]` | Communicate retention by an identified recipient or promise a pointer argument does not escape |
| `-Wlifetime-safety-permissive` | Enables the high-confidence subset of Clang's intra-procedural analysis. Experimental invalidation and destructor-use diagnostics have separate flags |
| `[[clang::nonblocking]]`, `[[clang::nonallocating]]` | Qualify function effect assertions for analysis under `-Wfunction-effects`. Indirect calls need a function type carrying sufficient evidence |
| `capability`, `scoped_lockable`, `requires_capability`, `guarded_by` | Clang models acquisition, release, guarding, and required dynamic capabilities under `-Wthread-safety` |
| `[[clang::trivial_abi]]` | Allows alternative calling convention and destructor responsibilities for eligible records, changing the ABI boundary |
| `[[clang::matrix_type(R, C)]]`, `-fenable-matrix` | Clang's fixed-shape matrix type and the flag for its native language extension |
| `__has_extension(cxx_type_aware_allocators)` | Clang exposes support for P2719-style type-aware allocation, with `std::type_identity<T>` leading the size and alignment arguments. Constrained allocation and matching deallocation participate in overload selection |
| `-Rpass=loop-vectorize`, `-Rpass-missed=loop-vectorize`, `-Rpass-analysis=loop-vectorize` | Clang reports vectorizer decisions, candidate failures, and explanatory observations |
| `-ffp-contract=…`, `-ffast-math` | Control floating contraction and broader algebraic permissions. Fused and reassociated arithmetic can change value and exception semantics |

Lifetime annotations describe dependencies while an owner and invalidation protocol enforce them. An annotated borrowed accessor can still outlive a temporary through an unmodeled call chain. An effect annotation carries its force across an indirect call only when the type and frontend preserve the effect. A nonallocating invocation can still be reached through an allocating wrapper, and destruction of captures can perform separate work. [Standard attributes](https://eel.is/c++draft/dcl.attr), [Clang attributes](https://clang.llvm.org/docs/AttributeReference.html), [Lifetime safety](https://clang.llvm.org/docs/LifetimeSafety.html), [Function effect analysis](https://clang.llvm.org/docs/FunctionEffectAnalysis.html), [Thread safety annotations](https://clang.llvm.org/docs/ThreadSafetyAnalysis.html), [Clang matrix types](https://clang.llvm.org/docs/MatrixTypes.html), [Clang type-aware allocation](https://clang.llvm.org/docs/CXXTypeAwareAllocators.html), [Clang optimization and floating options](https://clang.llvm.org/docs/UsersManual.html).

Trunk Clang documents `__builtin_sort_pack` and `__builtin_dedup_pack` for synthesizing canonical type sets in templates. The deduplicator preserves first occurrence, while sorting uses Clang's `__builtin_type_order`. Use the resulting pack where its implementation supports expansion, such as a template argument list or base specifiers. A type set can normalize a purely internal cache key. Reindexing variant alternatives or a serialized discriminant changes an externally observable identity, and compiler ordering is an unsuitable persistence format. `__builtin_structured_binding_size(T)` finds the decomposition arity in substitution contexts. A tuple-like type can report its arity through `tuple_size` while still failing the actual `tuple_element` or `get` protocol. [Clang builtin type aliases and trait primitives](https://clang.llvm.org/docs/LanguageExtensions.html#builtin-type-aliases), [Clang trunk release notes](https://clang.llvm.org/docs/ReleaseNotes.html).

## Revised C++26 Draft International Standard

On 19 December 2026, ISO/IEC 14882:2024 is the published C++23 edition. The first C++26 Draft International Standard ballot failed in October. WG21's Búzios motions revised the draft, and N5067 called a virtual plenary for 18 December to finalize it. N5071 records changes in DIS Version 2 and distinguishes motions made only to N5070, the C++29 working draft. The revised DIS raises `__cplusplus` from `202603L` to `202611L`. Individual toolchains can still expose an earlier reporting value or individual components from a later working draft. [WG21 report on the ballot](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2026/n5069.pdf), [Virtual plenary notice](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2026/n5067.pdf), [N5071 editor's report](https://open-std.org/JTC1/SC22/WG21/docs/papers/2026/n5071.html).

| Change in DIS Version 2 | Practical consequence |
|---|---|
| P4451R2 always-enforced label | `pre<std::contracts::controls::enforced>(condition)`, `post<std::contracts::controls::enforced>(result : condition)`, and `contract_assert<std::contracts::controls::enforced>(condition);` use an ordinary-lookup, nondependent control specifier |
| P4453R1 scheduler allocation | `get_scheduler_allocator` gives type-erased scheduler construction an environment-specific allocator path separate from coroutine-frame allocation |
| P3861R1 standard structural types | Templates can use certain standard views and vocabulary values as constant template arguments, with specialized equivalence rules |
| P4466R2 transparent using-declarators | Reflection follows certain namespace re-exports, including intended standard-library module patterns |
| P4488R0 issues 3241 and 3242 | Revises static-storage side-effect wording and states the exact-overlap and same-type requirements for reading an overlapping object in an assignment. [Core issue resolutions](https://wg21.link/P4488R0) |

Contracts distinguish ignore, observe, enforce, and quick-enforce semantics. Observe can continue after handler return. Enforce terminates after the handler returns. Quick-enforce terminates without invoking it. The always-enforced control limits evaluation to terminating semantics, subject to the specified exception for notional constant-initializability evaluation. It needs the declaration from `<contracts>` or `import std;`. Broader source-level assertion controls remain proposed in P3400, while P3097R3 virtual-function contracts entered the C++29 working draft. The editor assigned `__cpp_contracts` values `202502L` for the baseline, `202611L` for the revised DIS, and `202612L` for virtual contracts. GCC 16's `-fcontracts` and `-fcontract-evaluation-semantic=` support a baseline implementation, and GCC 17 development tracks the enforced label. Clang's status lists both contract papers unimplemented. [Contract assertions](https://wg21.link/P2900R14), [Enforced control](https://wg21.link/P4451R2), [Proposed generalized controls](https://wg21.link/P3400R5), [Virtual contracts](https://wg21.link/P3097R3), [GCC 16.2 dialect options](https://gcc.gnu.org/onlinedocs/gcc-16.2.0/gcc/C_002b_002b-Dialect-Options.html), [GCC status](https://gcc.gnu.org/projects/cxx-status.html), [Clang status](https://clang.llvm.org/cxx_status.html).

## C++29 working-draft features and active proposals

| Adopted motion | Design and availability |
|---|---|
| `outer: for (…)` with `break outer;` or `continue outer;` | Selects an enclosing statement and can transfer from a nested expansion to an outer loop. GCC 17 reports support. Clang 24 reports partial support with limits on duplicate labels in a function and labels in expansion statements. [P3568R4](https://wg21.link/P3568R4) |
| Deduced return types for defaulted operators | `decltype(auto) operator=(const Value&) = default;` deduces `Value&`. `auto` can deduce the result of defaulted equality, and synthesized assignment retains its required return contract. GCC and Clang list the paper unimplemented. [P2952R5](https://wg21.link/P2952R5) |
| `0o…` and `0O…` octal prefix | Explicit octal spelling joins the existing leading-zero form. GCC 17 tracks `__cpp_0o_octals >= 202611L`. Clang 24 lists no support. [P0085R5](https://wg21.link/P0085R5) |
| `std::ranges::any_view` | C++29 chooses the erased range's traversal category, copyability, sizing, borrowability, reference, rvalue reference, and difference type at its public boundary. A caller asking for random access cannot supply an input-only source. libc++ tracks it as open. [P3411R7](https://wg21.link/P3411R7) |
| `views::slice` | Half-open slicing expressed through `drop` and `take` with the applicable specialization paths and clamping behavior. libc++ tracks it as open. [P3216R6](https://wg21.link/P3216R6) |
| `optional::get_ptr` | Returns the address of a held value or bound referent, or null for absence. For owning optional, the pointer follows the contained object's lifetime. libc++ 24 development records completion. [P4189R0](https://wg21.link/P4189R0) |
| Hazard pointer cohorts | `retire_to_cohort` associates retirement with a reclamation boundary. The cohort destructor waits through its specified reclamation protocol, so a deleter can depend on a resource that outlives the cohort. libc++ tracks it as open. [P3427R9](https://wg21.link/P3427R9) |
| `transform_sender` wording for `let_*` | Simplifies how sender constructors expose children for destructuring while controlling operation-state ownership. P4354R0 removes the need for the interim dummy-tag transformation strategy. libc++ tracks it as open. [P4354R0](https://wg21.link/P4354R0) |
| `std::clmul` and widening carry-less product | The scalar operation computes the low part of the polynomial product over binary coefficients. The widening operation exposes both parts. Useful for binary prefix parity and bit interleaving. libc++ 24 tracks scalar work as implemented and SIMD overloads as incomplete. [P3642R8](https://wg21.link/P3642R8) |

Earlier Brno motions add other useful forms. Template-name pack indexing selects a template from a pack before supplying its arguments. Clang 24 partially implements P3670R4 with mangling still incomplete and GCC lists it unimplemented. A compound requirement `{ invoke() } noexcept(RequireNoThrow) -> std::same_as<Result>;` permits a potentially-throwing expression when the boolean is false. GCC 17 implements P3822R2 and upstream Clang lists it unimplemented. P4101R1 reworks the immediate boundary around consteval-only **values**, allowing objects with a reflection-capable type when their actual held values meet the rules. This can make a generic constexpr function using an immediate dispatch table escalate appropriately. GCC 17 implements that defect-report change and Clang lists it as open. [Template-name indexing](https://wg21.link/P3670R4), [Conditional compound requirements](https://wg21.link/P3822R2), [Consteval-only values](https://wg21.link/P4101R1), [GCC C++29 status](https://gcc.gnu.org/projects/cxx-status.html#cxx29), [Clang C++2d status](https://clang.llvm.org/cxx_status.html#cxx2d).

Brno also adopted designated initialization of bases, defaulted postfix increment and decrement, revised defaulted assignment restrictions, and the coroutine change allowing a promise to declare both `return_value` and `return_void` when the relevant coroutine form uses the appropriate operation. GCC 17 and Clang 24 distribute these changes differently. Pointer provenance, invalid pointer operations, and pointer values after lifetime end received separate defect-report motions. A portable layout abstraction depends on which conversions preserve a usable pointer and which operations may inspect its value after the pointed-to object's lifetime ends. [Designated bases](https://wg21.link/P2287R6), [Defaulted postfix](https://wg21.link/P3668R4), [Defaulted assignment](https://wg21.link/P2953R5), [Promise return operations](https://wg21.link/P3950R1), [Provenance](https://wg21.link/P2434R5), [Invalid pointer operations](https://wg21.link/P3347R6), [Lifetime-end pointers](https://wg21.link/P2414R12).

Pattern matching with `match` and `case` in P2688R6 remains proposed. Its guarded decomposition can address dispatch that presently lives in visitors, overloads, and explicit projections. Relocation work after P3920R0 remains a design discussion with materially different lifetime and layout proposals. These papers are separate from motions listed in N5071. The C++29 draft and current implementation tables also include defect reports that can change prior language modes. [Pattern matching proposal](https://wg21.link/P2688R6), [Relocation design survey](https://wg21.link/P4197R0), [Búzios motions](https://open-std.org/JTC1/SC22/WG21/docs/papers/2026/n5071.html), [libc++ C++29 status](https://libcxx.llvm.org/Status/Cxx29.html).

## Toolchain and library availability

December releases include LLVM 23.1.8 and Xcode 27.3. GCC 16.2 is the current GCC release series update and Visual Studio 2026 18.12 ships MSVC Build Tools 14.52. LLVM 24 and GCC 17 status rows refer to development versions. A dialect flag selects a grammar and language mode. A library feature also requires the intended standard library, its headers and configuration, and compatible link and deployment runtimes. In MSVC, `/Zc:__cplusplus` requests a conforming value for `__cplusplus`, while `_MSVC_LANG` reports the selected mode. Check feature-level `__cpp_*` and `__cpp_lib_*` macros at their relevant revisions. Library feature-test macros are provided through `<version>` and the feature's header when specified. [LLVM 23.1.8](https://github.com/llvm/llvm-project/releases/tag/llvmorg-23.1.8), [Xcode 27.3](https://developer.apple.com/news/releases/release-20261214h), [GCC 16 series](https://gcc.gnu.org/gcc-16/), [Visual Studio release notes](https://learn.microsoft.com/visualstudio/releases/), [MSVC `/Zc:__cplusplus`](https://learn.microsoft.com/cpp/build/reference/zc-cplusplus), [SD-6 feature tests](https://isocpp.org/std/standing-documents/sd-6-sg10-feature-test-recommendations).

| Mode or implementation | Feature scope |
|---|---|
| GCC 16.2 with `-std=c++26 -freflection` | Released P2996-family reflection and expansion statements. Some cleanup revisions and revised using-declarator support first appear in GCC 17 development |
| Clang `-std=c++2c` | Pack indexing in 19, structured-binding packs and conditions in 21, expansion statements in 23 with iterating form incomplete. No upstream P2996 baseline is listed |
| Clang 24 development | `#embed` in C++26 mode, constexpr virtual inheritance, consume ordering changes, and P3861R1 frontend support. The accompanying libc++ P3861R1 row is still open |
| Apple Clang and Xcode libc++ | Apple publishes a separate support table. Pack indexing is listed from Xcode 16.3 and binding packs from 26.4. ABI and API availability are tied to Apple's library and deployment target |
| GCC 17 `-std=c++29` and Clang `-std=c++2d` | Partial C++29 implementations. GCC 17 documents `bit_reverse` and `bit_expand` in its library and C++26 support for `start_lifetime` and constexpr `format`. [GCC 17 development changes](https://gcc.gnu.org/gcc-17/changes.html) |
| MSVC `/std:c++latest` | Enables implemented preview changes, with further flags for particular features such as `/Zc:cmath` for much of C++26 constexpr `<cmath>` in 14.52 |
| Bloomberg reflection fork | Independent experimental Clang baseline with its own paper revisions and installation instructions |
| libc++ `-fexperimental-library` | Selects exposed experimental components, including trunk `<rcu>`. Header access, linked code, and compatibility across releases follow the library's experimental policy |

[GCC language status](https://gcc.gnu.org/projects/cxx-status.html), [Clang language status](https://clang.llvm.org/cxx_status.html), [Apple implementation table](https://developer.apple.com/xcode/cpp/), [MSVC conformance](https://learn.microsoft.com/cpp/overview/visual-cpp-language-conformance), [MSVC 14.52 changes](https://learn.microsoft.com/en-us/cpp/overview/what-s-new-for-msvc?view=msvc-180), [Bloomberg reflection implementation](https://github.com/bloomberg/clang-p2996), [libc++ experimental library policy](https://libcxx.llvm.org/UserDocumentation.html#experimental-features).

| Library capability | Status and interface |
|---|---|
| `optional<T&>` | GCC 16 and libc++ 22 record implementations. Assignment rebinds. C++26 optional range support is a separate facility, tracked as experimental in libc++ 22 |
| `function_ref` and `copyable_function` | GCC 16 lists both. libc++ records `function_ref` complete for 24 and `copyable_function` open |
| `simd`, `inplace_vector`, `indirect`, `polymorphic` | GCC 16 lists experimental implementations. libc++ has open rows for the corresponding papers |
| `hive` and `linalg` | Adopted C++26 facilities with open libc++ implementation work |
| `views::concat` and `views::cache_latest` | libc++ 23 lists concatenation complete. Caching remains open |
| `span::at`, `saturating_add`, `dynamic_format` | Bounded access, saturation, and an explicit runtime format-string path. libc++ 23 records the C++26 saturation and format renames. Earlier implementations can use `add_sat` and `runtime_format` |
| `constant_wrapper<V>` and `std::cw<V>` | Carry a constant value through an ordinary argument type. A slice can receive a static extent through `cw<4>` and preserve it in the resulting type. GCC 16 implements an earlier form and later paper rows specify revisions |
| `view_interface::at()` and `optional::get_ptr` | C++29 changes tracked as implemented in libc++ 24 development |
| `std::execution` and hazard pointers | Adopted C++26 facilities with open libc++ implementation work |
| `<rcu>` | libc++ 24 development lists experimental support under `-fexperimental-library` |

[GCC 16 library changes](https://gcc.gnu.org/gcc-16/changes.html), [libc++ C++26 tracker](https://libcxx.llvm.org/Status/Cxx26.html), [libc++ C++29 tracker](https://libcxx.llvm.org/Status/Cxx29.html), [Saturation rename](https://wg21.link/P4052R0), [Dynamic format](https://wg21.link/P3953R3), [Constant wrapper](https://eel.is/c++draft/const.wrap.class), [C++26 slicing forms](https://wg21.link/P3982R2).
