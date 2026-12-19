# C++

## Lambda captures and callable grammar

A lambda's closure type can carry bound values, borrow a surrounding frame, expose a templated call protocol, or have no local state. Reference capture follows the identity of the captured entity. Capturing by value copies or moves a representation, which can itself be a pointer, span, reference wrapper, or coroutine handle with external lifetime. Neither capture default states whether the closure escapes.

| Form | Semantic consequence |
|---|---|
| `[]` | Empty capture list. Captureless eligible lambdas can convert to a function pointer and closure types with an empty capture list can be structural |
| `[&]` | Implicit reference capture where required. The closure is tied to validity of each captured entity; no ownership transfer occurs |
| `[=]` | Implicit copy capture where required. Implicit capture of `this` under this default is deprecated |
| `[&, key]` | Default reference capture with a copied `key` exception |
| `[=, &cache]` | Default copy capture with explicit borrowing of `cache` |
| `[this]` | Captures the pointer to the existing object |
| `[*this]` | Captures a copy of the object referred to by `this`, subject to its copy semantics |
| `[owned = std::move(value)]` | Init-capture deduces and initializes a closure member from an expression in the enclosing context |
| `[&part = state.member]` | Reference init-capture borrows a selected subobject |
| `[...held = std::forward<T>(input)]` | Pack init-capture gives independent stored representations for pack elements |
| `[&...held = input]` | Reference init-capture pack retains a pack of borrows |
| `[value...]` | Pack expansion of simple captures when `value` names a pack |
| `[]<class T>(T&& x)` | Lambda with an explicit template parameter list and a forwarding reference |
| `[](auto&& x)` | Abbreviated generic call operator; a template parameter is invented for the placeholder |
| `[]<class T> requires C<T> (T x) requires D<T>` | Template-head and trailing requirements constrain the call operator |
| `[state]() mutable` | Nonconst implicit object call operator permits changing the captured copy |
| `[](this auto&& self, auto&& input)` | Explicit object parameter binds the closure's category and can name the closure for recursion |
| `[](auto x) static` | C++23 static call operator, with no captures or object parameter |
| `[]() constexpr` | Explicitly permits constant evaluation when invocation satisfies the evaluator's conditions |
| `[]() consteval` | Immediate call operator. Escaping a pointer to an immediate function is subject to constant-evaluation restrictions |
| `[] [[nodiscard]] (auto x)` | Front attribute appertains to the call operator declaration |
| `[]() noexcept -> decltype(auto)` | Exception specification and expression-preserving return deduction |
| `noexcept(noexcept(operation(args...)))` | Conditional exception specification follows the chosen invocation expression |

For a generic closure, explicit template parameters precede invented parameters for any `auto` placeholders. Lambda grammar places front attributes before the declarator and supports back attributes appertaining to the function type at their designated position. A captured lambda cannot declare `static`. A lambda with an explicit object parameter cannot use `mutable`; the parameter's qualification expresses receiver mutability. Captureless conversion to function pointer is restricted when an explicit object parameter is present. Generic lambdas have a conversion function template under eligible conditions. A copy-captured reference variable gives the closure a copy of the referenced object in the applicable simple-capture case, while a reference init-capture keeps the borrow. [Lambda grammar and captures](https://eel.is/c++draft/expr.prim.lambda), [Explicit object parameters](https://wg21.link/P0847R7), [Static call operators](https://wg21.link/P1169R4).

```cpp
#include <functional>
#include <utility>

template<class... Input>
auto bind_values(Input&&... input) {
    return [...bound = std::forward<Input>(input)]
        <class F>(this auto&& self, F&& operation) -> decltype(auto)
        requires requires {
            std::invoke(std::forward<F>(operation),
                        std::forward_like<decltype(self)>(bound)...);
        }
    {
        return std::invoke(std::forward<F>(operation),
                           std::forward_like<decltype(self)>(bound)...);
    };
}
```

An lvalue binder exposes stored elements as lvalues, permitting repeat use when the operation accepts them. An rvalue binder can move elements into a consuming operation. A move-only object supplied as an lvalue cannot be copied into the init-capture, so the caller needs a deliberate borrow or move. The result can still dangle if an operation returns a reference into a temporary binder. A consuming wrapper can instead forbid reference results on its rvalue overload. For a callback queue, decide whether only the first invocation may consume the values. The value category makes an invocation possible and does not impose a one-shot state transition by itself. [Lambda closure rules](https://eel.is/c++draft/expr.prim.lambda.closure), [`forward_like`](https://eel.is/c++draft/forward).

## Template selection and staged data

Class template **partial specialization** decomposes representation. Function template **overloading** selects a behavior. An explicit specialization of a function template supplies one definition of an existing template specialization and does not introduce an independently preferred overload. An alias template cannot itself be partially specialized. A class or variable template is the normal ownership point for a specialization family. [Partial specialization](https://eel.is/c++draft/temp.spec.partial), [Explicit specialization](https://eel.is/c++draft/temp.expl.spec).

```cpp
#include <cstddef>
#include <span>
#include <type_traits>

template<class View>
struct ExtentKind;

template<class Element, std::size_t Extent>
struct ExtentKind<std::span<Element, Extent>> {
    static constexpr bool structural = Extent != std::dynamic_extent;
};

template<class View>
concept FixedExtent = ExtentKind<std::remove_cvref_t<View>>::structural;

template<class View>
concept SmallFixedExtent = FixedExtent<View> && (std::remove_cvref_t<View>::extent <= 8);
```

A kernel constrained by `SmallFixedExtent` subsumes one constrained by `FixedExtent` because normalization refers to the same concept definition and mapping. The partial specialization extracts a property from an entire representation family and a separate concept decides applicability. If fixed and dynamic spans implement one algebra, specialized implementations can optimize the fixed case without requiring callers to name an unrolling branch. `if constexpr` inside a template can discard a dependent implementation branch. An overload is preferable when the choice also affects signature viability, return type, exception guarantee, or diagnostics. [Constraint atomic identity](https://eel.is/c++draft/temp.constr.atomic), [Constraint ordering](https://eel.is/c++draft/temp.constr.order), [Selection statements](https://eel.is/c++draft/stmt.select).

| Mechanism | Consequence |
|---|---|
| Constant template parameter | Specialization parameter whose value can encode a static shape, callable, policy, or structural record |
| Structural type | Governs eligible class template parameter values and their specialization identity |
| Template parameter object | Constant object denoted by a class-type constant template parameter |
| Template argument equivalence | Determines when argument values denote the same specialization. It need not track a user-defined equality operator |
| Constant-evaluated schema | Immediate computation can derive offsets or lookup tables and publish their results to the runtime representation |
| `if consteval` | Selects a branch under manifest constant evaluation and permits immediate-function use in the constant branch |
| Immediate function escalation | A specialization or lambda call operator can become immediate under the language rules for immediate-escalating expressions |
| Explicit instantiation declaration | `extern template` suppresses eligible implicit instantiation in consumers while the definition is provided elsewhere |
| Deduced class type placeholder | CTAD selects a deduction guide before the resulting specialization is initialized |
| Template-template parameter | Accepts a template family rather than one instantiation. Matching checks parameter kind and constraints under its rules |
| Concept and variable-template template parameters | C++26 draft P2841 extends accepted template parameter kinds. Check compiler implementation independently |
| Non-deduced context | Argument must be known from another position or explicit selection, as when `std::type_identity_t<T>` blocks deduction from one argument |
| Immediate context | Determines whether an invalid substitution removes a candidate or causes a diagnostic at instantiation |
| `requires requires` | A declaration's requires-clause uses a requires-expression as its constraint |
| Fold-expanded constraint | C++26 normalizes pack-expanded constraints under rules that can order overloads independently of pre-C++26 behavior |
| Constraint satisfaction consistency | A constraint's satisfaction for the same arguments must remain consistent. Incomplete-type probes can violate this rule |
| Dependent unqualified lookup | Combining ordinary lookup and ADL at the appropriate points matters for extension through user namespaces |
| `std::type_identity_t` | Preserves a type in a context where one argument should convert after a different argument determines the type |

Keep structural template parameters small and canonical. If a constant template key includes filler, incidental representation, or an address from an unstable source, semantically equivalent policies can select different specializations. Staging a schema into a native table can amortize runtime startup, but instantiating all combinations of independently variable policies can expand compile time and instruction footprint. Reflect once per schema, specialize only per kernel-relevant shape, and leave genuinely runtime data in values. [Template parameter and argument rules](https://eel.is/c++draft/temp.param), [Template argument equivalence](https://eel.is/c++draft/temp.type), [Type and value deduction](https://eel.is/c++draft/temp.deduct.type), [C++26 template-template parameter extensions](https://wg21.link/P2841R7).

## Dispatch pressure and specialization

**Constrained customization** varies how a caller supplies an operation. **Policy specialization** varies the implementation selected once. **Type erasure** reduces how much the caller knows about either choice. Their interaction determines whether a program extends by adding implementations, operators, or representations.

```cpp
#include <algorithm>
#include <concepts>
#include <cstddef>
#include <ranges>
#include <span>

struct Interleaved {};
struct Planar {};

struct InterleavedView {
    std::span<const float> xy;
};

struct PlanarView {
    std::span<const float> x;
    std::span<const float> y;
};

template<class Layout>
struct ChannelAccess;

template<>
struct ChannelAccess<Interleaved> {
    static constexpr auto x(InterleavedView view, std::size_t index) noexcept -> float {
        return view.xy[index * 2];
    }
};

template<>
struct ChannelAccess<Planar> {
    static constexpr auto x(PlanarView view, std::size_t index) noexcept -> float {
        return view.x[index];
    }
};

template<class Layout, class View>
    requires requires(View view, std::size_t index) {
        { ChannelAccess<Layout>::x(view, index) } noexcept -> std::same_as<float>;
    }
constexpr auto x_energy_kernel(View view, std::size_t count) -> double {
    const auto energy = std::views::iota(std::size_t{0}, count)
        | std::views::transform([view](std::size_t index) {
              const double x = ChannelAccess<Layout>::x(view, index);
              return x * x;
          });
    return std::ranges::fold_left(energy, 0.0, [](double sum, double value) {
        return sum + value;
    });
}
```

A variant holding `InterleavedView` or `PlanarView` can visit once and call a layout-specific kernel. Placing the visit inside the element operation makes dispatch proportional to count and obscures stride from optimization. The representation also determines when bounds can be proved. In the two examples both layouts must cover `count` elements, with two scalars per interleaved position. A layout-specific factory or an `mdspan` mapping can own those invariants, so callers never pass a count independent of the view. With overlapping channels, in-place transforms also need a contract about writability and aliasing. [Multidimensional span](https://eel.is/c++draft/mdspan), [Variant visitation](https://eel.is/c++draft/variant.visit).

| Mechanism | Where the design varies |
|---|---|
| Customization point object | One protocol owns candidate selection and fallback, including ADL or member invocation where specified |
| Hidden friend | Associated types own unqualified operation discovery through ADL |
| Policy parameter | Call site selects the reusable behavior explicitly, with no implicit lookup requirement |
| `std::mdspan` accessor policy | Changes how a mapped offset accesses its data handle |
| `std::mdspan` layout mapping | Changes how multidimensional indices map into the linear offset domain |
| Constraint subsumption | Related overloads order through shared atomic constraints, not logical equivalence of independent expressions |
| Closed variant | A dispatcher owns the complete set of admissible representations |
| Open type erasure | Independent models satisfy the erased protocol without changing the boundary's type |
| Explicit instantiation | Restricts selected specializations to declared translation-unit owners |
| `decltype(auto)` | A delegating adapter can preserve proxy or reference semantics, including an unwanted borrow |
| `std::forward_like` | Applies receiver qualification and category when an explicit-object accessor forwards another member |
| Multidimensional `operator[]` | C++23 indexing protocol can address multiple typed coordinates directly |

A stable byte-format policy and a platform-local layout are independently variable. Choosing one template parameter that encodes both creates a Cartesian product of instantiations and usually pushes foreign format decisions into the hot loop. Decode or negotiate the representation once, bind an accessor policy, and expose one kernel specialization per actual storage strategy. Overload resolution only orders genuinely shared constraints. Repeating equivalent requires-expressions on independent overloads can lose subsumption and make one case ambiguous. [Constraint normalization](https://eel.is/c++draft/temp.constr.normal), [Constraint ordering](https://eel.is/c++draft/temp.constr.order), [Clang standard support](https://clang.llvm.org/cxx_status.html).

## Polymorphic callable representations

Polymorphism decides when the implementation is selected and which choices can be added later. A project can combine several kinds. A generic input range can feed a visitor over four fixed rendering commands. One arm can call a type-erased telemetry sink supplied by a plugin. The loop, command family, and sink each place extensibility at a different boundary.

| Kind | Selection and growth |
|---|---|
| Constrained function template | Select at compilation. New input types work if they model the concept |
| Overload set and tag dispatch | Choose from visible overloads. A type or constant tag selects a policy |
| `std::variant` and visitor | Dispatch at runtime over a closed set of alternatives. New operations can be separate visitors |
| Virtual interface | Dispatch at runtime over open implementations. The declared virtual operations form the interface |
| Type erasure | Capture any model under an interface and hide its concrete type. State storage and copy semantics explicitly |

A concept should describe the reusable operation. Prefer `std::ranges::input_range` when you consume once, `forward_range` when you traverse more than once, and an additional callable or projection constraint for what the algorithm actually invokes. Reuse a named concept when overloads must order by **subsumption**. Equivalent-looking constraints can normalize to different atomic constraints when written separately. A requires-expression catches invalid substitution in a dependent immediate context. An unconstrained body with a failing expression can still produce an instantiation error. [Constraint normalization](https://eel.is/c++draft/temp.constr.normal), [Constraint ordering](https://eel.is/c++draft/temp.constr.order).

### Callable adaptors and result categories

```cpp
#include <concepts>
#include <functional>
#include <type_traits>
#include <utility>

template<class Operation, class Observer>
auto observed(Operation operation, Observer observer) {
    return [operation = std::move(operation),
            observer = std::move(observer)]<class Input>(Input&& input) mutable
        requires std::invocable<Operation&, Input> &&
                 std::is_object_v<std::decay_t<std::invoke_result_t<Operation&, Input>>> &&
                 std::constructible_from<std::decay_t<std::invoke_result_t<Operation&, Input>>,
                                         std::invoke_result_t<Operation&, Input>> &&
                 std::invocable<Observer&,
                     const std::decay_t<std::invoke_result_t<Operation&, Input>>&>
    {
        auto result = std::invoke(operation, std::forward<Input>(input));
        std::invoke(observer, std::as_const(result));
        return result;
    };
}
```

Init-captures own the two callable states. The forwarding parameter preserves the incoming category into `operation`. Binding `auto result` gives value-returning semantics, including an intentional copy from a reference result when constructible. The observer sees the stored value as a const lvalue. An immovable prvalue can be initialized directly by guaranteed elision, but the constraint deliberately demands constructibility because returning the named local cannot depend on optional NRVO. An overload preserving a reference result needs its own observer and lifetime contract. [C++ closures](https://eel.is/c++draft/expr.prim.lambda.closure), [`std::invoke`](https://eel.is/c++draft/func.invoke), [Copy elision](https://eel.is/c++draft/class.copy.elision).

The observer sees its completed result as a const lvalue. For a reusable public decorator, constrain exactly that contract. The compact requirement shown asks whether the observer accepts the *original expression* from the operation, while the body supplies an observed const lvalue of the value it stored. They differ for a callable accepting only an rvalue and for an operation returning a reference. An implementation can instead express the callable's argument through `std::invoke_result_t`, derive the stored value type from it, and constrain invocation on `const Value&`. Choose explicit overloads when `void` and reference results deserve separate semantics. [C++ closures](https://eel.is/c++draft/expr.prim.lambda.closure), [`std::invoke`](https://eel.is/c++draft/func.invoke).

The observer sees `expected<V, E>` as one value, so it can report both success and declared failure. A thrown exception skips the observer in this formulation. An observer that can throw changes the operation's observable failure behavior. An observer that queues a reference to `result` creates a dangling reference after the call; a queued observer must own what it uses.

### Owning and borrowing callables

| Contract | Candidate |
|---|---|
| Immediate call with statically visible implementation | Constrained template callable |
| Unowned, synchronous callback with a fixed erased signature | C++26 `std::function_ref` where available |
| Stored callback with copyable target | `std::function<R(Args...)>` |
| Stored callback with a move-only capture | C++23 `std::move_only_function<R(Args...)>` where available |
| Context supplied explicitly at a C ABI | Typed function pointer and context pointer with a release or lifetime contract |
| Stored Cocoa callback | Typed block with a `copy` property or another explicit owner |

Type erasure can reduce template instantiations and stabilize source interfaces. It typically adds an indirect call and can allocate for stored values. Small-object handling and ABI details depend on the wrapper and implementation. A virtual call can be devirtualized when optimization proves the receiver. A template can still generate inefficient code or costly compilation. Say which overhead matters and distinguish **code size**, **allocation count**, and **latency**. [Polymorphic function wrappers](https://eel.is/c++draft/func.wrap), [libc++ C++23 status](https://libcxx.llvm.org/Status/Cxx23.html), [libc++ C++26 status](https://libcxx.llvm.org/Status/Cxx26.html).

**Customization point object** means a callable interface with a library-defined customization mechanism. It can enforce constraints and ordering across member, ADL, and fallback operations. A **hidden friend** is declared in a class and ordinarily discovered by argument-dependent lookup. It suits symmetric operations tied to the participating type. A policy parameter suits an algorithm whose variation is chosen explicitly by the caller. Name the axis of variation before selecting any of the three.

## Final encodings and typed kernels

A scalar policy written as one concrete function forces every interpretation to recover its structure from source or to repeat the calculation. A **tagless-final encoding** defines the policy against an algebra. The algebra supplies the representation, and the host compiler preserves type relations among operations. For a change detector, native interpretation produces a fused callable and diagnostic interpretation prints the same decision. A third algebra can build a typed IR for optimization, but the native path does not need to build or traverse that IR.

```cpp
#include <cmath>
#include <format>
#include <string>
#include <string_view>
#include <utility>

struct Pair {
    double previous;
    double current;
};

struct Volts { double value; };
struct Predicate { bool value; };

template<class Unit>
struct ExpressionText {
    std::string value;
};

template<class Unit, class Kernel>
struct ExpressionKernel {
    Kernel kernel;
    auto operator()(const Pair& pair) const -> Unit { return kernel(pair); }
};

struct NativeAlgebra {
    static auto field(double Pair::* member, std::string_view) {
        const auto read = [member](const Pair& row) { return Volts{row.*member}; };
        return ExpressionKernel<Volts, decltype(read)>{read};
    }

    template<class Left, class Right>
    static auto difference(ExpressionKernel<Volts, Left> left,
                           ExpressionKernel<Volts, Right> right) {
        const auto read = [=](const Pair& row) {
            return Volts{left(row).value - right(row).value};
        };
        return ExpressionKernel<Volts, decltype(read)>{read};
    }

    template<class Kernel>
    static auto magnitude_exceeds(ExpressionKernel<Volts, Kernel> expression, Volts limit) {
        const auto evaluate = [=](const Pair& row) {
            return Predicate{std::abs(expression(row).value) > limit.value};
        };
        return ExpressionKernel<Predicate, decltype(evaluate)>{evaluate};
    }
};

struct TextAlgebra {
    static auto field(double Pair::*, std::string_view name) -> ExpressionText<Volts> {
        return {std::string{name}};
    }

    static auto difference(ExpressionText<Volts> left, ExpressionText<Volts> right)
        -> ExpressionText<Volts> {
        return {std::format("({} − {})", left.value, right.value)};
    }

    static auto magnitude_exceeds(ExpressionText<Volts> expression, Volts limit)
        -> ExpressionText<Predicate> {
        return {std::format("abs{} > {} V", expression.value, limit.value)};
    }
};

template<class Algebra>
auto step_change(Volts limit) {
    return Algebra::magnitude_exceeds(
        Algebra::difference(
            Algebra::field(&Pair::current, "current"),
            Algebra::field(&Pair::previous, "previous")),
        limit);
}
```

`step_change<NativeAlgebra>({0.2})({0.1, 0.4})` evaluates true. `step_change<TextAlgebra>({0.2})` produces `abs(current − previous) > 0.2 V`. Native `difference` accepts independently typed kernels with a common unit. `magnitude_exceeds` eliminates that unit into a distinct predicate representation. The diagnostic evaluator cannot accidentally print a predicate as an operand with units. A **deep embedding** stores nodes and permits transformations after construction, including normalization and common-subexpression analysis. A final encoding can interpret directly or build that tree as one interpretation. The shared signature controls which expression families can be formed and how a compiler specializes their evaluation. [C++ templates](https://eel.is/c++draft/temp), [Lambda closure types](https://eel.is/c++draft/expr.prim.lambda.closure).

| Mechanism | Structural choice |
|---|---|
| Tagless-final encoding | Parameterize a program by an algebra that constructs its representation and checks composition |
| Expression template | Keep an expression in a nested type whose evaluation can fuse operations and specialize traversal |
| Deep embedding | Store typed operation nodes so a consumer can inspect, normalize, serialize, or retarget them |
| Multiple interpreters | Derive executable behavior and another representation from the same program declaration |
| Staging | Build or specialize a program in one phase, then execute the resulting kernel under runtime inputs |
| Lazy evaluation | Defer projection or traversal, with explicit capture lifetime and evaluation multiplicity |
| Materialization barrier | Evaluate an expression before assignment when reads can alias writes or reuse makes recomputation expensive |
| Domain-typed intermediate representation | Prevent combining values or effects with incompatible units, layouts, or stages |

The native representation captures children by value. When a query stores borrowed array views inside nodes, assigning a view into overlapping storage can clobber inputs before later lanes read them. Elementwise self-assignment can be safe while a transpose or stencil over the same destination needs a snapshot or a documented overlap operation. Algebraic simplification also requires a domain law. Reassociating floating-point sums can change rounding, exceptions, signed zero, and NaN behavior. An interpreter whose textual output says subtraction and one whose native path silently clamps their differences implement distinct algebras.

## Algebraic states and typestate

The decisive distinction in a queued update is between a **request identity** and the type-level state that has authority to publish it. A late response can carry an entirely valid result from an operation that no longer owns the destination. A pure transition tests identity, derives a command, and chooses the next phase. Interpretation begins after the host commits that phase. This separates scheduling, error reporting, and the state machine's proof obligations.

```cpp
#include <cstdint>
#include <expected>
#include <utility>
#include <variant>

struct Revision { std::uint64_t value; };
struct Cursor { Revision revision; };
struct Ready { Cursor cursor; };
struct Pending { Cursor cursor; Revision request; };
struct LoadError { int code; };
struct Snapshot { Revision revision; };

struct Completion {
    Revision request;
    std::expected<Snapshot, LoadError> outcome;
};

struct Publication { Snapshot snapshot; };
struct Report { LoadError error; };
struct Ignored {};

struct Transition {
    std::variant<Ready, Pending> next;
    std::variant<Ignored, Publication, Report> command;
};

constexpr auto complete(const std::variant<Ready, Pending>& phase,
                        const Completion& completion) -> Transition {
    struct Decide {
        const Completion& completion;

        constexpr auto operator()(Ready current) const -> Transition {
            return {current, Ignored{}};
        }

        constexpr auto operator()(Pending current) const -> Transition {
            return current.request.value != completion.request.value
                ? Transition{current, Ignored{}}
                : completion.outcome
                    ? Transition{Ready{Cursor{completion.outcome->revision}},
                                 Publication{*completion.outcome}}
                    : Transition{Ready{current.cursor}, Report{completion.outcome.error()}};
        }
    };
    return std::visit(Decide{completion}, phase);
}
```

A completion for request 41 against pending request 42 leaves the phase and command untouched except for an explicit `Ignored` command. A successful matching completion advances the cursor and returns the new snapshot to publish. A failure for 42 derives a new ready phase with the previous cursor. Being in `Ready` also makes duplicate completion `Ignored`. If a pending state needs cancellation, add a cancellation event to the same transition relation and make its effect explicit. The identifier allocator must prevent reuse while a delayed completion can still exist. A generation scoped to an owning instance or a unique request capability can establish that law.

A phase variant makes dynamic state explicit and requires a visitor invocable with all alternatives. Implicit conversions or generic catch-alls can weaken change detection when a new alternative is added. A typed (source × event) visitor requires every relevant combination at compile time. A capability design can carry `PreparedJob::start() &&` and `RunningJob::finish() &&` independently of dynamic state, with a once-owned operation token transferred into the result. C++ consumption through rvalue qualification still permits later expressions naming a moved-from object. A separate validity or one-shot ownership contract governs those expressions. [C++ variant visitation](https://eel.is/c++draft/variant.visit), [C++ explicit object parameters](https://wg21.link/P0847R7).

| Form | Design axis |
|---|---|
| Sum of products | Distinct state cases contain independent invariants and case-specific fields |
| Product of sums | Independent sources of uncertainty remain separate when their combinations are meaningful |
| Typestate | A call changes the set of operations statically available on its result |
| Capability object | Possession of an owned value expresses authority to perform an operation |
| Algebraic command | Pure transition records effects as data so scheduling and replay can share the decision |
| Generational handle | Stable logical identity distinguishes a reused slot from an obsolete reference |
| Versioned snapshot | A read model carries the source revision that defines its coherence |
| Volatile external identity | A callback can reenter a host and invalidate previous reads. Subsequent access reacquires authority by handle |

## Push composition and ownership

A pull pipeline exposes iterators or cursors. A push pipeline can express filtering, expansion, and early termination as **consumer transformations**. A pass-through producer calls a consumer, which returns a continuation decision. A decoder can compute once, skip absent results, and forward a produced value straight into the terminal operation. This is useful when source traversal is already callback-based or when a view's repeated dereference has unacceptable semantics.

```cpp
#include <functional>
#include <ranges>
#include <utility>

enum class Demand { more, stop };

template<class Decode>
auto filter_map(Decode decode) {
    return [decode = std::move(decode)]<class Sink>(Sink sink) {
        return [decode, sink = std::move(sink)](auto&& raw) mutable -> Demand {
            auto decoded = std::invoke(decode, std::forward<decltype(raw)>(raw));
            return decoded ? std::invoke(sink, *std::move(decoded)) : Demand::more;
        };
    };
}

template<std::ranges::input_range Source, class Sink>
auto produce(Source&& source, Sink&& sink) -> Demand {
    for (auto&& value : source) {
        if (std::invoke(sink, std::forward<decltype(value)>(value)) == Demand::stop) {
            return Demand::stop;
        }
    }
    return Demand::more;
}
```

The driver alone advances the source. The transformer does no traversal, stores a composed consumer, and invokes `decode` once per delivered source value. With three inputs where the first is absent, the second eligible and sufficient, and the third expensive to read, a terminal that returns `Demand::stop` for the second prevents even dereferencing the third. An `expected` error and an absent optional have different semantics. A recovering composition must decide which errors become emissions, which terminate traversal, and which are skipped. Capturing `decode` into each consumer by copy makes each composition reusable with a copyable decoder. A move-only decoder needs a one-shot transformation that consumes its stored state. Returning a borrowed value or an optional reference to source storage requires the sink to finish using that value before the driver advances.

## Range semantics and outcome composition

### Evaluation cardinality and cached dereference

`views::transform(decode) | views::filter(accepted)` can call `decode` while the filter searches and again when the consumer dereferences the selected position. Algorithms and adapters can also copy predicates and traverse repeatedly when their contracts permit it. A mutation, clock read, or I/O action inside a projection makes the number and timing of evaluations part of program behavior. If the decoder is expensive or stateful, use a terminal fold that calls it once per input, collect an intermediate if later passes reuse it, or choose a caching adapter with known category and reference semantics. C++26 `views::cache_latest` addresses one repeated dereference pattern with explicit single-pass tradeoffs. [Range adaptors](https://eel.is/c++draft/range.adaptors), [C++26 cache-latest paper](https://wg21.link/P3138R5).

| What the traversal asks | Form |
|---|---|
| Project selected inputs and retain results | `filter`, `transform`, terminal `ranges::to` |
| Find the first matching input | `ranges::find_if` with a predicate and optional projection |
| Produce overlapping neighbor pairs | `views::pairwise` or `views::adjacent<N>` where implemented |
| Combine corresponding positions | `views::zip` or `views::zip_transform` |
| Group consecutive equivalent keys | `views::chunk_by`, with a separate sort or grouping rule if input is unordered |
| Produce every running prefix | `inclusive_scan`, `exclusive_scan`, or a sequence library's scan adapter |
| Collapse into one value in input order | `ranges::fold_left` |
| Regroup independent partial aggregates | `transform_reduce` with an operation and identity suitable for regrouping |
| Consume an input that can request an immediate stop | Search, explicit early return, or a push traversal with a stop signal |

The projection argument of an algorithm such as `std::ranges::min_element(records, std::ranges::less{}, &Reading::volts)` lets you keep access to the original record. A transformed minimum over voltages gives the numeric value, which has lost identity. Shortest-range termination belongs to `zip`; ask for length equality separately if that is a domain invariant. A filtered range can lose sizing or random access, and caching `begin()` can affect const iteration and sharing. State the traversal category the next stage actually needs. [Range algorithms](https://eel.is/c++draft/algorithms), [Zip view](https://eel.is/c++draft/range.zip).

### Outcome composition and traversal

Given `decode(text) -> expected<Reading, Error>`, `normalize(Reading) -> expected<Reading, Error>`, and `display(Reading) -> Label`, compose `decode(text).and_then(normalize).transform(display)`. `and_then` flattens the operation that already returns an outcome. `transform` lifts the ordinary value transformation into the success case. `transform_error` changes the failure representation. `or_else` is recovery that can return a new outcome. `value_or(expensive_default())` evaluates the argument even when an optional has a value, so use a conditional or a lazy fallback. [Expected monadic operations](https://eel.is/c++draft/expected.object.monadic), [Optional observers](https://eel.is/c++draft/optional.observe).

A fold with an `expected` accumulator can skip applying the step after an error, while it keeps advancing through the input. That difference is observable with an infinite range or a decoder whose range dereference performs work. If the requirement is “stop reading at the first invalid record,” use an algorithm whose iteration itself stops. A direct loop with early return expresses that rule clearly.

## Reduction laws and algorithm structure

Suppose a document stores readings sorted by sensor identifier and timestamp. The editor needs the newest value for each sensor, a weighted mean for visible readings, and the first time a reading crosses a threshold. Their output contracts differ.

For newest values, model a consecutive run and select its last record. Grouping by a key is valid because equal identifiers are contiguous. If the input arrives in arbitrary order, first sort by the ordering that defines “newest,” or use a mapped reduction by key with a tie-break rule. `chunk_by` over unsorted data groups runs and can produce two results for the same sensor. If sensors are dense integers and the range is known, indexed state can reduce allocations. If they are sparse identifiers, a map or hash table expresses the lookup and its storage cost.

A weighted mean has a composable accumulator `{weighted_sum, total_weight}`, with `{0, 0}` as the identity and componentwise addition as the combination. Keep an empty or zero-weight result distinct from a numerical mean of zero. With `{value=10, weight=1}` and `{value=4, weight=3}`, the summaries `{10, 1}` and `{12, 3}` combine to `{22, 4}`, yielding `5.5`. Taking a mean of partition means yields the wrong answer unless partition weights happen to be equal. Floating-point addition can vary with regrouping. Ask for a fixed merge tree, a numerically stable accumulator, or a declared tolerance when reproducibility matters. [Generalized sums and numeric operations](https://eel.is/c++draft/numeric.ops).

A threshold query calls for a search. A range pipeline that filters every crossing and collects all indices computes a different outcome. If the crossing means a sign change between adjacent samples, use neighboring pairs. If the threshold is defined relative to running state, keep a prefix state and terminate on the first crossing. State whose timestamp a crossing has. For samples `{0.4, 0.8, 0.6}` at times `{0, 10, 20}` and threshold `0.7`, the first pair crosses on the rising side. The first over-threshold sample is at 10, while a linear interpolation estimates 7.5. The interpolation rule belongs in the signature or policy.

For graph work, distinguish a **frontier** from accumulated results and choose a **fixed point**, **worklist**, **topological evaluation**, or **shortest-path search** by the problem. An immutable predicate can classify nodes. The queue, predecessor map, and visited set can be locally mutable while the outer function is pure given the same graph and input. A generic recursive wrapper can hide stack growth. Iteration can give exact control over space and evaluation order. An expression-oriented API earns its shape by making the dataflow, stopping condition, and memory costs clear. [C++ range algorithm requirements](https://eel.is/c++draft/algorithms.requirements), [Flux upstream sequence library](https://github.com/tcbrindle/flux).

## Coroutine and execution models

### Coroutine syntax and coroutine policy

In C++, a function containing `co_await`, `co_yield`, or `co_return` can become a coroutine. Its result type governs the promise through `std::coroutine_traits`. At a suspension point, live locals can remain in a coroutine frame. `await_ready` can skip suspension, `await_suspend` coordinates suspension and the resumer, and `await_resume` yields the await expression's value. `initial_suspend` and `final_suspend` define where the coroutine begins and ends relative to the caller and handle owner. A frame can allocate unless the implementation can elide allocation. An awaiting thread, scheduler, executor, and stop protocol belong to the library's design. [Coroutine definitions](https://eel.is/c++draft/dcl.fct.def.coroutine), [Await expressions](https://eel.is/c++draft/expr.await).

```cpp
#include <generator>
#include <ranges>
#include <vector>

struct Node {
    std::vector<Node> children;
    double peak;
};

std::generator<const Node&> terminal_nodes(const Node& node) {
    if (node.children.empty()) {
        co_yield node;
    } else {
        for (const Node& child : node.children) {
            co_yield std::ranges::elements_of(terminal_nodes(child));
        }
    }
}
```

`terminal_nodes(tree)` exposes a single-pass, depth-first traversal of leaves. Delegation through `std::ranges::elements_of` hands a nested generator to the promise instead of copying its outputs into a separate container. A graph needs an explicit cycle policy and deep trees warrant measuring frame allocation and maximum active depth. The caller owns `tree` across iteration, and each emitted reference still points into its elements. The function accepts a temporary root through `const Node&`, which is unsafe when the suspended generator outlives the full expression. A production interface can delete an rvalue overload or supply an owning overload with a by-value coroutine parameter. The generator is a C++23 library API. GCC 14 libstdc++ includes it. Apple’s Xcode 27.3 default library has no generator header and upstream libc++ tracks P2502 as incomplete. [Generator specification](https://eel.is/c++draft/coro.generator), [GCC 14 changes](https://gcc.gnu.org/gcc-14/changes.html), [libc++ C++23 status](https://libcxx.llvm.org/Status/Cxx23.html).

A dangerous lifetime pattern is an immediately invoked capturing coroutine lambda, `[owned]() -> Task { co_await operation(); use(owned); }()`. Its captures belong to the closure object, while a suspended coroutine can outlive that closure. Pass owning values as coroutine function parameters, or keep the callable owner alive by contract. A `span` parameter copied into the frame still borrows the underlying elements. Reference parameters remain references. A member coroutine similarly needs the object referenced by its object parameter to remain alive if it uses that object after suspension.

### Cancellation and terminal delivery

Take a job that computes a tile and delivers it on the main queue. If cancellation arrives during computation, the worker can stop at a boundary where its local buffer remains destructible. If it arrives after computation but before delivery, the delivery policy must say whether the tile is published. If the work already called the recipient, cancellation cannot retract that call. Describe the **linearization point** where the job claims completion, and the **completion guarantee** for all outcomes. A stop request signals intent, and it does not destroy a running operation. A structured owner waits or joins where destruction requires child work to finish. [Stop tokens](https://eel.is/c++draft/thread.stoptoken), [Joining threads](https://eel.is/c++draft/thread.jthread.class).

| Mechanism | Contract to ask for |
|---|---|
| `std::jthread` and `stop_token` | Lifetime owner, cooperative stop points, and destructor join behavior |
| Mutex and condition variable | Protected predicate, wake-up condition, and lock ownership |
| Release-store and acquire-load | Publication of prior initialization when the load observes the publication |
| `atomic<shared_ptr<const Snapshot>>` | Pointer publication and shared lifetime, with immutability of the reachable snapshot |
| Parallel reductions | Partitioning, identity, associativity, and floating-point order |
| `par_unseq` | Operations permitted under parallel and potentially unsequenced execution |
| Sender and receiver | Composable work, execution environment, and value/error/stopped completion |
| Cocoa dispatch queue | Scheduling, callback queue, reentrancy, and captured ownership |

A `jthread` destructor can wait for a worker, so placing the owner on the main queue can deadlock if the worker is waiting on that queue. Release/acquire publication does not make an independently mutable object safe to share. A snapshot containing a pointer to a mutable array remains mutable through that pointer. Parallel work should own independent output regions or merge explicit partial results. Timing a loop alone misses context switches, allocation, queue contention, bandwidth, and false sharing. [C++ memory order](https://eel.is/c++draft/atomics.order), [Parallel execution requirements](https://eel.is/c++draft/algorithms.parallel).

### Sender completion signatures

In the C++26 draft execution model, a **sender** describes a family of completions. A **receiver** consumes one completion. `connect` produces operation state, and `start` begins it. A **scheduler** represents where work can execute. Environment queries can carry facts such as a stop token. `then` transforms a successful completion. `let_value` makes the next sender from a value and connects the two stages. `when_all` combines operations and coordinates completion. `starts_on` and `continues_on` name where work starts and where completion proceeds, respectively. [Sender and receiver specification](https://eel.is/c++draft/exec), [P2300 design](https://wg21.link/P2300R10).

A preview built on NVIDIA stdexec can spell the stages as `then` over a read operation followed by `let_value` into a decode or upload operation. Check the pinned dependency's namespace and signatures. A thrown failure mapped into `set_error`, an `expected` delivered through `set_value`, and a cooperative `set_stopped` carry different obligations downstream. Decide which semantic belongs to your domain. The libc++ status table does not record the whole sender framework as complete. Vendor experiments, independent libraries, and standard library support can advance at different rates. [NVIDIA stdexec](https://github.com/NVIDIA/stdexec), [libc++ C++26 status](https://libcxx.llvm.org/Status/Cxx26.html).

## Lifetime and resource ownership

### Ref-qualified accessors

```cpp
#include <span>
#include <utility>
#include <vector>

class SampleBuffer {
    std::vector<double> samples_;

public:
    explicit SampleBuffer(std::vector<double> values)
        : samples_(std::move(values)) {}

    auto values() const & -> std::span<const double> { return samples_; }
    auto values() const && -> std::span<const double> = delete;
};
```

`buffer.values()` borrows the vector's elements. `SampleBuffer{{1.0, 2.0}}.values()` selects the deleted overload. Deleting the overload closes a direct mistake. It cannot track a span returned by a helper that accepts `const SampleBuffer&`. A move or mutation of the owning storage must obey the API's stated invalidation contract. `[[clang::lifetimebound]]` can expose a dependency to diagnostics, with coverage that depends on Clang and on the expression. C++ reference and pointer types generally carry no checked relationship to their owner. [Clang lifetime analysis](https://clang.llvm.org/docs/LifetimeSafety.html), [C++ object lifetime](https://eel.is/c++draft/basic.life), [Span overview](https://eel.is/c++draft/span.overview).

The types `std::span<T>`, `std::string_view`, and `std::ranges::subrange` describe **borrowed access**. `borrowed_range<R>` concerns whether iterators remain valid after destruction of the range object itself, given that anything they refer to remains alive. A span can be a borrowed range and still point into a destroyed vector. A filter iterator can depend on its parent view because it consults the predicate. A ranges algorithm can return `std::ranges::dangling` for an unsafe temporary-range result. Keeping an owner alive and keeping an iterator valid across owner mutation are separate obligations. [Range requirements](https://eel.is/c++draft/range.range), [Dangling iterator handling](https://eel.is/c++draft/range.dangling).

### Ownership and finalization

An owning value governs release through RAII. A `std::unique_ptr` tailors that ownership to a pointer and deleter. An operating system integer descriptor needs a wrapper whose invalid sentinel and release rules model the descriptor. A reference-counted owner should represent shared lifetime in the design. Reference counting does not serialize access to the pointee. Sharing two different `shared_ptr` instances that refer to one control block differs from concurrently writing one shared pointer variable. [C++ smart pointers](https://eel.is/c++draft/util.smartptr).

A release that must report failure belongs in an explicit finalization operation. A destructor remains responsible for guaranteed cleanup. A file writer can report errors from its close or commit operation and still release any unfinished resource on scope exit. A graphics command buffer may guarantee only that work was submitted, so completion and resource retirement need separate events. That distinction matters when an ARC object owns the native handle.

**Rule of zero** asks members to express the enclosing type's copy, move, and destruction behavior. An owning record built from `std::vector` and `std::unique_ptr` obtains its semantics from those members. A custom destructor can affect implicit moves. Name whether a type copies as a deep value, shares identity, transfers ownership, or cannot move because other code stores its address. **Pimpl** keeps an implementation type out of a public header and commonly defines the owning destructor out of line where that type is complete.

### Placement, identity, and lifetime form different contracts

| Concern | Vocabulary |
|---|---|
| Can an address survive adding more elements? | Pointer and iterator invalidation, node storage, stable handles |
| Can an old identifier match a reused slot? | Generation counter, slot map, arena identity |
| Is a reference to arena storage valid after bulk release? | Region lifetime, monotonic allocation, destruction order |
| Does a move transfer a buffer? | Allocator propagation, allocator equality, move complexity |
| Can records be copied as bytes in this context? | Trivial copyability, object representation, lifetime and alignment |
| Can two workers write independent fields on the same cache line? | False sharing, cache locality, partitioning |

`std::pmr::monotonic_buffer_resource` can serve a short-lived batch whose allocations are retired together. A container using it still runs element destructors, and the resource must outlive the container's allocations. Releasing the resource while a live object refers to it breaks that contract. Contiguous arrays can improve locality and vectorization. A hot path reading only one field can favor a structure-of-arrays layout. Measure against the fields actually read, the working set, alignment, and locality. [Memory resources](https://eel.is/c++draft/mem.res), [Abseil container contracts](https://abseil.io/docs/cpp/guides/container).

## Object representation, allocation, and reuse

The useful separation for an arena-backed decoder is **byte storage**, **live typed objects**, and **issued handles**. Each has an independent reuse condition. A raw page can exist before the first object. The object's destructor can run while the page remains mapped. A stale handle can remain after the slot is repopulated. Publishing a recycled slot needs both a live new object and the correct generation. Address equality alone establishes neither law.

| Mechanism | Material precondition or limit |
|---|---|
| `std::construct_at` and `std::destroy_at` | Start or end the typed object's lifetime in suitably aligned storage. They do not acquire or release the underlying allocation |
| Placement new | Creates an object in supplied storage. Ordinary placement form does not provide capacity or alignment automatically |
| Implicit-lifetime type | Permits implicit lifetime start through specified operations. Non-implicit-lifetime nested subobjects need their own construction |
| `std::start_lifetime_as` | Explicit lifetime operation for eligible storage and type under C++23. Availability varies. Size, alignment, and valid representations remain requirements |
| `std::launder` | Obtains a usable pointer when an object of the required type already exists and reachability holds. It cannot start lifetime |
| Transparent replacement | An old pointer can transparently refer to the corresponding replacement only when specified type and subobject conditions hold |
| Pointer interconvertibility | Establishes certain pointer reinterpretations among standard-layout objects and subobjects. It is narrower than address equality |
| `std::bit_cast` | Reinterprets value representation under size and trivial copyability constraints. It does not perform format validation or byte-order conversion |
| `std::as_bytes` | Produces a byte view over an object's representation. Padding and native endianness can make those bytes unsuitable as a wire format |
| `std::bit_ceil`, `std::has_single_bit` | Express power-of-two layout operations. Document representability before rounding up |
| `std::assume_aligned` | Gives the optimizer an alignment fact for the returned pointer. The caller establishes the alignment first |
| `[[no_unique_address]]` | Enables overlapping empty or otherwise eligible members as permitted by the implementation. It can change layout and ABI |
| `std::allocation_result` | `allocate_at_least` reports granted capacity with the allocation, allowing growth logic to use excess storage |
| Allocator propagation traits | Determine whether copy, move, or swap propagates an allocator and can share or transfer storage under the resulting rules |
| `std::pmr::polymorphic_allocator` | Erases allocation strategy behind a memory resource. The resource must outlive memory or state requiring it |
| `std::uses_allocator_construction_args` | Derives allocator-aware construction arguments, including allocator propagation through eligible pairs |
| `std::out_ptr` | Adapts an owner to a C output pointer. Ownership updates when the adaptor is destroyed |
| `std::inout_ptr` | Adapts transfer to a C API that manages the old pointer under its documented semantics |
| `std::mdspan::mapping::is_unique` | Distinguishes one-to-one index mapping from mappings where writes can alias |
| `std::mdspan::mapping::is_exhaustive` | Distinguishes coverage of the required span from mappings with holes |
| `required_span_size` | Determines offset-domain storage extent, including padding, independently of logical element count |
| `std::is_within_lifetime` | Draft constant-evaluation facility for querying whether a pointed-to object is within its lifetime under the specified evaluation rules |
| `std::atomic_ref` | Applies atomic operations to an existing appropriately aligned object. Its access and storage lifetime restrictions still apply |

In a recycled arena with `std::pmr::vector<Owner>`, dropping the vector destroys owners before retiring the arena. Releasing the arena while the vector still owns elements invalidates the vector's storage regardless of the allocator adapter's own lifetime. In a zero-copy decoder, a byte buffer can hold bytes that satisfy `span<const std::byte>` and yet fail to meet the object lifetime and alignment required for `span<const Record>`. Decode from bytes or arrange typed allocation at the producer, then transfer its matching deallocator. [Object lifetime](https://eel.is/c++draft/basic.life), [Object creation and representation](https://eel.is/c++draft/basic.memobj), [Explicit lifetime management](https://eel.is/c++draft/obj.lifetime), [Allocator requirements](https://eel.is/c++draft/allocator.requirements), [Memory resources](https://eel.is/c++draft/mem.res), [Multidimensional span](https://eel.is/c++draft/mdspan).

## Declaration-driven generation

### One table of member pointers

A metric import has two column names. A formatter wants the same names and fields. Define the relationship between the input name and the typed member once. Use a tuple because each member pointer can have a different type.

```cpp
#include <cstdint>
#include <functional>
#include <string_view>
#include <tuple>
#include <utility>

struct Metric {
    std::uint32_t sensor;
    double voltage;
};

template<class Member>
struct Column {
    std::string_view heading;
    Member member;
};

inline constexpr auto columns = std::tuple{
    Column{"sensor", &Metric::sensor},
    Column{"voltage", &Metric::voltage}
};

void each_column(const Metric& metric, auto&& emit) {
    std::apply([&](const auto&... column) {
        (static_cast<void>(emit(column.heading, std::invoke(column.member, metric))), ...);
    }, columns);
}
```

For `Metric{7, 0.25}`, the comma fold invokes `emit("sensor", 7)` then `emit("voltage", 0.25)`. The cast to `void` keeps the built-in comma operator and its sequencing. Renaming `Metric::voltage` breaks the pointer expression at compilation. Renaming the external heading changes the wire or display contract independently of the C++ spelling. Structural derivation is only correct if the declaration really owns those names. A private member, transient cache, or newly added debug field can be omitted intentionally by the explicit schema. `std::apply` unpacks a tuple into call arguments, and the comma fold performs one ordered effect per column. [Tuple application](https://eel.is/c++draft/tuple.apply), [Fold expressions](https://eel.is/c++draft/expr.prim.fold).

### Constant evaluation and source generation

| Mechanism | What it derives |
|---|---|
| `constexpr` and `consteval` | Values from computations the evaluator can perform |
| Structural non-type template parameters | Specializations keyed by values, including eligible structural class objects |
| Constrained overload | Implementation chosen through available operations or type relationships |
| Pack expansion and fold expression | Repetition across heterogeneous arguments or types |
| C++26 structured-binding pack | Decomposition into a pack through existing structured-binding rules |
| C++26 pack indexing | One type or expression from a parameter pack by a constant index |
| Draft static reflection and splicing | Declaration information and generated references to language entities |
| External code generation | Source or other artifacts from a schema with its own compatibility rules |
| C preprocessor | Token substitution before the compiler's C++ semantic analysis |

```cpp
#include <cstddef>
#include <functional>
#include <utility>

template<class Record, class Emit>
constexpr void each_field(Record& record, Emit&& emit) {
    auto& [...fields] = record;
    (static_cast<void>(std::invoke(emit, fields)), ...);
}

template<std::size_t Index, class... Value>
constexpr decltype(auto) nth(Value&&... value) {
    return std::forward<Value...[Index]>(value...[Index]);
}
```

`each_field` accesses the fields decomposition exposes and invokes the visitor in order. It supplies no field names. Binding by reference avoids copying the source. Generic support for tuple-like and aggregate types follows structured-binding rules, including access rules and limitations around bit-fields, whose bindings cannot all be passed as ordinary references. `nth<1>(a, b)` returns the second argument with its original category. The return can dangle if the selected argument is a temporary and the caller saves the reference. A by-value `nth` would make a different ownership promise. [Structured-binding packs](https://wg21.link/P1061R10), [Pack indexing](https://wg21.link/P2662R3).

Static reflection goes further. `^^Metric` yields information about the entity at constant evaluation time. `std::meta` queries select declarations and splicing spells a reference to a selected entity. Expansion statements can instantiate a body for each reflected item. GCC 16 documents the reflection feature under `-freflection`; upstream Clang's status still lists P2996 as unavailable. Before using reflection for a serializer, decide whether member name, external field ID, ordering, omission, and type migration derive from the declaration or from a schema. A reflection implementation can generate dispatch over eligible members while the schema keeps the format stable. [Reflection design and examples](https://wg21.link/P2996R13), [Expansion statements](https://wg21.link/P1306R5), [GCC status](https://gcc.gnu.org/projects/cxx-status.html), [Clang status](https://clang.llvm.org/cxx_status.html).

Compile-time programming still has cost. Instantiation can duplicate code across types. Constant evaluation consumes compiler resources. A concept or a single customization point can keep the public contract readable even when a hidden implementation generates many variants. Ask for generated executable behavior from a declaration, followed by one concrete instantiation you can read as ordinary code.

## Compile-time reflection and expansion

**C++26 draft implementation:** GCC 16 documents `-std=c++26 -freflection` for initial P2996 reflection. GCC 17 development adds further reflection revisions. Upstream Clang's implementation table still lists reflection unavailable and lists expansion statements as partly implemented in Clang 23. Apple issues a separate C++ implementation table for its Xcode distribution. Clang experiments such as Bloomberg's P2996 branch have their own revision baseline. [GCC C++ status](https://gcc.gnu.org/projects/cxx-status.html), [Clang C++ status](https://clang.llvm.org/cxx_status.html), [Apple C++ support](https://developer.apple.com/xcode/cpp/), [Bloomberg reflection implementation](https://github.com/bloomberg/clang-p2996).

```cpp
#include <meta>
#include <string_view>

struct Calibration {
    double baseline;
    double gain;
};

template<class Record, class Emit>
void export_fields(const Record& record, Emit&& emit) {
    constexpr auto members = std::define_static_array(
        std::meta::nonstatic_data_members_of(
            ^^Record, std::meta::access_context::current()));
    template for (constexpr auto field : members) {
        emit(std::meta::identifier_of(field), record.[:field:]);
    }
}
```

The member query runs during constant evaluation. Promoting the query result lets the expansion use a constant span and avoids preserving a transient constexpr allocation. Each expansion has a distinct `field` and gives the splice a constant declaration identity. For `Calibration{0.15, 4.0}`, the emitted pairs are `baseline` with 0.15 and `gain` with 4.0. A helper defined outside a class has an access context appropriate to that helper. An adapter placed inside the class can deliberately reflect a different accessible set. An independently versioned external schema can use explicit annotations or field descriptors to control names and omission, instead of letting a private representation rename a serialized property. A generated data member declaration uses different reflection facilities from querying or splicing an existing member. [Reflection library draft](https://eel.is/c++draft/meta.reflection), [Expansion statement draft](https://eel.is/c++draft/stmt.expand).

| Term | Structural consequence |
|---|---|
| `^^entity` | Produces a reflection from language lookup. It is a compile-time representation of the entity |
| `std::meta::info` | Uniform reflection handle. Query kind and applicable operation determine the legal use |
| `[:reflection:]` | Splices a reflected entity into grammar under the surrounding context |
| `std::meta::access_context::current()` | Supplies access-control context for member queries and related operations |
| `std::meta::nonstatic_data_members_of` | Derives member order and identity from a type's declaration |
| `std::meta::identifier_of` | Supplies a declared identifier when available. Language spelling is independent of an external format's field identifier |
| `std::meta::substitute` | Forms a reflection of a template specialization from reflected arguments |
| `std::meta::extract<T>` | Obtains a reflected value using its requested type and operation constraints |
| `std::meta::define_aggregate` | Completes an aggregate from reflected member specifications under constant evaluation rules |
| `std::meta::data_member_spec` | Builds a description for generated members, including supported layout-related options |
| Annotation reflection | P3394 queries compile-time annotations attached to declarations |
| Base subobject splicing | P3293 makes a specific reflected base subobject available to a splice |
| Parameter reflection | P3096 exposes function parameter declarations. It does not reflect a runtime argument value |
| `std::define_static_array` | Promotes constant-evaluated results to static storage when its constraints apply |
| Enumerating expansion | Instantiates a statement per heterogeneous braced expression |
| Destructuring expansion | Instantiates across tuple-like elements |
| Iterating expansion | Instantiates across an expansion-iterable constant source. Upstream Clang's partial implementation lacks this form |
| Reflection-transparent using-declarator | P4466R2 permits selected namespace-level reflection through a using-declarator, preserving namespace and module identity rules |

Generate an array only when runtime indexing or dispatch requires one. A compile-time expansion can emit typed calls directly and preserve overload selection over unrelated members. An erased table can instead publish a stable fixed-width runtime tag and function pointer or C interface. Cost then includes dispatch indirection and code generation for populated entries. P3861R1 adjusts standard structural types and identity rules in the revised DIS. It is worth checking when string-like metadata moves into template arguments because representation and equivalence decide specialization identity. [P4466R2](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2026/p4466r2.html), [P3861R1](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2026/p3861r1.pdf).

## Modules, linkage, and ABI

| Mechanism | Consequence |
|---|---|
| Named module interface | Exports declarations with module attachment and a source-visible interface boundary |
| Module implementation unit | Contributes implementation definitions to a named module without forming its primary interface |
| Module partition | Divides a named module internally. Interface partition reachability depends on imports and re-exports |
| Global module fragment | Allows textual headers and macro configuration before the named module declaration |
| Private module fragment | Keeps subsequent definitions private within a primary interface that is the only unit of its module |
| Header unit | Imports a header as its own translation unit. Macro behavior differs from named module exports |
| `export import` | Re-exports the named module's visible declarations, subject to module reachability rules |
| BMI or PCM | Compiler-specific compiled module artifact. Clang distinguishes compiled module artifacts and emitted object files |
| Dependency scanning | Builds an order from source imports before compilation consumes module artifacts |
| `import std;` | C++23 standard library module with compiler, library, and build-system packaging prerequisites |
| Clang module map | Describes headers and submodules for Clang's modules extension, using module maps and imported declarations |
| One-definition rule | Governs definitions across translation units, including restrictions specific to named-module attachment |
| Module linkage | Names attached to a named module can have module linkage, with implications for symbol identity |
| Symbol visibility | Controls dynamic symbol exposure on a platform. It is separate from language visibility and module export |
| ABI tag and inline namespace | Can distinguish library ABI levels in mangled names. They do not make layouts compatible |
| Vtable layout | Implementation ABI governs virtual member slots, adjustment thunks, RTTI, and construction behavior |
| Pimpl | Moves private implementation layout behind an indirection and reduces header dependencies. Other visible symbols can still break ABI |
| Pointer provenance and aliasing | Reconstructing an address does not establish the object lifetime or access rights required by C++ |
| libc++ ABI configuration | Vendor choices can alter names, layout, or compatibility. Matching source syntax is insufficient evidence for binary interoperation |

An exported class can still freeze object size, base layout, virtual slots, exception conventions, type identity, or allocator assumptions in compiled clients. A module interface reduces textual coupling. For a binary plugin seam, expose a C-linkage versioned entry point with explicit size negotiation, an opaque handle, and matching disposal. A stable vtable-like record can expose new optional operations after an existing prefix when the record's version and size authorize access. C++ concepts, variants, and owning wrappers can stay internal to the implementation without sacrificing the expressive core. [Standard C++ modules in Clang](https://clang.llvm.org/docs/StandardCPlusPlusModules.html), [Clang modules extension](https://clang.llvm.org/docs/Modules.html), [CMake module dependency model](https://cmake.org/cmake/help/latest/manual/cmake-cxxmodules.7.html), [Itanium C++ ABI](https://itanium-cxx-abi.github.io/cxx-abi/abi.html), [libc++ ABI guarantees](https://libcxx.llvm.org/ABIGuarantees.html).

## Clang language and ABI extensions

| Form | Contract and scope |
|---|---|
| `-fexperimental-library` | Enables libc++ experimental facilities. Header acceptance, archive linkage, and deployment remain separate |
| `[[clang::lifetimebound]]` | Describes a lifetime dependency visible to Clang analysis. It does not extend lifetime |
| `[[clang::lifetime_capture_by(...)]]` | Communicates that a borrowed parameter can be retained by a recipient |
| `-Wlifetime-safety` | Clang lifetime dataflow diagnostics. Experimental invalidation and destructor-use analysis have separate warning groups |
| `[[clang::noescape]]` | Expresses a nonescaping argument. Lifetime analyses can diagnose some contradictory uses |
| `[[clang::nonblocking]]` | Function effect annotation with `-Wfunction-effects` analysis. Calls through unknown targets can lose evidence |
| `[[clang::nonallocating]]` | Effect contract about allocation and deallocation, valuable for composed callback paths |
| `capability` and `scoped_lockable` | Clang thread capability annotations model locking obligations and RAII guard behavior |
| `requires_capability` and `guarded_by` | Define dynamic lock obligations checked statically in analyzable code |
| `[[clang::trivial_abi]]` | Can change ABI lowering and responsibility for destruction. It is an ABI choice, not standard trivial copyability |
| `[[clang::matrix_type(R, C)]]` | Clang matrix type extension with fixed dimensions and target-dependent lowering, distinct from library `mdspan` |
| Type-aware allocation | Clang extension adds type information to opted-in allocation functions. Allocation overload resolution and function signatures change under its rules |

Attributes that supply static evidence preserve good library shape only when the API expresses the same guarantee without diagnostics. A lock capability can attach to an operation object and distinguish producer and consumer obligations. A nonblocking callback needs capture destruction, invocation, and continuation scheduling considered along its entire runtime path. Header annotations travel across a module boundary only when the compiler imports and interprets the declaration in the same supported configuration. [Clang attribute index](https://clang.llvm.org/docs/AttributeReference.html), [Clang lifetime analysis](https://clang.llvm.org/docs/LifetimeSafety.html), [Clang function effect analysis](https://clang.llvm.org/docs/FunctionEffectAnalysis.html), [Clang thread safety analysis](https://clang.llvm.org/docs/ThreadSafetyAnalysis.html), [Clang matrix extension](https://clang.llvm.org/docs/MatrixTypes.html), [Clang type-aware allocation](https://clang.llvm.org/docs/CXXTypeAwareAllocators.html).

## Standardization and implementation frontier
On 19 December 2026, C++23 is the published edition preceding the C++26 DIS. The first C++26 DIS ballot failed, WG21 applied revisions after Búzios, and the 18 December virtual plenary was called to settle a revised DIS. N5071 records that Version 2 of the DIS changes its specified `__cplusplus` value from `202603L` to `202611L`. It distinguishes changes adopted into the DIS from changes applied only to N5070, the C++29 working draft. Public toolchains include LLVM 23.1.8 and Xcode 27.3, released in December, and GCC 16.2, with GCC 17 in development. LLVM 24 development status can include implementations not present in the LLVM 23 release line. Apple Clang and Xcode SDK libc++ are independently distributed, and SDK declarations can outpace the deployment runtime's dynamic library. [WG21 ballot response](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2026/n5069.pdf), [Plenary notice](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2026/n5067.pdf), [Búzios working draft motions](https://open-std.org/JTC1/SC22/WG21/docs/papers/2026/n5071.html), [LLVM releases](https://github.com/llvm/llvm-project/releases), [Xcode 27.3 release](https://developer.apple.com/news/releases/release-20261214h), [GCC releases](https://gcc.gnu.org/releases.html).

| Feature | Availability in the cited implementation | Structural consequence |
|---|---|---|
| Pack indexing `Ts...[I]` | Clang 19 under `-std=c++2c`, Apple Xcode 16.3 by its status table | Select a heterogeneous position directly without tuple element machinery |
| Structured binding packs | Clang 21, Apple Xcode 26.4 | Derive an existing tuple-like or aggregate decomposition into a parameter pack |
| Structured binding declaration as condition | Clang 21, Apple Xcode 26.4 | Decompose a value while the enclosing hidden object decides the branch |
| `template for` | Clang 23 partial, GCC 16 documented | Expands statements across heterogeneous instances. Runtime iteration and constant-source expansion have separate semantics |
| `#embed` | GCC 15 documented; upstream Clang table lists C++26 support at Clang 24 | Compiler embeds file resources with preprocessing parameters. Dependencies and object size remain relevant |
| `std::optional<T&>` | libc++ records complete in 22 | Reference-model assignment rebinds. A lookup's result can still outlive its target |
| Optional range support | libc++ experimental in 22 | Range presentation for presence fits join-style compositions. It does not give an owning optional's iterator an independent lifetime |
| `views::concat` | libc++ 23 complete | Concatenates heterogenous component ranges under common-reference constraints and category rules |
| `views::cache_latest` | libc++ tracker has open work | Stores the last dereferenced value for dataflow that otherwise repeats work. The cached view's iteration and sharing laws change |
| `std::function_ref` | libc++ records completion for 24 | Erases an immediate callback while retaining a nonowning lifetime contract |
| `std::copyable_function` | libc++ tracker has open work | Owning copyable erasure with qualified signatures distinct from legacy `std::function` |
| `std::indirect` | C++26 draft, libc++ tracker has open work | Allocator-aware owned indirection with deep-copy value semantics |
| `std::polymorphic` | C++26 draft, libc++ tracker has open work | Owns a polymorphic concrete representation and deep-copies it through the type-erased operation model |
| `std::inplace_vector` | C++26 draft, libc++ tracker has open work | Inline fixed-capacity storage with variable size and explicit capacity exhaustion behavior |
| `std::hive` | C++26 draft, libc++ tracker has open work | Block-based storage supports stable element references across insertions, subject to its documented operation rules |
| `std::simd::vec` and `mask` | C++26 draft, libc++ tracker has open work | Explicit lane-wise evaluation and masked operations. ABI, conversions, gathers, and reductions have their own constraints |
| `std::linalg` | C++26 draft, libc++ tracker has open work | BLAS-style primitives use multidimensional views and execution-policy customization |
| `std::execution` sender framework | C++26 draft, libc++ tracker incomplete, independent stdexec implementation | Represents a typed execution graph and completion channel with scheduler and environment as separate dimensions |
| `get_scheduler_allocator` | Revised C++26 DIS under P4453R1 | Separates scheduler-erasure allocation from the coroutine frame allocator and child operation environment |
| Hazard pointers | C++26 draft, libc++ tracker has open work | Protection and retire separate object visibility from deferred destruction in concurrent structures |
| Read-copy update | libc++ experimental for 24 under `-fexperimental-library` | Readers use protected sections and writers wait for a grace period before reclamation |
| Contracts | C++26 DIS retained revised wording. GCC 16 lists the baseline, Clang lists unavailable | Preconditions, postconditions, and assertion statements are governed by evaluation semantics. P4451R2 adds an always-enforced source label |
| Trivial relocation | Removed from C++26; C++29 design remains active | Bytewise relocation requires a distinct lifetime and identity law from copyability and ownership transfer |

The feature status of an upstream compiler refers to the front end. A standard-library facility needs headers, implementation, and compatible runtime linkage. A deployment baseline can change the available symbols even when the current SDK compiles the source. `<version>` exposes individual feature-test macros. A language mode such as `-std=c++2c` only selects the dialect. Experimental library options can expose facilities before ABI or behavior stabilizes. [Clang C++ status](https://clang.llvm.org/cxx_status.html), [libc++ C++26 status](https://libcxx.llvm.org/Status/Cxx26.html), [libc++ experimental features](https://libcxx.llvm.org/UserDocumentation.html#experimental-features), [Apple C++ support](https://developer.apple.com/xcode/cpp/), [P4451R2](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2026/p4451r2.pdf), [P4453R1](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2026/p4453r1.html), [Trivial relocation design status](https://open-std.org/JTC1/SC22/WG21/docs/papers/2026/p4197r0.html).

| Post-C++26 item | Status and consequence |
|---|---|
| `std::ranges::any_view` | Applied to the working paper in Búzios. Erases a range representation while selecting traversal, reference, sizing, borrowing, and copyability properties |
| `views::slice` | Applied to the working paper. Expresses a half-open interval as an adaptor with specialized compositions for eligible ranges |
| `optional::get_ptr` | Applied to the working paper. Exposes a pointer to the held value or reference target with explicit value-category and lifetime rules |
| Hazard pointer synchronous reclamation | Applied to the working paper. Adds a boundary for promptly reclaiming eligible objects under the cohort and protection contract |
| Sender transformation restrictions | P4354R0 applied to the working paper. Changes ordinary sender adaptors' relationship to the domain transformation customization |
| Labeled `break` and `continue` | Applied to the working paper. Upstream Clang 24 records partial support, with expansion-statement restrictions |
| Deduced return for defaulted operators | Applied to the working paper. Lets specified synthesized operators derive their result type |
| Template-name pack indexing | Upstream Clang 24 reports partial support, including incomplete mangling. It generalizes pack indexing from types and values to templates |
| `match` and `case` | P2688R6 proposal for C++29. Supports pattern-directed decomposition and guarded case logic under proposed rules |
| Trivial relocation design forms | P4197R0 organizes open questions after removal from C++26. Prior compiler builtins stay implementation-specific |
| C++29 dialect modes | Upstream Clang uses `-std=c++2d`, GCC 17 documents `-std=c++29`. Both expose partial implementations |

[WG21 Búzios motions](https://open-std.org/JTC1/SC22/WG21/docs/papers/2026/n5071.html), [P3411R7](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2026/p3411r7.html), [P3216R6](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2026/p3216r6.html), [P4189R0](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2026/p4189r0.html), [P3427R9](https://open-std.org/jtc1/sc22/wg21/docs/papers/2026/p3427r9.pdf), [P4354R0](https://open-std.org/jtc1/sc22/wg21/docs/papers/2026/p4354r0.pdf), [P2688R6](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2026/p2688r6.html), [Upstream Clang dialect status](https://clang.llvm.org/cxx_status.html), [GCC dialect status](https://gcc.gnu.org/projects/cxx-status.html).
