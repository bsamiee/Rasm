# [ATTRIBUTES]

Covers attributes declarations take, each with the check, optimizer pass, or generator reading it, and attributes kept out.

## [01]-[RULES]

Declarations carry each required attribute wherever its case holds, and an attribute neither table names stays off Rasm declarations:
- Every row compiles under Apple clang 21.0.0 and LLVM 23.1.6, each answering `__has_cpp_attribute` or `__has_attribute` for it
- Forms Apple clang and LLVM spell apart stay out, as shared packages build under both
- Vendor attributes take `[[clang::...]]` or `[[gnu::...]]`, and `__attribute__((...))` stays for thread safety, C face entries, and `vector_size`
- Thread-safety attributes take the GNU spelling, as `guarded_by`, `pt_guarded_by`, and `locks_excluded` have no other
- Classes parse GNU attributes with their member bodies and `[[clang::...]]` at its declarator, and a GNU argument names a member declared below it
- C face headers parse as C17 under ClangSharp, and C17 has no `[[...]]` syntax

## [02]-[REQUIRED]

Each attribute states a fact its reader checks or acts on, and a bare name takes the GNU spelling `__attribute__((<name>))`:

| [INDEX] | [ATTRIBUTE]                         | [DECLARATION]                                              | [READER]                      |
| :-----: | :---------------------------------- | :--------------------------------------------------------- | :---------------------------- |
|  [01]   | `[[clang::lifetimebound]]`          | Parameter or object parameter a result refers to           | `-Wdangling`                  |
|  [02]   | `[[clang::lifetime_capture_by(p)]]` | Parameter a call stores into parameter `p`                 | `-Wdangling-capture`          |
|  [03]   | `[[gsl::Pointer(T)]]`               | Class viewing storage another object owns                  | `-Wdangling-gsl`              |
|  [04]   | `[[gsl::Owner(T)]]`                 | Class owning storage a view constructs over                | `-Wdangling-gsl`              |
|  [05]   | `= delete("<reason>")`              | Deleted function                                           | Call diagnostic quoting it    |
|  [06]   | `[[noreturn]]`                      | Function no path returns from                              | `-Wmissing-noreturn`          |
|  [07]   | `[[clang::trivial_abi]]`            | Hand-written move-only owner, its address recorded nowhere | Calling convention            |
|  [08]   | `[[clang::flag_enum]]`              | Enumeration whose enumerators combine bitwise              | `-Wflag-enum`, `-Wswitch`     |
|  [09]   | `noexcept [[clang::nonblocking]]`   | Frame path function making no Objective-C call and no lock | `-Wfunction-effects`          |
|  [10]   | `noexcept [[clang::nonallocating]]` | Frame path function taking a lock and allocating nothing   | `-Wfunction-effects`          |
|  [11]   | `[[clang::musttail]]`               | `return` of a tail call in recursion an input deepens      | Error where no tail call fits |
|  [12]   | `[[gnu::cold]]`                     | Function holding cold work a hot path calls                | Optimizer                     |
|  [13]   | `guarded_by(m)`                     | Data member mutex `m` guards                               | `-Wthread-safety`             |
|  [14]   | `pt_guarded_by(m)`                  | Pointer or smart pointer member whose target `m` guards    | `-Wthread-safety`             |
|  [15]   | `requires_capability(m)`            | Member function its callers run holding `m`                | `-Wthread-safety`             |
|  [16]   | `locks_excluded(m)`                 | Member function locking `m`                                | `-Wthread-safety`             |
|  [17]   | `capability("mutex")`               | Type wrapping a lock libc++ leaves unannotated             | `-Wthread-safety`             |
|  [18]   | `scoped_lockable`                   | Guard holding such a lock for its scope                    | `-Wthread-safety`             |
|  [19]   | `acquire_capability`                | Member locking such a type                                 | `-Wthread-safety`             |
|  [20]   | `try_acquire_capability(true)`      | Member trying to lock such a type                          | `-Wthread-safety`             |
|  [21]   | `release_capability`                | Member unlocking such a type                               | `-Wthread-safety`             |
|  [22]   | `vector_size(n)`                    | Lane type of a SIMD kernel                                 | Code generation               |
|  [23]   | `nothrow`                           | C face entry                                               | `-Wmissing-exception-spec`    |
|  [24]   | `_Nonnull`, `_Nullable`             | Each pointer level of a C face header                      | `-Wnullability-completeness`  |

- `-Wmissing-noreturn` reports a function that could carry `[[noreturn]]`, and `-Winvalid-noreturn` one carrying it that can return
- `[[clang::flag_enum]]` makes `-Wflag-enum` report an enumerator neither a single bit nor a union of others, and `-Wswitch` accept a combined case
- `[[gnu::cold]]` stands in for profile data, which overrides it where present, and paths calling the function compile as unlikely
- `vector_size` lane types stand in for `std::simd`, which neither library ships

## [03]-[BANNED]

Banned forms take the form beside them:

| [INDEX] | [BANNED]                                                                  | [IN_PLACE]                                      |
| :-----: | :------------------------------------------------------------------------ | :---------------------------------------------- |
|  [01]   | `[[nodiscard]]`, `warn_unused_result` in every spelling                   | `bugprone-unused-return-value`                  |
|  [02]   | `[[maybe_unused]]`, `gnu::unused`                                         | Deletion, unnamed parameter, `_` binding        |
|  [03]   | `[[fallthrough]]`, `clang::fallthrough`                                   | Adjacent `case` labels                          |
|  [04]   | `[[deprecated]]`, `gnu::deprecated`                                       | Deletion with each consumer rebuilt             |
|  [05]   | `[[likely]]`, `[[unlikely]]`, `__builtin_expect`                          | `[[gnu::cold]]` function                        |
|  [06]   | `gnu::hot`, `noinline`, `always_inline`, `gnu::flatten`, `clang::optnone` | Optimizer's own choice                          |
|  [07]   | `gnu::pure`, `gnu::const`                                                 | Definition the caller's unit sees               |
|  [08]   | `[[assume]]`, `__builtin_assume`                                          | Invariant a constructor checks                  |
|  [09]   | `gnu::nonnull`, `gnu::returns_nonnull`                                    | Reference, `std::optional<T&>`, `_Nonnull`      |
|  [10]   | `_Null_unspecified`, `_Nullable_result`, `#pragma clang assume_nonnull`   | `_Nonnull` or `_Nullable` on each pointer level |
|  [11]   | `enum_extensibility`                                                      | Plain enumeration                               |
|  [12]   | `gnu::visibility`, `clang::type_visibility`                               | Exports `c-abi.md` states                       |
|  [13]   | `gnu::nothrow` on a C++ declaration                                       | `noexcept`                                      |
|  [14]   | `clang::no_thread_safety_analysis`, `clang::no_destroy`                   | Cause fixed                                     |
|  [15]   | `no_sanitize` in every spelling, `disable_sanitizer_instrumentation`      | Cause fixed                                     |
|  [16]   | `clang::suppress`, `gsl::suppress`, `clang::unsafe_buffer_usage`          | Cause fixed                                     |
|  [17]   | `clang::uninitialized`, `[[indeterminate]]`                               | Storage its caller passes                       |
|  [18]   | `lifetime_capture_by` naming `this`, `global`, or `unknown`               | By-value parameter, `lifetimebound` constructor |
|  [19]   | `lifetime_capture_by_this`, `_global`, `_unknown`                         | By-value parameter, `lifetimebound` constructor |
|  [20]   | `clang::noescape`                                                         | Parameter form of the ownership table           |
|  [21]   | `clang::blocking`, `clang::allocating`                                    | No attribute                                    |
|  [22]   | `acquired_before`, `acquired_after`                                       | One mutex per locked call                       |
|  [23]   | `[[no_unique_address]]`, `msvc::no_unique_address`                        | Plain member                                    |
|  [24]   | `[[carries_dependency]]`                                                  | `memory_order_acquire`                          |
|  [25]   | `gnu::packed`                                                             | Fields in descending alignment                  |
|  [26]   | `gnu::constructor`, `gnu::destructor`                                     | Face's opening entry                            |

- `[[nodiscard]]`: `bugprone-unused-return-value` reports each discarded result of a `rasm::` function or outcome type, where the attribute lets `(void)` discard
- `[[maybe_unused]]`: it silences `-Wunused-*` over a declaration that goes, and `_` names a discarded binding on both compilers
- `[[fallthrough]]`: arms return their value, cases sharing an arm list their labels together with no statement between, and `-Wimplicit-fallthrough` reports the rest
- `[[deprecated]]`: a removal deletes every mention and rebuilds each consumer in one change, leaving no declaration to warn from
- `[[likely]]`: Clang honors it on an `if` or loop substatement or a `case` label alone, ignores it under profile data and `-O0`, and `?:` has no statement for it
- `gnu::hot` and inlining directives: each overrules the optimizer with an unmeasured choice, and `hot` overrides profile data besides
- `gnu::pure`, `gnu::const`: Clang verifies neither against its body, a false one miscompiles every caller, and `const` forbids reads through a span or reference
- `[[assume]]`: a false assumption is undefined behavior, and Clang's documentation warns that a true one can slow code
- `gnu::nonnull`: null at the call becomes undefined behavior, where `_Nonnull` states the contract and licenses nothing, and ClangSharp's generator fails on it
- `_Null_unspecified` leaves a pointer undecided, `_Nullable_result` serves Swift's importer alone, and `assume_nonnull` makes each unqualified pointer `_Nonnull` silently
- `enum_extensibility`: Clang treats an enumeration without it as closed, `closed` restating that default, and ClangSharp's generator fails on it
- `visibility`: ClangSharp's generator fails on it at a C face, and a C++ declaration exports nothing a C# caller reads
- `gnu::nothrow` in C++: `noexcept` states it in the language and ends the process on an escaping exception
- Suppressions: each silences a check over the code it flags, and `unsafe_buffer_usage` on a function silences `-Wunsafe-buffer-usage` inside it
- `clang::uninitialized`: it reopens reads of indeterminate stack values `-ftrivial-auto-var-init` closes, and neither compiler implements `[[indeterminate]]`
- `lifetime_capture_by` special entities: Apple clang 21 spells them as arguments, and LLVM 23 as attribute names with the argument form deprecated
- `clang::noescape`: ownership's parameter forms state that a reference or view parameter is read before return, and marking some implies the rest escape
- `clang::blocking`, `clang::allocating`: they disable inference alone, and an unconstrained function states nothing
- `acquired_before`, `acquired_after`: `-Wthread-safety-beta` alone checks them, and a locked call holds one mutex
- `[[no_unique_address]]`: Clang ignores it on MSVC targets and `msvc::no_unique_address` on the others, and no spelling serves every family
- `[[carries_dependency]]`: it pairs with `memory_order_consume`, an order Rasm code never names
- `gnu::packed`: it misaligns members, and `-Waddress-of-packed-member` reports a reference bound to one
- `gnu::constructor`: it runs at load, before any entry can return a status

## [04]-[LIFETIMES]

Parameters a result can refer to carry `[[clang::lifetimebound]]`, after a parameter's declarator, or after a member's qualifiers and before its trailing return type for the object parameter:

```cpp
namespace rasm::rhino {

struct Point3d {
    double x;
    double y;
    double z;
};

struct Vector3d {
    double x;
    double y;
    double z;
};

struct Plane {
    Point3d origin;
    Vector3d x_axis;
    Vector3d y_axis;
    Vector3d z_axis;
};

constexpr auto facing(const Plane& left [[clang::lifetimebound]], const Plane& right [[clang::lifetimebound]], const Vector3d& view) noexcept -> const Plane& {
    const auto away = [&view](const Plane& plane) { return (plane.z_axis.x * view.x) + (plane.z_axis.y * view.y) + (plane.z_axis.z * view.z); };
    return away(right) < away(left) ? right : left;
}

}
```

`facing` returns the construction plane turned more toward the camera. `const Plane& cplane = facing(world, Plane{...}, view);` binds a reference into a temporary that ends with its full-expression, and `-Wdangling` reports it. `view` takes no attribute, as no result refers to it:
- Constructor parameters whose referent the constructed object views take `lifetimebound`
- Parameters a call stores into another parameter take `[[clang::lifetime_capture_by(<parameter>)]]`, and `-Wdangling-capture` reports a temporary passed to them
- Clang marks `std::span`, `std::string_view`, and `std::reference_wrapper` as `gsl::Pointer`, standard containers as `gsl::Owner`, and `std::mdspan` as neither

## [05]-[OWNERS]

Hand-written owners take `[[clang::trivial_abi]]`, and each deleted member states its reason:

```cpp
#include <cstdint>
#include <optional>
#include <utility>

namespace rasm::rhino {

struct Slot {
    std::uint32_t index;
    std::uint32_t generation;
};

class Slots {
public:
    auto release(Slot slot) noexcept -> void;
};

class [[clang::trivial_abi]] Lease {
public:
    Lease(Slots& slots, Slot slot) noexcept
        : slots_{slots}, slot_{slot} {}

    Lease(Lease&& other) noexcept
        : slots_{std::exchange(other.slots_, std::nullopt)}, slot_{other.slot_} {}

    auto operator=(Lease&& other) noexcept -> Lease& {
        std::swap(slots_, other.slots_);
        std::swap(slot_, other.slot_);
        return *this;
    }

    Lease(const Lease&) = delete("a lease releases its slot once");
    auto operator=(const Lease&) -> Lease& = delete("a lease releases its slot once");

    ~Lease() {
        if (slots_) {
            slots_->release(slot_);
        }
    }

private:
    std::optional<Slots&> slots_;
    Slot slot_;
};

}
```

`Lease` holds one slot of an engine pool and releases it once. Its fields are trivial for calls: a `Lease` passes and returns by the C convention of its fields, in registers where they fit, and a callee taking it by value destroys it before returning. A growing `std::vector<Lease>` relocates its elements as bytes, as libc++ reads `__is_trivially_relocatable`, which the attribute sets. A copy draws a diagnostic quoting the deleted member's reason:
- Clang ignores the attribute on a class with a virtual member, a field non-trivial for calls, or every copy and move deleted, and `-Wignored-attributes` reports it

## [06]-[FUNCTION_EFFECTS]

Frame paths, the functions a host calls each frame or sample and every function they call, state their constraint after `noexcept` and before a trailing return type:

```cpp
#include <algorithm>
#include <cmath>
#include <cstddef>
#include <numbers>
#include <ranges>
#include <span>

namespace rasm::rhino {

struct Point3d {
    double x;
    double y;
    double z;
};

inline auto ring(const Point3d& center, double radius, std::span<Point3d> points) noexcept [[clang::nonblocking]] -> void {
    const auto step = 2.0 * std::numbers::pi / static_cast<double>(points.size());
    std::ranges::transform(std::views::iota(0uz, points.size()), points.begin(), [&center, radius, step](std::size_t index) noexcept {
        const auto angle = step * static_cast<double>(index);
        return Point3d{.x = center.x + (radius * std::cos(angle)), .y = center.y + (radius * std::sin(angle)), .z = center.z};
    });
}

}
```

`ring` writes a rotation grip's circle into storage its caller owns, and `-Wfunction-effects` verifies that it and each callee allocate nothing, lock nothing, and throw nothing. Its lambda and `std::ranges::transform` have definitions in the unit, where the analysis infers their effects, and `std::cos` and `std::sin` are builtins it knows:
- Callees qualify by their own attribute or by a definition in the same unit, and a call to a declaration defined elsewhere is a violation
- Objective-C messages, `thread_local` variables, function-local `static` variables, `new`, and `throw` are violations, and Metal encoding and Rhino SDK calls stay outside
- `std::function` erases the attribute from its target and allocates, and a frame path takes its callable as a template parameter
- `-Wfunction-effects` and `-Wperf-constraint-implies-noexcept` are off by default, and a unit built without them leaves the attribute unchecked

## [07]-[THREAD_SAFETY]

Guarded members and members locking them carry GNU attributes naming a mutex declared below them:

```cpp
#include <compare>
#include <cstdint>
#include <flat_map>
#include <mutex>
#include <optional>

namespace rasm::tensors {

struct Shape {
    std::uint32_t rows;
    std::uint32_t columns;

    friend constexpr auto operator<=>(Shape, Shape) = default;
};

class Executables {
public:
    __attribute__((locks_excluded(mutex_))) auto find(Shape shape) const -> std::optional<std::uint32_t> {
        const std::scoped_lock lock{mutex_};
        const auto found = compiled_.find(shape);
        return found == compiled_.end() ? std::nullopt : std::optional{found->second};
    }

    __attribute__((locks_excluded(mutex_))) auto add(Shape shape, std::uint32_t executable) -> std::uint32_t {
        const std::scoped_lock lock{mutex_};
        return compiled_.try_emplace(shape, executable).first->second;
    }

private:
    mutable std::mutex mutex_;
    std::flat_map<Shape, std::uint32_t> compiled_ __attribute__((guarded_by(mutex_)));
};

}
```

`Executables` maps each tensor shape to the graph executable compiled for it, and `add` keeps whichever executable a racing compile stored first. `-Wthread-safety` reports a read of `compiled_` outside a lock, and `locks_excluded` reports a member calling `find` or `add` while holding `mutex_`, a self-deadlock on `std::mutex`. libc++ annotates `std::mutex`, `std::lock_guard`, and `std::scoped_lock` over one mutex in both libraries with no define:
- Members called with the lock held take `requires_capability(mutex_)` and lock nothing
- `std::scoped_lock` over more than one mutex carries annotations in LLVM 23's libc++ alone, and a locked call holds one mutex
- Analysis reads one function at a time and sees no lock inside a lambda, and a step reading guarded state receives it as a parameter
- Constructors and destructors go unchecked, as one thread holds an object while it is built or destroyed

## [08]-[TAIL_CALLS]

Tail calls in a recursion whose depth an input drives carry `[[clang::musttail]]`, and the compiler refuses a call it cannot make in tail position on every target:
- Marked `return` statements return the call itself, and the recursive case is a statement, never inside `?:` or a lambda
- Caller and callee take the same parameter count, with return and parameter types alike up to qualifiers and array bound
- Every local and parameter in scope is trivially destructible
- Locals end before the call, and a pointer or reference to one passed to the callee dangles
- Depth holds a bound its caller passes, as a cycle in malformed input turns a stack overflow into an endless loop

## [09]-[C_FACES]

C face headers carry `nothrow` on each entry and a nullability qualifier on each pointer level, and no other attribute:
- ClangSharp's generator reads `nothrow` silently and reports every other declaration attribute as unsupported, each report adding one to its exit code
- Nullability qualifiers are type attributes the generator unwraps without a report
- `nothrow` is `noexcept` in a C++ unit, and a definition lacking `noexcept` draws `-Wmissing-exception-spec`
- Definitions state `noexcept`, which ends the process on an escaping exception, where `nothrow` alone marks the function as not unwinding
- Once a header qualifies one pointer, `-Wnullability-completeness` reports each unqualified pointer level in it
- Objective-C++ units include face headers, as a C++ unit under `-Wpedantic` reports each nullability keyword as a Clang extension
- Use `references/c-abi.md` for the face these attributes sit on
