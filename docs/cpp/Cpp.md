# [CPP]

## [01]-[CLOSURES_AND_CALLABLES]

`[&]` grants implicit reference capture where the language requires it, including for some potentially referenced entities in a discarded `if constexpr` arm. `typeid` does not give the usual unevaluated-operand exclusion. Simple copy capture of a reference to an object copies its referent. `[value = ref]` deduces a value member and `[&value = ref]` borrows the referent. Copying a span, cursor, reference wrapper, or coroutine handle preserves the original dependency. A nested capture depends on how the immediately enclosing lambda captured the entity. [Lambda captures](https://eel.is/c++draft/expr.prim.lambda.capture).

| [INDEX] | [FORM]                                                     | [CONTRACT]                                                                                                                                            |
| :-----: | :--------------------------------------------------------- | :---------------------------------------------------------------------------------------------------------------------------------------------------- |
|  [01]   | `[]`                                                       | No local captures. Eligible closures have a function-pointer conversion and an empty capture list gives a structural closure type                     |
|  [02]   | `[=]`, `[&, key]`, `[=, &cache]`                           | Default capture with per-entity exceptions. Implicit `this` capture under `[=]` is deprecated                                                         |
|  [03]   | `[this]`, `[*this]`                                        | Pointer to the original object or a copied enclosing object. The copy follows that object's copy semantics                                            |
|  [04]   | `[...held = std::forward<T>(input)]`, `[&...held = input]` | A pack of stored values or a pack of borrows. A simple-capture expansion puts the ellipsis after the name in `[input...]`                             |
|  [05]   | `[]<class T> requires C<T> (T&& x) requires D<T>`          | Explicit template head and trailing associated constraint. `auto` parameters append invented template parameters                                      |
|  [06]   | `[](this auto&& self, auto&& x)`                           | Explicit object parameter deduces the receiver's category and qualification and gives recursive closures a name                                       |
|  [07]   | `[state]() mutable`                                        | Makes the implicit call operator nonconst and permits changes to its captured copy                                                                    |
|  [08]   | `[](auto x) static`                                        | Static call operator with an empty capture list and no object parameter                                                                               |
|  [09]   | `[] [[nodiscard]] (auto x)`                                | Front attribute appertains to the call operator. Back attributes at their grammar position appertain to its function type                             |
|  [10]   | `[]() consteval`                                           | Every immediate invocation must satisfy constant evaluation. Pointers to immediate functions have restricted escape                                   |
|  [11]   | `[]() noexcept -> decltype(auto)`                          | Exception guarantee and expression-based return deduction. `return (member);` can return a reference where `return member;` returns its declared type |

An explicit object member function uses its first parameter to express the receiver contract. Its address has ordinary function-pointer type, and it cannot be virtual or use trailing cv/ref qualifiers. A lambda with an explicit object parameter cannot be `mutable` and loses the implicit captureless conversion to function pointer. A generic captureless lambda under the applicable rules has a conversion function template. A generic or non-generic lambda can use `constexpr`, `consteval`, or conditional `noexcept(noexcept(expression))` under the respective rules. [Closure and conversion grammar](https://eel.is/c++draft/expr.prim.lambda.closure), [Explicit object member functions](https://wg21.link/P0847R7), [Static call operators](https://wg21.link/P1169R4).

The closure's receiver determines which arguments can be borrowed or consumed. The standard declarations here can come from `import std;` on a toolchain with a configured standard module.

```cpp
template<class... Input>
constexpr auto bind_arguments(Input&&... input) {
    return [...held = std::forward<Input>(input)]<class Self, class Operation>(
        this Self&&, Operation&& operation)
        noexcept(std::is_nothrow_invocable_v<Operation, decltype(std::forward_like<Self>(held))...>)
        -> decltype(auto)
        requires std::invocable<Operation, decltype(std::forward_like<Self>(held))...>
    {
        return std::invoke(std::forward<Operation>(operation), std::forward_like<Self>(held)...);
    };
}
```

Bind a `unique_ptr<Reading>` and configuration. `std::as_const(bound)(observer)` can return `const Reading&` through a `noexcept` observer taking const references. A by-value pointer consumer is nonviable there. `std::move(bound)(consume)` presents xvalues, so a by-value parameter can take ownership. One category projection governs candidate viability, the exception specification, and invocation. A reference into a temporary binder's state or uniquely owned object can dangle. Materializing a named result for observation can require a move when returning it, even if initial construction enjoyed guaranteed elision. [Invocation](https://eel.is/c++draft/func.invoke), [Forwarding](https://eel.is/c++draft/forward), [Copy elision](https://eel.is/c++draft/class.copy.elision).

| [INDEX] | [REPRESENTATION]                                    | [OWNERSHIP_AND_DISPATCH]                                                                                                      |
| :-----: | :-------------------------------------------------- | :---------------------------------------------------------------------------------------------------------------------------- |
|  [01]   | Constrained callable parameter                      | Concrete callable participates in overload resolution and specialization. The caller or parameter-passing form owns its state |
|  [02]   | `std::function_ref<R(Args...)>`                     | C++26 borrowed erased call target. A wrapper copy carries the same borrowed callable lifetime                                 |
|  [03]   | `std::move_only_function`, `std::copyable_function` | Owning erased callables with qualified signatures. Calling without a target violates a precondition                           |
|  [04]   | `std::function`                                     | Legacy copyable ownership with `bad_function_call` for an empty call. Its const call operator can invoke a mutable target     |
|  [05]   | Object pointer and entry function                   | Explicit erased context protocol. The disposer and ABI determine ownership and calling convention                             |

An adapter from `std::bind_back(std::cref(bound), observer)` can supply a borrowed `std::function_ref<const Reading&() const noexcept>` when the observer is nonthrowing. The wrapper borrows the adapter and the adapter borrows the bound state. Binding a consuming operation with `std::bind_back(std::move(bound), consume)` instead gives an owning adapter that can move into `std::move_only_function<Reading() &&>`. That signature restricts calls to rvalues. Any consumption rests on the operation and the state it moves. Allocation, indirection, and template instantiation have separate costs. `std::invoke_r<R>` adds explicit result conversion or discards a value for `void`. [Callable wrappers](https://eel.is/c++draft/func.wrap), [Bind front and back](https://eel.is/c++draft/func.bind.partial), [Invocation](https://eel.is/c++draft/func.invoke).

## [02]-[TEMPLATE_SELECTION]

Deduction, candidate viability, and ordering are distinct. `std::type_identity_t<T>` makes a parameter a non-deduced context, so a second operand can convert after the first fixes `T`. A constrained candidate drops out when its dependent requirement substitutes invalidly in immediate context. Instantiating a side-effecting helper declaration or a body can still cause a hard error. A `requires` expression evaluates dependent requirements in lexical order. A nondependent invalid expression outside a templated declaration remains ill-formed. [Deduction rules](https://eel.is/c++draft/temp.deduct), [Requires expressions](https://eel.is/c++draft/expr.prim.req), [Immediate context](https://wg21.link/P4149R1).

```cpp
struct Marker {
    std::array<std::byte, 4> bytes;
    friend constexpr auto encode(const Marker& value) noexcept {
        return std::span{value.bytes};
    }
};

template<class T>
concept Encodable = requires(const T& value) {
    requires std::same_as<std::ranges::range_value_t<decltype(encode(value))>, std::byte>;
    { std::views::all(encode(value)) } -> std::ranges::contiguous_range;
};

template<class T>
concept FixedEncoding = Encodable<T> && requires(const T& value) {
    requires (decltype(std::span{encode(value)})::extent != std::dynamic_extent);
};

template<Encodable... T>
constexpr auto pack_record(const T&... fields) {
    return std::ranges::to<std::vector<std::byte>>(
        std::views::concat(encode(fields)..., std::span<const std::byte, 0>{}));
}

template<FixedEncoding... T>
constexpr auto pack_record(const T&... fields) {
    std::array<std::byte, (0zu + ... + decltype(std::span{encode(fields)})::extent)> bytes;
    std::ranges::copy(std::views::concat(encode(fields)..., std::span<const std::byte, 0>{}),
                      bytes.begin());
    return bytes;
}
```

ADL selects each encoder from the field's type. A record of fixed encodings selects the array overload through C++26 fold subsumption of the shared `Encodable` atom. Repeating the requires-expression would create a distinct atom. Clang supports P2963 from 19 in C++26 mode and GCC lists it as unimplemented. Both folds expand compatible packs. The empty pack selects the zero-byte array, with the empty span supplying `concat`'s one input. Each extent counts bytes. Their sum must fit `std::size_t` and the implementation's array limits. The fixed overload inserts no native padding. For custom ranges the element reference types must also satisfy `concat`'s common-reference rules and remain valid through the copy. Alignment, framing, and byte order remain format requirements. A dynamic span selects the vector overload. [Atomic constraints](https://eel.is/c++draft/temp.constr.atomic), [Fold-expanded constraints](https://wg21.link/P2963R3), [Clang status](https://clang.llvm.org/cxx_status.html#cxx2c), [GCC status](https://gcc.gnu.org/projects/cxx-status.html), [Concat](https://eel.is/c++draft/range.concat.overview).

| [INDEX] | [MECHANISM]                                       | [SELECTION_BOUNDARY]                                                                                                                                               |
| :-----: | :------------------------------------------------ | :----------------------------------------------------------------------------------------------------------------------------------------------------------------- |
|  [01]   | Class or variable template partial specialization | Decomposes an entire representation family such as `std::span<Element, Extent>`                                                                                    |
|  [02]   | Function template overload                        | Enters candidate selection independently. An explicit function specialization supplies a definition for a selected specialization                                  |
|  [03]   | `if constexpr`                                    | Discards an implementation arm in a dependent specialization. Overloads can change viability, result, and exception guarantee before a body is instantiated        |
|  [04]   | Deduction guide                                   | Chooses the class template specialization before initialization of the actual object. A guide is no constructor                                                    |
|  [05]   | Policy parameter                                  | Caller selects an orthogonal algorithm, accessor, or layout explicitly                                                                                             |
|  [06]   | Hidden friend and ADL                             | Associates an unqualified operation with the argument's type. Ordinary lookup and dependent ADL have separate lookup points                                        |
|  [07]   | Customization point object                        | Protocol fixes candidate selection, constraints, and fallbacks. `ranges::begin` and `ranges::iter_move` use distinct specified rules                               |
|  [08]   | `extern template`                                 | Suppresses eligible implicit instantiations while an explicit instantiation definition supplies the specialization elsewhere                                       |
|  [09]   | Concept and variable-template template parameters | P2841 extends template-template parameter kinds in C++26. It permits delegation of a template family even when the family itself denotes a concept or variable     |
|  [10]   | `if consteval`                                    | Splits execution by manifest constant evaluation and provides an immediate function context in its true arm                                                        |
|  [11]   | Immediate escalation                              | A qualifying function specialization can become immediate by using a value from an immediate call that cannot satisfy the ordinary constant-expression requirement |

Alias templates have no partial specialization mechanism. Put decomposition in the class or variable template that owns the relation. Avoid probing an incomplete type when a concept could acquire a different truth value once its definition is visible, since satisfaction for the same atomic constraint and template arguments must remain consistent. [Partial specialization](https://eel.is/c++draft/temp.spec.partial), [Template specialization](https://eel.is/c++draft/temp.expl.spec), [Constraints](https://eel.is/c++draft/temp.constr), [Deduction guides](https://eel.is/c++draft/temp.deduct.guide), [Immediate functions](https://wg21.link/P2564R3), [Expanded template parameter kinds](https://wg21.link/P2841R7).

A constant template parameter turns a value into specialization identity. Canonicalization belongs before the boundary. For a tiled kernel, `Tile{16, 4}` and `Tile{16, 4}` describe one instantiation independent of caller. Adding a source label or an address to `Tile` can create another instantiation with identical machine behavior. A class-type parameter names a template parameter object. Structural eligibility historically derives from public, nonmutable structural bases and members of a literal class. Equivalence uses the language's memberwise rules, independent of a supplied `operator==`. Captureless closure values can also select policies, and distinct lambda expressions have distinct closure types. [Template parameters](https://eel.is/c++draft/temp.param), [Template argument equivalence](https://eel.is/c++draft/temp.type).

P3861R1 in the revised DIS designates `basic_string_view`, `span`, and qualifying `tuple`, `optional`, and `variant` specializations as structural. The exposition of identity is the API contract. `span` and `basic_string_view` compare pointer and length for specialization identity. Two separately stored equal character arrays can therefore produce two different template arguments. An owned array of characters inside a structural class gives content-based identity without that pointer distinction. Optional references encode referent identity, tuple references compare referents by identity, and variant equivalence includes its index and the active value's equivalence. Designation still leaves constant-expression, pointer-target, and library support requirements in force. [P3861R1 revised DIS wording](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2026/p3861r1.pdf), [Constant template arguments](https://eel.is/c++draft/temp.arg.nontype).

## [03]-[ALGEBRAIC_DECISIONS]

Several subscribers can await the same generation. One resolution removes the entire equivalence class and returns a batch of owned deliveries. An obsolete completion has zero recipients. For `Outcome = std::expected<std::optional<Snapshot>, std::errc>`, success carries a snapshot or a cancellation, and failure carries a load error.

```cpp
template<class Generation, class Subscriber, class Outcome>
auto resolve(std::multimap<Generation, Subscriber>& pending,
             const Generation& generation, Outcome outcome) {
    const auto [first, last] = pending.equal_range(generation);
    auto deliveries = std::views::zip(
        std::ranges::subrange(first, last) | std::views::values,
        std::views::repeat(std::move(outcome)))
        | std::ranges::to<std::vector<std::tuple<Subscriber, Outcome>>>();
    pending.erase(first, last);
    return deliveries;
}
```

`repeat` shares one outcome during traversal. `zip` stops at the end of the matching range. Materialization copies each subscriber and result into a value tuple before erasure. Keeping the lazy zip would leave iterators pointing into erased nodes. A large immutable snapshot can travel through `std::shared_ptr<const Snapshot>`. An exclusively owned resource requires a different distribution policy. Allocation or copying failure leaves the pending entries in place. Serialize extraction and erase, then deliver outside that critical section. A call arriving during delivery can register a different generation without invalidating the completed batch. Reusing an identity while a stale completion can arrive would violate that guarantee. [Associative containers](https://eel.is/c++draft/associative.reqmts) · [Repeat](https://eel.is/c++draft/range.repeat) · [Zip](https://eel.is/c++draft/range.zip) · [Range conversion](https://eel.is/c++draft/range.utility.conv)

The subscriber relation removes a Cartesian product of states and terminal events. For genuinely independent sums, `std::visit` requires a callable for every alternative combination. A product of two mutually exclusive variants instead admits spurious combinations. One `std::variant` of legal product types avoids those overloads. A throwing replacement can still leave a variant `valueless_by_exception()`. An `&&`-qualified typestate transition restricts the call category. Actual consumption follows from the ownership transfer in its body. [Visitation](https://eel.is/c++draft/variant.visit)

Eigen's expression templates preserve operand structure until assignment. Removing the symmetric component of a square matrix uses both `(row, column)` and `(column, row)` from the original. A disjoint destination admits direct evaluation. Updating the source requires the derived result before any coefficient is replaced.

```cpp
#include <Eigen/Core>

constexpr auto skew_component(const auto& input) {
    return (input - input.transpose()) * 0.5;
}

struct Reads {
    bool direct, reflected;
    constexpr Reads transpose() const { return {reflected, direct}; }
    friend constexpr Reads operator-(Reads a, Reads b) {
        return {a.direct || b.direct, a.reflected || b.reflected};
    }
    friend constexpr Reads operator*(Reads a, double) { return a; }
};

void remove_symmetric_component(Eigen::MatrixXd& input) {
    input = skew_component(input).eval();
}
```

The same function has two interpretations. `skew_component(Reads{true, false})` is `{true, true}`. The abstract interpreter maps subtraction to union of read sets and transposition to coordinate exchange. It conservatively retains reads even when algebraic simplification could cancel them. For a diagonal element those coordinates coincide. Off the diagonal each write can interfere with a future read of its reflected partner.

With Eigen, `Eigen::MatrixXd result = skew_component(input);` evaluates subtraction and scaling into a fresh matrix. On `[[0, 4], [2, 0]]`, the skew component is `[[0, 1], [-1, 0]]`. Direct assignment to `input` can overwrite an off-diagonal coefficient needed for the other coefficient's transposed read. `.eval()` evaluates all source accesses before assignment. Keeping the lazy expression across mutation or destruction of its operand has different semantics from retaining an owning result. The generic operation is a tagless-final encoding. Eigen's expression tree supplies a deep embedding at the concrete interpretation. Reassociation still needs separate numerical permission. [Eigen aliasing](https://libeigen.gitlab.io/eigen/docs-nightly/group__TopicAliasing.html), [Eigen lazy evaluation](https://libeigen.gitlab.io/eigen/docs-nightly/TopicLazyEvaluation.html), [Expression evaluation](https://eel.is/c++draft/expr.pre).

## [04]-[TRAVERSAL]

View composition chooses when work executes and what references mean. `transform(decode) | filter(accepted)` can call `decode` during search, then call it again on dereference. `views::cache_latest` addresses repeated dereference by storing the current result and providing single-pass traversal. Iterator copying, advancing, and sharing then obey the caching view's rules. A view can model `borrowed_range` while borrowing elements from an unrelated owner that later dies. A filter iterator can depend on the parent view's predicate even when the base range's iterator is borrowed. [Range adaptors](https://eel.is/c++draft/range.adaptors), [Cache latest](https://wg21.link/P3138R5), [Borrowed ranges](https://eel.is/c++draft/range.range), [Dangling result](https://eel.is/c++draft/range.dangling).

| [INDEX] | [EXPRESSION]                                        | [EVALUATION_OR_REPRESENTATION_LAW]                                                                                                                   |
| :-----: | :-------------------------------------------------- | :--------------------------------------------------------------------------------------------------------------------------------------------------- |
|  [01]   | `ranges::min_element(records, {}, &Reading::volts)` | Projection participates in comparison while the result still identifies the source record                                                            |
|  [02]   | `views::zip`, `views::zip_transform`                | Terminate at the shortest input. Equality of lengths is a separate domain invariant                                                                  |
|  [03]   | `views::adjacent<N>`, `views::pairwise`             | Expose overlapping positions. A crossing operation owns whether its result denotes a sample or interpolation                                         |
|  [04]   | `views::chunk_by`                                   | Groups consecutive runs using adjacent pairs. Global grouping needs an ordering guarantee or a keyed reduction                                       |
|  [05]   | `views::concat(v1, v2)`                             | Joins heterogeneous ranges subject to a common-reference contract and category constraints                                                           |
|  [06]   | `views::as_input`                                   | Makes a range single-pass at an adaptor boundary. Earlier C++26 drafts used `to_input`                                                               |
|  [07]   | `ranges::fold_left`, `fold_left_with_iter`          | Preserve left-to-right accumulation. The second also returns the final iterator or its dangling substitute                                           |
|  [08]   | `inclusive_scan`, `exclusive_scan`                  | Materialize prefix aggregates with inclusive or exclusive boundaries and specified regrouping freedom                                                |
|  [09]   | `transform_reduce`                                  | Permits regrouping and permutation under its generalized-sum law. The operation must support combinations of partial values and transformed elements |
|  [10]   | `ranges::to<Container>`                             | Materialization gives reusable owned elements when the destination element type owns them                                                            |

A weighted mean has the merge state `{weighted_sum, total_weight}` and identity `{0, 0}` under componentwise addition. Divide only when eliminating the aggregate to a result. For values `(10, 4)` with weights `(1, 3)`, the merged state `(22, 4)` gives `5.5`. Averaging the partition means gives `7`. Signed weights can cancel to a zero denominator even for a nonempty range. Even the mathematically associative combine can vary under IEEE floating-point regrouping. A deterministic merge tree and a compensated accumulator address different numerical requirements. For sparse or unbounded data, choose between runs, indexed accumulation, hash grouping, ordered maps, and sort-plus-reduce based on the input ordering, retained state, and output ordering. [Numeric operations and regrouping](https://eel.is/c++draft/numeric.ops), [Range fold](https://eel.is/c++draft/alg.fold), [C++26 concat](https://wg21.link/P2542R8), [Rename to as_input](https://wg21.link/P3828R1).

`decode(bytes).and_then(normalize).transform(render)` sequences `expected` results without nesting. `and_then` requires a compatible error type and `transform_error` changes the error representation. `or_else` can recover or change the error channel while preserving the value type. Receiver categories govern the forwarding of held values and errors. `value_or(build_default())` evaluates its argument regardless of presence. `optional::or_else` defers a fallback returning an optional. A fold with an `expected` accumulator can suppress subsequent business operations after an error while still advancing the source. A terminating driver, search, or push consumer must own short-circuiting of the traversal itself. [Expected monadic operations](https://eel.is/c++draft/expected.object.monadic), [Optional monadic operations](https://eel.is/c++draft/optional.monadic).

```cpp
auto first_reading(std::ranges::viewable_range auto&& lines,
                   std::optional<std::expected<double, std::errc>> (*decode)(std::string_view),
                   auto accept) -> std::expected<std::optional<double>, std::errc> {
    auto readings = std::forward<decltype(lines)>(lines) | std::views::transform(decode)
        | std::views::join | std::views::transform([](const auto& result) {
              return result.transform([](double reading) { return std::optional{reading}; });
          });
    auto bounded = std::views::concat(std::move(readings),
        std::views::single(std::expected<std::optional<double>, std::errc>{}));
    return *std::ranges::find_if(bounded, [&accept](const auto& reading) {
        return reading.transform([&accept](const auto& value) {
            return value.transform(accept).value_or(true);
        }).value_or(true);
    });
}
```

The decoder emits an optional range of zero or one result. Absence skips a line, and a decoding failure remains an emitted `expected`. The join retains each prvalue optional, so dereferencing the match does not rerun the decoder. An exhausted source reaches the explicit empty-reading event. `find_if` leaves the cursor on a match and never acquires the following line. `accept` returns `bool` and sees only successfully decoded readings. The join has input traversal because its inner ranges are prvalues. A temporary owning source lasts through the search, while views of borrowed bytes depend on the bytes' owner. Returning an owned result avoids exporting a cursor into the local views. [Optional iteration](https://eel.is/c++draft/optional.iterators), [Join](https://eel.is/c++draft/range.join), [Find](https://eel.is/c++draft/alg.find), [Expected transforms](https://eel.is/c++draft/expected.object.monadic).

## [05]-[VIEWS_AND_LAYOUTS]

`std::mdspan<Element, Extents, Layout, Accessor>` separates logical shape, mapping of indices to offsets, and access through a data handle. `layout_right` makes the rightmost index contiguous and `layout_left` makes the leftmost contiguous. With indices `[frame, channel]`, those choices express interleaved and planar storage without changing the coordinates. `layout_stride` permits explicitly strided unique mappings. Padded layouts can preserve a known unit-stride dimension and a known or dynamic spacing between rows. `required_span_size()` reports the mapping's offset-domain extent. `is_unique()` speaks to collision within the mapping, `is_exhaustive()` to holes, and `is_strided()` to constant stride in each dimension. Disjointness between views is a separate storage guarantee. [Multidimensional span and mapping requirements](https://eel.is/c++draft/mdspan), [Padded layouts](https://wg21.link/P2642R6), [Aligned accessor](https://wg21.link/P2897R7).

```cpp
#include <simd>

template<class Extents>
auto channel_energy(std::mdspan<const double, Extents, std::layout_stride> channel) {
    const auto count = channel.extent(0);
    return std::ranges::fold_left(std::views::iota(decltype(channel.extent(0)){}, count), 0.0,
        [channel](double sum, auto index) {
            const double sample = channel[index];
            return sum + sample * sample;
        });
}

template<class Extents>
auto channel_energy(std::mdspan<const double, Extents, std::layout_left> channel) {
    auto blocks = std::views::chunk(std::span{channel.data_handle(), channel.extent(0)},
        std::simd::vec<double>::size());
    return std::ranges::fold_left(blocks, 0.0, [](double sum, auto block) {
        const auto samples = std::simd::partial_load<std::simd::vec<double>>(block);
        return sum + std::simd::reduce(samples * samples);
    });
}

template<std::size_t Frames, class Layout>
auto prefix_energy(std::mdspan<const double, std::dextents<std::size_t, 2>, Layout> source,
                   std::size_t channel) {
    return channel_energy(std::submdspan(source,
        std::range_slice{std::cw<0zu>, std::cw<Frames>}, channel));
}
```

For a planar source, the half-open prefix retains `layout_left`. The default accessor and unit stride allow forming a span. For an interleaved source the slice has `layout_stride`, even when its runtime channel count happens to be one. The strided overload reads through the mapping. On the planar path `partial_load` zero-fills lanes beyond the final short block and avoids reading over the selected prefix. `simd::reduce` can regroup additions within a block, so the two paths can differ in floating-point rounding. The caller supplies an in-bounds channel and prefix over live storage. [Left mapping slice](https://eel.is/c++draft/mdspan.sub.map.left), [Right mapping slice](https://eel.is/c++draft/mdspan.sub.map.right), [SIMD load and store](https://eel.is/c++draft/simd.loadstore), [SIMD reductions](https://eel.is/c++draft/simd.reductions).

`std::cw<V>` carries a compile-time value through an ordinary argument. Runtime bounds yield a dynamic extent even when equal to the static values. `extent_slice` gives offset, retained count, and stride. `range_slice` gives a half-open interval with optional stride. `submdspan` rebases the handle through the accessor's offset policy, which can change the resulting accessor type. [Constant wrapper](https://eel.is/c++draft/const.wrap.class), [Submdspan](https://eel.is/c++draft/mdspan.sub).

Native SIMD width and ABI can vary with the target. An aligned load requires matching address alignment. A gather can cost more memory traffic than a contiguous load. `std::linalg` exposes BLAS-style operations and execution-policy customization over multidimensional views. [SIMD synopsis](https://eel.is/c++draft/simd.syn), [Linear algebra](https://wg21.link/P1673R13), [GCC 16 implementation](https://gcc.gnu.org/gcc-16/changes.html).

## [06]-[LIFETIME_AND_STORAGE]

Storage, lifetime, and identity are independent. A generation can distinguish objects at the same address. Transparent replacement specifies when an old pointer can address a new object, with distinct rules for some subobjects and overlapping storage. With a monotonic allocator, old bytes can remain reserved long after the object that occupied them has died. [Object lifetime](https://eel.is/c++draft/basic.life), [Object creation](https://eel.is/c++draft/basic.memobj).

| [INDEX] | [OPERATION]                                             | [REQUIRED_GUARANTEE]                                                                                                                                                      |
| :-----: | :------------------------------------------------------ | :------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
|  [01]   | `construct_at` and `destroy_at`                         | Start and end typed lifetime in supplied storage under the respective construction and destruction rules                                                                  |
|  [02]   | Placement new                                           | Selects allocation and constructs at the returned address. Capacity and alignment for ordinary placement remain caller obligations                                        |
|  [03]   | Implicit object creation                                | Specified operations can implicitly create implicit-lifetime objects. Non-implicit-lifetime subobjects still need construction                                            |
|  [04]   | `start_lifetime_as<T>` and `start_lifetime_as_array<T>` | Begin lifetime over appropriately aligned allocated storage under C++23 rules for eligible types. Representation and object-size constraints remain                       |
|  [05]   | `std::launder`                                          | Returns a usable pointer to an existing object of the required type when reachability holds                                                                               |
|  [06]   | `std::bit_cast<T>` and `std::as_bytes`                  | Distinguish conversion of value representation from access to representation bytes. Neither performs byte-order conversion, format parsing, or portable ABI serialization |
|  [07]   | Pointer-interconvertibility                             | Permits certain address-preserving pointer reinterpretations among objects and subobjects under specific structural conditions                                            |
|  [08]   | `[[no_unique_address]]`                                 | Marks a potentially overlapping member. Empty-member placement and reuse of tail padding can affect ABI                                                                   |
|  [09]   | `std::assume_aligned<N>`                                | Supplies optimizer information for a returned pointer after its alignment is established                                                                                  |
|  [10]   | `std::is_sufficiently_aligned<N>`                       | C++26 addresses a dynamic alignment question before selecting an over-aligned access path                                                                                 |
|  [11]   | `std::allocation_result`, `allocate_at_least`           | Report actual capacity granted with an allocation. Growth policy can consume that extra capacity                                                                          |
|  [12]   | `std::uses_allocator_construction_args`                 | Derives allocator-aware constructors and propagates through eligible pairs                                                                                                |
|  [13]   | `std::out_ptr`, `std::inout_ptr`                        | Give a C API a pointer slot and publish the resulting ownership on adapter destruction. Transfer and freeing of the old pointer follow that API's contract                |
|  [14]   | `std::start_lifetime(T&)` and `std::is_within_lifetime` | C++26 starts lifetime for an eligible implicit-lifetime aggregate without initializing its values and provides an immediate query under constant-evaluation rules         |
|  [15]   | `std::atomic_ref`                                       | Atomic access to an extant adequately aligned object under access exclusivity and lifetime rules                                                                          |

A protocol decoder must establish alignment, an appropriate lifetime and valid representations before presenting typed storage. Cross-endian or independently versioned records need dedicated decoding even when native and external sizes happen to match. `std::byteswap` reverses bytes of an eligible integer and `std::endian` exposes the native byte order. `std::bit_ceil` has a representability precondition and `std::has_single_bit` expresses power-of-two membership. Trivial copyability gives particular byte-copy guarantees. C++26 dropped the previously adopted trivial-relocation proposal, so move-plus-destroy and bytewise relocation still need their respective contracts. Clang's `__builtin_trivially_relocate` has an implementation-specific contract and can precede a future standard library facility. [Explicit lifetime management](https://eel.is/c++draft/obj.lifetime), [Bit manipulation](https://eel.is/c++draft/bit), [Clang relocation builtin](https://clang.llvm.org/docs/LanguageExtensions.html#builtin-trivially-relocate), [Trivial relocation removal](https://wg21.link/P3920R0), [Trivial relocation design questions](https://wg21.link/P4197R0).

Allocation policy travels independently from value or identity semantics. `pmr::polymorphic_allocator` dispatches through a resource that must outlive its users' allocations. `monotonic_buffer_resource::release()` invalidates its storage even when owners remain alive, and element destructors belong to the containing objects. Move assignment of an allocator-aware container can require elementwise moves when allocators differ and propagation forbids transferring the old storage. A `unique_ptr` owns pointer disposal, `indirect<T>` owns a deep-copyable value, and `polymorphic<T>` also preserves a copyable dynamic concrete model. `inplace_vector<T,N>` directly owns bounded storage with variable size. `hive<T>` uses blocks and reuses erased slots with distinct reference, iterator, and ordering guarantees. [Allocator requirements](https://eel.is/c++draft/allocator.requirements), [Memory resources](https://eel.is/c++draft/mem.res), [Value-like ownership](https://wg21.link/P3019R14), [Inplace vector](https://eel.is/c++draft/inplace.vector), [Hive](https://eel.is/c++draft/hive).

```cpp
class Samples {
public:
    explicit Samples(std::pmr::memory_resource& memory) : values_{&memory} {}

    void append(double sample) { values_.push_back(sample); }

    auto view(this const Samples& self [[clang::lifetimebound]]) noexcept {
        return std::span{self.values_};
    }

    auto view(this const Samples&&) = delete;

private:
    std::pmr::vector<double> values_;
};
```

The resource supplies storage when `append` reallocates. The old element lifetimes end even when a monotonic resource retains the bytes, and existing spans become invalid. Appending within capacity keeps existing elements alive, while an older span keeps its original length. Deleted rvalue access excludes a direct temporary. Clang's annotation exposes dependence on the receiver to diagnostics. A helper taking a const reference must still propagate that dependence. A throwing close or commit belongs in a caller-visible operation, with destruction performing the unfinished cleanup. Member ownership determines when defaulted special members suffice, and a custom destructor can suppress implicit move. [Vector modifiers](https://eel.is/c++draft/vector.modifiers), [Clang lifetimebound](https://clang.llvm.org/docs/AttributeReference.html#lifetimebound), [Special members](https://eel.is/c++draft/special).

## [07]-[CONSTANT_EVALUATION]

A C++26 structured binding `auto const& [head, ...tail] = record` exposes a prefix and an arbitrarily sized pack. Inside a template, `consume(head, tail...)` expands the remaining fields and `tail...[I]` selects one with `I < sizeof...(tail)`. A forwarded parameter pack can preserve category with `std::forward<Ts...[I]>(args...[I])`. A returned reference can still designate a temporary. Decomposition follows array, tuple protocol or accessible member rules, and bit-fields limit ordinary reference binding. `std::apply` follows the supported tuple-like protocol. Neither mechanism retrieves a member's annotations. A structured-binding condition tests the hidden object's contextual conversion to `bool` independently of the bound fields. [Binding packs](https://wg21.link/P1061R10) · [Pack indexing](https://wg21.link/P2662R3) · [Binding conditions](https://wg21.link/P0963R3) · [Tuple application](https://eel.is/c++draft/tuple.apply)

```cpp
#include <meta>

struct FieldId {
    unsigned value;
};

struct Reading {
    [[=FieldId{21}]] double volts;
    [[=FieldId{34}]] unsigned channel;
    bool interpolated;
};

void encode_fields(const Reading& reading, auto emit) {
    constexpr auto fields = std::define_static_array(
        std::meta::nonstatic_data_members_of(^^Reading, std::meta::access_context::current()));
    template for (constexpr auto field : fields) {
        constexpr auto tags = std::define_static_array(
            std::meta::annotations_of_with_type(field, ^^FieldId));
        template for (constexpr auto tag : tags) {
            emit(std::meta::extract<FieldId>(tag).value, reading.[:field:]);
        }
    }
}
```

One `FieldId` annotation per emitted field gives the encoder both its wire ID and its actual C++ type. `interpolated` has an empty annotation range and emits nothing. The lookup uses its access context. Two annotations produce two calls. Uniqueness across members has to follow from the schema. A stable external ID can survive a rename that would change `std::meta::identifier_of`. Query vectors allocate transiently, while `define_static_array` promotes member and annotation identities into storage that survives constant evaluation. Nested expansions splice each selected member into a typed call. Enumerating expansions take heterogeneous braced expressions and destructuring expansions take a tuple-like source. [Reflection](https://wg21.link/P2996R13), [Annotation reflection](https://wg21.link/P3394R4), [Expansion statements](https://wg21.link/P1306R5), [Static storage promotion](https://wg21.link/P3491R3).

| [INDEX] | [FACILITY]                                           | [REPRESENTATION_DECISION]                                                                                                                                               |
| :-----: | :--------------------------------------------------- | :---------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
|  [01]   | `^^entity` and `[:reflection:]`                      | Reflects what language lookup names. A splice injects use of that entity into the surrounding grammatical context                                                       |
|  [02]   | `std::meta::substitute`                              | Produces the reflection of a template specialization from reflected arguments                                                                                           |
|  [03]   | `std::meta::extract<T>`                              | Obtains a reflected value under the requested type's extraction rules                                                                                                   |
|  [04]   | `std::meta::define_aggregate` and `data_member_spec` | Complete a generated class from member descriptions. Member specifications can express eligible layout choices                                                          |
|  [05]   | Annotation reflection                                | Associates semantic metadata with declarations, such as a stable external field ID or omission policy                                                                   |
|  [06]   | Base subobject splicing                              | Selects a reflected base subobject even where lookup or conversion alone cannot identify the intended subobject                                                         |
|  [07]   | Parameter reflection                                 | Exposes declarations in a function parameter list, independent of runtime argument values                                                                               |
|  [08]   | Selectively transparent using-declarator             | P4466R2 permits reflection through selected namespace using-declarators. Inline and unnamed nesting can be transparent under the paper's namespace and attachment rules |

[Selective transparency](https://wg21.link/P4466R2), [Base splicing](https://wg21.link/P3293R3), [Parameter reflection](https://wg21.link/P3096R12).

C++26 expands the evaluator's vocabulary with constexpr placement new, constrained casts from `void*`, exception handling during constant evaluation when the exception is handled within the evaluation, and more constexpr container and algorithm operations. Transient allocation can support sorting a schema and deduplicating metadata. Its storage still must satisfy the constant-expression lifetime rules. A generated `static_assert` message is a constant expression with the specified `size()` and `data()` operations. `#embed` supplies file bytes as preprocessing tokens and supports standard parameters such as `limit`, `prefix`, `suffix`, and `if_empty`. The C++29 working draft adds `offset`. Embedded resource dependencies belong in the build graph, and byte-format semantics still govern interpretation of the resource. [Constant expression rules](https://eel.is/c++draft/expr.const), [Constexpr placement new](https://wg21.link/P2747R2), [Constexpr exceptions](https://wg21.link/P3068R6), [User-generated static assertions](https://wg21.link/P2741R3), [Resource inclusion](https://wg21.link/P1967R14), [Embed offset](https://wg21.link/P3540R3).

## [08]-[COROUTINES_AND_SENDERS]

A coroutine's return type selects a promise via `std::coroutine_traits`. `co_await` can first route the expression through `promise.await_transform` and then select `operator co_await`. The awaiter supplies `await_ready`, `await_suspend` and `await_resume`. `co_return value` routes to `return_value`, while a bare return uses the promise's `return_void`. `await_suspend` can return `void`, `bool`, or a coroutine handle to express different transfer behavior. Suspension precedes that call, so publishing a handle can permit another thread to resume and destroy the frame before `await_suspend` finishes. Ownership must allow that race at the point of publication. `initial_suspend` and `final_suspend` define the coroutine's entry and completion boundaries. Frame allocation can be elided under the stated conditions. [Coroutine definitions](https://eel.is/c++draft/dcl.fct.def.coroutine), [Await expressions](https://eel.is/c++draft/expr.await).

```cpp
#include <generator>

auto replay(std::vector<std::generator<std::span<const double>>> shards)
    -> std::generator<std::span<const double>> {
    for (auto& shard : shards) {
        co_yield std::ranges::elements_of(std::move(shard));
    }
}
```

Each shard already emits a batch and can be empty. `elements_of` delegates to its generator promise when the yielded types match. The outer frame owns the vector and its remaining generators. Frame ownership leaves the spans borrowed, so the shard's underlying sample storage must survive use and can be reused at the next resumption. An immediately invoked capturing coroutine lambda can lose its closure when the call expression completes. Owning coroutine parameters keep their values in the frame. C++23 `generator` is available in libstdc++ from GCC 14 and remains incomplete in libc++. [Generator semantics](https://eel.is/c++draft/coro.generator), [GCC 14 changes](https://gcc.gnu.org/gcc-14/changes.html), [libc++ C++23 status](https://libcxx.llvm.org/Status/Cxx23.html).

A sender describes permitted completion signatures in an environment. `connect` binds it to a receiver to construct operation state, and `start` starts that state. Some senders can complete synchronously from `start`, so an ownership protocol that initializes callbacks or publishes state afterward can race even on one thread. `then` transforms a value completion and can translate a thrown invocation into error completion. `let_value` derives a child sender from incoming values, connects it, and starts it. The values passed to the continuation are available through its operation-state lifetime under the algorithm's rules. `starts_on` changes where work starts and `continues_on` transfers completion. `when_all` coordinates multiple child operations and stop propagation. [Senders and receivers](https://eel.is/c++draft/exec), [Then](https://eel.is/c++draft/exec.then), [Let adaptors](https://eel.is/c++draft/exec.let).

```cpp
#include <execution>

auto decode_on(std::execution::run_loop& loop, std::string packet,
               std::expected<double, std::errc> (*decode)(std::string_view)) {
    return std::execution::just(std::move(packet))
        | std::execution::let_value([scheduler = loop.get_scheduler(), decode](std::string& stored) {
              return std::execution::schedule(scheduler)
                  | std::execution::then([text = std::string_view{stored}, decode] {
                        return decode(text);
                    });
          });
}
```

In a stoppable receiver environment, this sender has `set_value_t(std::expected<double, std::errc>)`, `set_error_t(std::exception_ptr)`, and `set_stopped_t()`. Decoding failure inside `expected` uses the value channel. A thrown decoder exception uses the error channel, and a stop requested before the run loop executes the queued operation can use the stopped channel. An unstoppable environment omits that last signature. `just` completes synchronously during `start`, then `let_value` retains the string while the queued child borrows it. The connected operation and run loop must survive completion. A `std::jthread` destructor can request stop and join. Joining on the only thread that can service the worker's outstanding request deadlocks. [Let adaptors](https://eel.is/c++draft/exec.let), [Then](https://eel.is/c++draft/exec.then), [Run loop](https://eel.is/c++draft/exec.run.loop), [Joining threads](https://eel.is/c++draft/thread.jthread.class).

P4453R1 gives `execution::task` a way to obtain a separately supplied scheduler allocator through `get_scheduler_allocator(env)`, with fallback to the environment's `get_allocator` query. When the environment already supplies the correct scheduler type, the task directly initializes it from that object. Erasing a scheduler, allocating a coroutine frame, and allocating a scheduler backend's internal state remain distinct allocation sites. The frame allocation protocol uses the coroutine's allocator argument convention. Backend storage and its replacement interface have their own contract. The `std::execution` example uses revised draft names. NVIDIA stdexec offers an independent implementation with its own revision and namespace, while libc++ tracks the standard sender framework as incomplete. [Task allocator revision](https://wg21.link/P4453R1), [Parallel scheduler replacement](https://wg21.link/P2079R10), [NVIDIA stdexec](https://github.com/NVIDIA/stdexec), [libc++ C++26 status](https://libcxx.llvm.org/Status/Cxx26.html).

Acquire/release publication and memory reclamation answer different questions. An acquire load observing a release publication gets the required happens-before relationship for preceding initialization. A stop request through `std::stop_token` leaves already issued borrows live until their protocol returns them. Shared ownership can keep a snapshot alive, while separately mutable pointees still need synchronization. Hazard pointers couple a reader's candidate observation to a protection record so unlinking and destruction can proceed separately. Read-copy update delays reclamation across a grace period for preexisting readers. A caller that needs a resource retired with its container needs an explicit reclamation boundary, such as the C++29 hazard-pointer cohort. [Atomic ordering](https://eel.is/c++draft/atomics.order), [Safe reclamation](https://eel.is/c++draft/saferecl), [Synchronous hazard-pointer reclamation](https://wg21.link/P3427R9).

## [09]-[MODULES_AND_ABI]

A module interface exports declarations. Named module attachment affects reachability and linkage. `module;` starts a global module fragment for textual dependencies and macro configuration. `export import` re-exports an interface. Interface and implementation partitions belong to the same named module and have distinct visibility rules. A private module fragment requires a primary interface that is the only unit of that module. Header units retain specified macro import behavior and differ from named modules. Clang module maps specify the separate Clang modules extension. [Standard module grammar and linkage](https://eel.is/c++draft/module), [Clang standard modules](https://clang.llvm.org/docs/StandardCPlusPlusModules.html), [Clang module maps](https://clang.llvm.org/docs/Modules.html).

The scanner orders BMI producers before dependent compilations. Compiler-specific BMI and object code can be separate artifacts, and `import std;` needs support from the compiler, library, and build graph. Exporting `Samples` makes its interface reachable while class layout, inline members, allocator arguments, and symbol visibility still affect binary clients. Pimpl can hide implementation layout, while the public vtable, allocator, exception policy, and lifetime protocol remain part of the ABI. [CMake module scanning](https://cmake.org/cmake/help/latest/manual/cmake-cxxmodules.7.html), [Itanium ABI](https://itanium-cxx-abi.github.io/cxx-abi/abi.html), [libc++ ABI guarantees](https://libcxx.llvm.org/ABIGuarantees.html).

For a stable plugin boundary, a C-linkage entry function can return a sized, versioned record of function pointers and an opaque context with its own disposer. A producer can extend the record after the agreed prefix. Each side respects the negotiated layout and lifetime, and releases native allocations through the side that created them. `extern "C"` supplies language linkage. A signature using that linkage can still use C++ types. Portable data layout, exception behavior, and allocation strategy are separate ABI decisions. [Language linkage](https://eel.is/c++draft/dcl.link), [Itanium ABI data layout](https://itanium-cxx-abi.github.io/cxx-abi/abi.html#layout).

## [10]-[ATTRIBUTES_AND_DIAGNOSTICS]

| [INDEX] | [DECLARATION_OR_FLAG]                                                                     | [EFFECT]                                                                                                                                                                                                               |
| :-----: | :---------------------------------------------------------------------------------------- | :--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
|  [01]   | `[[nodiscard("reason")]]`                                                                 | Requests a diagnostic on eligible discarded results, including designated types returned by value                                                                                                                      |
|  [02]   | `[[assume(condition)]]`                                                                   | Permits optimizer reasoning from a stated condition. The operand is unevaluated, and reaching a false assumption has undefined behavior                                                                                |
|  [03]   | `[[likely]]`, `[[unlikely]]`                                                              | Provide relative likelihood information on statements and labels. CFG and profile treatment remain implementation choices                                                                                              |
|  [04]   | `[[indeterminate]]`                                                                       | C++26 makes the initial bytes of applicable automatic storage indeterminate instead of erroneous. A read still follows the corresponding uninitialized-value rules                                                     |
|  [05]   | `[[clang::lifetimebound]]`                                                                | Records a result or constructed object's lifetime dependence on a parameter or receiver for diagnostic use                                                                                                             |
|  [06]   | `[[clang::lifetime_capture_by(...)]]`, `[[clang::noescape]]`                              | Communicate retention by an identified recipient or promise a pointer argument does not escape                                                                                                                         |
|  [07]   | `-Wlifetime-safety-permissive`                                                            | Enables the high-confidence subset of Clang's intra-procedural analysis. Experimental invalidation and destructor-use diagnostics have separate flags                                                                  |
|  [08]   | `[[clang::nonblocking]]`, `[[clang::nonallocating]]`                                      | Qualify function effect assertions for analysis under `-Wfunction-effects`. Indirect calls need a function type carrying sufficient evidence                                                                           |
|  [09]   | `capability`, `scoped_lockable`, `requires_capability`, `guarded_by`                      | Clang models acquisition, release, guarding, and required dynamic capabilities under `-Wthread-safety`                                                                                                                 |
|  [10]   | `[[clang::trivial_abi]]`                                                                  | Allows alternative calling convention and destructor responsibilities for eligible records, changing the ABI boundary                                                                                                  |
|  [11]   | `[[clang::matrix_type(R, C)]]`, `-fenable-matrix`                                         | Clang's fixed-shape matrix type and the flag for its native language extension                                                                                                                                         |
|  [12]   | `__has_extension(cxx_type_aware_allocators)`                                              | Clang exposes support for P2719-style type-aware allocation, with `std::type_identity<T>` leading the size and alignment arguments. Constrained allocation and matching deallocation participate in overload selection |
|  [13]   | `-Rpass=loop-vectorize`, `-Rpass-missed=loop-vectorize`, `-Rpass-analysis=loop-vectorize` | Clang reports vectorizer decisions, candidate failures, and explanatory observations                                                                                                                                   |
|  [14]   | `-ffp-contract=…`, `-ffast-math`                                                          | Control floating contraction and broader algebraic permissions. Fused and reassociated arithmetic can change value and exception semantics                                                                             |

`Samples::view` annotates the receiver to let Clang diagnose some escaping spans, while vector growth can still invalidate a successful borrow. Function effect evidence belongs on the function type when analysis crosses an indirect call. Wrapper construction and capture destruction remain separate operations. [Standard attributes](https://eel.is/c++draft/dcl.attr), [Clang attributes](https://clang.llvm.org/docs/AttributeReference.html), [Lifetime safety](https://clang.llvm.org/docs/LifetimeSafety.html), [Function effects](https://clang.llvm.org/docs/FunctionEffectAnalysis.html), [Thread safety](https://clang.llvm.org/docs/ThreadSafetyAnalysis.html), [Clang matrix types](https://clang.llvm.org/docs/MatrixTypes.html), [Type-aware allocation](https://clang.llvm.org/docs/CXXTypeAwareAllocators.html), [Clang user manual](https://clang.llvm.org/docs/UsersManual.html).

Trunk Clang documents `__builtin_sort_pack` and `__builtin_dedup_pack` for synthesizing canonical type sets in templates. The deduplicator preserves first occurrence, while sorting uses Clang's `__builtin_type_order`. Use the resulting pack where its implementation supports expansion, such as a template argument list or base specifiers. A type set can normalize a purely internal cache key. Reindexing variant alternatives or a serialized discriminant changes an externally observable identity, and compiler ordering is an unsuitable persistence format. `__builtin_structured_binding_size(T)` finds the decomposition arity in substitution contexts. A tuple-like type can report its arity through `tuple_size` while still failing the actual `tuple_element` or `get` protocol. [Clang builtin type aliases and trait primitives](https://clang.llvm.org/docs/LanguageExtensions.html#builtin-type-aliases), [Clang trunk release notes](https://clang.llvm.org/docs/ReleaseNotes.html).

## [11]-[CPP_26]

ISO/IEC 14882:2024 remains the published C++23 edition. The first C++26 DIS ballot failed in October 2026. Búzios motions produced Version 2, and N5067 called a virtual plenary for 18 December. The December editor's report distinguishes its changes from motions applied solely to N5070, the C++29 working draft. The revised DIS advances `__cplusplus` from `202603L` to `202611L`. [Ballot report](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2026/n5069.pdf), [Plenary notice](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2026/n5067.pdf), [N5071](https://open-std.org/JTC1/SC22/WG21/docs/papers/2026/n5071.html).

| [INDEX] | [CHANGE_IN_DIS_VERSION_2]     | [PRACTICAL_CONSEQUENCE]                                                                                                                                                                                                                            |
| :-----: | :---------------------------- | :------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
|  [01]   | P4451R2 always-enforced label | `pre<std::contracts::controls::enforced>(condition)`, `post<std::contracts::controls::enforced>(result : condition)`, and `contract_assert<std::contracts::controls::enforced>(condition);` use an ordinary-lookup, nondependent control specifier |
|  [02]   | P4488R0 issues 3241 and 3242  | Revises static-storage side-effect wording and states the exact-overlap and same-type requirements for reading an overlapping object in an assignment. [Core issue resolutions](https://wg21.link/P4488R0)                                         |

Version 2 also adopts P4453R1 scheduler allocation, P3861R1 structural library types, and P4466R2 transparent using-declarations. Contracts support ignore, observe, enforce, and quick-enforce. Observe can continue after the handler returns. Enforce terminates after the handler and quick-enforce terminates without calling it. An always-enforced assertion needs `<contracts>` or `import std;` and selects terminating semantics, subject to the specified constant-initializability exception. `__cpp_contracts` identifies baseline contracts (`202502L`), revised DIS (`202611L`), and C++29 virtual contracts (`202612L`). GCC 16 supplies the baseline under `-fcontracts` with `-fcontract-evaluation-semantic=`. GCC 17 implements the enforced label. Clang's tracker lists both papers open. Generalized source controls remain proposed. [N5071](https://open-std.org/JTC1/SC22/WG21/docs/papers/2026/n5071.html), [Contracts](https://wg21.link/P2900R14), [Enforced control](https://wg21.link/P4451R2), [Generalized controls](https://wg21.link/P3400R5), [Virtual contracts](https://wg21.link/P3097R3), [GCC 16.2 dialect options](https://gcc.gnu.org/onlinedocs/gcc-16.2.0/gcc/C_002b_002b-Dialect-Options.html), [GCC status](https://gcc.gnu.org/projects/cxx-status.html), [Clang status](https://clang.llvm.org/cxx_status.html).

## [12]-[CPP_29]

| [INDEX] | [ADOPTED_MOTION]                                          | [DESIGN_AND_AVAILABILITY]                                                                                                                                                                                                                                                                                          |
| :-----: | :-------------------------------------------------------- | :----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
|  [01]   | `outer: for (…)` with `break outer;` or `continue outer;` | Selects an enclosing statement and can transfer from a nested expansion to an outer loop. GCC 17 reports support. Clang 24 reports partial support with limits on duplicate labels in a function and labels in expansion statements. [P3568R4](https://wg21.link/P3568R4)                                          |
|  [02]   | Deduced return types for defaulted operators              | `decltype(auto) operator=(const Value&) = default;` deduces `Value&`. `auto` can deduce the result of defaulted equality, and synthesized assignment retains its required return contract. GCC and Clang list the paper unimplemented. [P2952R5](https://wg21.link/P2952R5)                                        |
|  [03]   | `0o…` and `0O…` octal prefix                              | Explicit octal spelling joins the existing leading-zero form. GCC 17 tracks `__cpp_0o_octals >= 202611L`. Clang 24 lists no support. [P0085R5](https://wg21.link/P0085R5)                                                                                                                                          |
|  [04]   | `std::ranges::any_view`                                   | C++29 chooses the erased range's traversal category, copyability, sizing, borrowability, reference, rvalue reference, and difference type at its public boundary. A caller asking for random access cannot supply an input-only source. libc++ tracks it as open. [P3411R7](https://wg21.link/P3411R7)             |
|  [05]   | `views::slice`                                            | Half-open slicing expressed through `drop` and `take` with the applicable specialization paths and clamping behavior. libc++ tracks it as open. [P3216R6](https://wg21.link/P3216R6)                                                                                                                               |
|  [06]   | `optional::get_ptr`                                       | Returns the address of a held value or bound referent, or null for absence. For owning optional, the pointer follows the contained object's lifetime. libc++ 24 development records completion. [P4189R0](https://wg21.link/P4189R0)                                                                               |
|  [07]   | Hazard pointer cohorts                                    | `retire_to_cohort` associates retirement with a reclamation boundary. The cohort destructor waits through its specified reclamation protocol, so a deleter can depend on a resource that outlives the cohort. libc++ tracks it as open. [P3427R9](https://wg21.link/P3427R9)                                       |
|  [08]   | `transform_sender` wording for `let_*`                    | Simplifies how sender constructors expose children for destructuring while controlling operation-state ownership. P4354R0 removes the need for the interim dummy-tag transformation strategy. libc++ tracks it as open. [P4354R0](https://wg21.link/P4354R0)                                                       |
|  [09]   | `std::clmul` and widening carry-less product              | The scalar operation computes the low part of the polynomial product over binary coefficients. The widening operation exposes both parts. Useful for binary prefix parity and bit interleaving. libc++ 24 tracks scalar work as implemented and SIMD overloads as incomplete. [P3642R8](https://wg21.link/P3642R8) |

Brno's template-name pack indexing selects a template before supplying its arguments. Clang 24 partially supports P3670R4 with mangling incomplete. GCC lists it unimplemented. `{ invoke() } noexcept(RequireNoThrow) -> std::same_as<Result>;` makes the exception guarantee a conditional compound requirement, implemented in GCC 17. P4101R1 constrains consteval-only values, permitting suitable held values of reflection-capable types and changing when immediate dispatch escalates. GCC 17 implements the defect report. Both P3822R2 and P4101R1 remain open in upstream Clang. [Template-name indexing](https://wg21.link/P3670R4), [Conditional requirements](https://wg21.link/P3822R2), [Consteval-only values](https://wg21.link/P4101R1), [GCC C++29 status](https://gcc.gnu.org/projects/cxx-status.html#cxx29), [Clang C++2d status](https://clang.llvm.org/cxx_status.html#cxx2d).

Brno also adopted designated initialization of bases, defaulted postfix increment and decrement, revised defaulted assignment restrictions, and promise types with both `return_value` and `return_void` when the coroutine's return form satisfies the corresponding rule. Pointer provenance, invalid pointer operations, and pointer values after lifetime end received separate defect reports. [Designated bases](https://wg21.link/P2287R6), [Defaulted postfix](https://wg21.link/P3668R4), [Defaulted assignment](https://wg21.link/P2953R5), [Promise return operations](https://wg21.link/P3950R1), [Provenance](https://wg21.link/P2434R5), [Invalid pointer operations](https://wg21.link/P3347R6), [Lifetime-end pointers](https://wg21.link/P2414R12).

`match` and `case` remain proposed in P2688R6. Relocation work after P3920R0 still considers different lifetime and layout models. Defect reports in C++29 can affect earlier language modes even when adopted draft features require the new mode. [Pattern matching](https://wg21.link/P2688R6), [Relocation](https://wg21.link/P4197R0), [Búzios motions](https://open-std.org/JTC1/SC22/WG21/docs/papers/2026/n5071.html), [libc++ C++29 status](https://libcxx.llvm.org/Status/Cxx29.html).

## [13]-[TOOLCHAIN_AVAILABILITY]

December releases include LLVM 23.1.8, Xcode 27.3, GCC 16.2, and Visual Studio 2026 18.12 with MSVC Build Tools 14.52. LLVM 24 and GCC 17 are development series. Library availability depends on the headers, configuration, and linked runtime. Select preview dialects and use the feature's `__cpp_*` or `__cpp_lib_*` revision. `<version>` supplies library feature tests, and individual headers expose their specified macros. MSVC `/Zc:__cplusplus` requests a conforming language macro. `_MSVC_LANG` reports the selected mode. [LLVM 23.1.8](https://github.com/llvm/llvm-project/releases/tag/llvmorg-23.1.8), [Xcode 27.3](https://developer.apple.com/news/releases/release-20261214h), [GCC 16](https://gcc.gnu.org/gcc-16/), [Visual Studio notes](https://learn.microsoft.com/visualstudio/releases/), [MSVC language macro](https://learn.microsoft.com/cpp/build/reference/zc-cplusplus), [SD-6](https://isocpp.org/std/standing-documents/sd-6-sg10-feature-test-recommendations).

| [INDEX] | [MODE_OR_IMPLEMENTATION]                   | [FEATURE_SCOPE]                                                                                                                                                                                                                    |
| :-----: | :----------------------------------------- | :--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
|  [01]   | GCC 16.2 with `-std=c++26 -freflection`    | Released P2996-family reflection and expansion statements. Some cleanup revisions and revised using-declarator support first appear in GCC 17 development                                                                          |
|  [02]   | Clang `-std=c++2c`                         | Pack indexing in 19, structured-binding packs and conditions in 21, expansion statements in 23 with iterating form incomplete. No upstream P2996 baseline is listed                                                                |
|  [03]   | Clang 24 development                       | `#embed` in C++26 mode, constexpr virtual inheritance, consume ordering changes, and P3861R1 frontend support. The accompanying libc++ P3861R1 row is still open                                                                   |
|  [04]   | Apple Clang and Xcode libc++               | Apple publishes a separate support table. Pack indexing is listed from Xcode 16.3 and binding packs from 26.4. ABI and API availability are tied to Apple's library and deployment target                                          |
|  [05]   | GCC 17 `-std=c++29` and Clang `-std=c++2d` | Partial C++29 implementations. GCC 17 documents `bit_reverse` and `bit_expand` in its library and C++26 support for `start_lifetime` and constexpr `format`. [GCC 17 development changes](https://gcc.gnu.org/gcc-17/changes.html) |
|  [06]   | MSVC `/std:c++latest`                      | Enables implemented preview changes, with further flags for particular features such as `/Zc:cmath` for much of C++26 constexpr `<cmath>` in 14.52                                                                                 |
|  [07]   | Bloomberg reflection fork                  | Independent experimental Clang baseline with its own paper revisions and installation instructions                                                                                                                                 |
|  [08]   | libc++ `-fexperimental-library`            | Selects exposed experimental components, including trunk `<rcu>`. Header access, linked code, and compatibility across releases follow the library's experimental policy                                                           |

[GCC language status](https://gcc.gnu.org/projects/cxx-status.html), [Clang language status](https://clang.llvm.org/cxx_status.html), [Apple implementation table](https://developer.apple.com/xcode/cpp/), [MSVC conformance](https://learn.microsoft.com/cpp/overview/visual-cpp-language-conformance), [MSVC 14.52 changes](https://learn.microsoft.com/en-us/cpp/overview/what-s-new-for-msvc?view=msvc-180), [Bloomberg reflection implementation](https://github.com/bloomberg/clang-p2996), [libc++ experimental library policy](https://libcxx.llvm.org/UserDocumentation.html#experimental-features).

| [INDEX] | [LIBRARY_CAPABILITY]                               | [STATUS_AND_INTERFACE]                                                                                                                                                                            |
| :-----: | :------------------------------------------------- | :------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
|  [01]   | `optional<T&>`, `__cpp_lib_optional_range_support` | Reference assignment rebinds. GCC 16 and libc++ 22 list optional references. libc++ 22 makes iteration experimental                                                                               |
|  [02]   | `function_ref` and `copyable_function`             | GCC 16 lists both. libc++ records `function_ref` complete for 24 and `copyable_function` open                                                                                                     |
|  [03]   | `inplace_vector`, `indirect`, `polymorphic`        | GCC 16 lists experimental implementations. libc++ tracks them as open                                                                                                                             |
|  [04]   | `hive` and `linalg`                                | Adopted C++26 facilities with open libc++ implementation work                                                                                                                                     |
|  [05]   | `__cpp_lib_ranges_concat`, `views::cache_latest`   | libc++ 23 lists concat complete. `cache_latest` remains open                                                                                                                                      |
|  [06]   | `span::at`, `saturating_add`, `dynamic_format`     | Bounded access, saturation, and an explicit runtime format-string path. libc++ 23 records the C++26 saturation and format renames. Earlier implementations can use `add_sat` and `runtime_format` |
|  [07]   | `submdspan`, `std::cw<V>`, `std::simd`             | GCC 16 lists experimental support. Revised `range_slice` and `extent_slice` require the applicable P3982 revision                                                                                 |
|  [08]   | `view_interface::at()`                             | Implemented in libc++ 24 development                                                                                                                                                              |
|  [09]   | `std::execution` and hazard pointers               | Adopted C++26 facilities with open libc++ implementation work                                                                                                                                     |
|  [10]   | `<rcu>`                                            | libc++ 24 development lists experimental support under `-fexperimental-library`                                                                                                                   |

[GCC 16 library changes](https://gcc.gnu.org/gcc-16/changes.html), [libc++ C++26 tracker](https://libcxx.llvm.org/Status/Cxx26.html), [libc++ C++29 tracker](https://libcxx.llvm.org/Status/Cxx29.html), [Saturation rename](https://wg21.link/P4052R0), [Dynamic format](https://wg21.link/P3953R3), [Constant wrapper](https://eel.is/c++draft/const.wrap.class), [C++26 slicing forms](https://wg21.link/P3982R2).
