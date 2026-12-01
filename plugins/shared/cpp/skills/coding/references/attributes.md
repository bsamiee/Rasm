# [ATTRIBUTES]

Covers attributes declarations take, keep out, or leave to their project, each with the warning, pass, or generator reading it.

## [01]-[RULES]

Declarations state each attribute of [02] wherever its case holds, and an attribute no table names stays off:
- Standard attributes take `[[...]]`, and Clang and GCC attributes take `[[clang::...]]` and `[[gnu::...]]`
- Thread-safety attributes take the GNU spelling `__attribute__((...))`, as `guarded_by`, `pt_guarded_by`, and `locks_excluded` have no other
- Clang parses a class member's GNU attributes after the class body and `[[...]]` in place, so a GNU argument alone names a member declared below
- C headers take the GNU spelling, as C17 has no `[[...]]` syntax and binding generators parse C17
- Attributes with a warning Clang leaves off by default (`-Wmissing-noreturn`, `-Wthread-safety`, `-Wfunction-effects`) check nothing in a build that omits it

## [02]-[TAKEN]

Each attribute states a fact its reader checks or acts on, and an unbracketed name takes the GNU spelling:

| [INDEX] | [ATTRIBUTE]                         | [DECLARATION]                                    | [READER]                                   |
| :-----: | :---------------------------------- | :----------------------------------------------- | :----------------------------------------- |
|  [01]   | `[[clang::lifetimebound]]`          | Parameter a result can refer to                  | `-Wdangling`, `-Wlifetime-safety`          |
|  [02]   | `[[clang::lifetime_capture_by(p)]]` | Parameter a call stores into parameter `p`       | `-Wdangling-capture`                       |
|  [03]   | `[[gsl::Pointer]]`                  | Class viewing storage another object owns        | `-Wdangling-gsl`, `-Wlifetime-safety`      |
|  [04]   | `[[gsl::Owner]]`                    | Class owning storage a view constructs over      | `-Wdangling-gsl`, `-Wlifetime-safety`      |
|  [05]   | `= delete("<reason>")`              | Deleted function                                 | Call diagnostic quoting it                 |
|  [06]   | `[[noreturn]]`                      | Function no path returns from                    | `-Wmissing-noreturn`, `-Winvalid-noreturn` |
|  [07]   | `[[clang::trivial_abi]]`            | Hand-written owner whose address nothing records | Calling convention                         |
|  [08]   | `[[clang::flag_enum]]`              | Enumeration combining enumerators bitwise        | `-Wflag-enum`, `-Wswitch`, `-Wassign-enum` |
|  [09]   | `noexcept [[clang::nonblocking]]`   | Real-time path sending no Objective-C message    | `-Wfunction-effects`, RealtimeSanitizer    |
|  [10]   | `[[clang::musttail]]`               | Tail call in recursion an input deepens          | Error where no tail call fits              |
|  [11]   | `[[gnu::cold]]`                     | Function holding cold work a hot path calls      | Branch weights                             |
|  [12]   | `guarded_by(m)`                     | Data member mutex `m` guards                     | `-Wthread-safety`                          |
|  [13]   | `pt_guarded_by(m)`                  | Pointer member whose target `m` guards           | `-Wthread-safety`                          |
|  [14]   | `requires_capability(m)`            | Member function or lambda run holding `m`        | `-Wthread-safety`                          |
|  [15]   | `locks_excluded(m)`                 | Member function locking `m`                      | `-Wthread-safety`                          |
|  [16]   | `capability("mutex")`               | Lock type a library leaves unannotated           | `-Wthread-safety`                          |
|  [17]   | `scoped_lockable`                   | Guard holding a lock for its scope               | `-Wthread-safety`                          |
|  [18]   | `acquire_capability`                | Member locking such a lock                       | `-Wthread-safety`                          |
|  [19]   | `release_capability`                | Member unlocking such a lock                     | `-Wthread-safety`                          |
|  [20]   | `vector_size(n)`                    | Lane type of a SIMD kernel                       | Code generation                            |
|  [21]   | `nothrow`                           | Entry of a C header                              | Exception specification                    |
|  [22]   | `_Nonnull`, `_Nullable`             | Each pointer level of a C header                 | `-Wnullability-completeness`               |

- `-Wflag-enum` reports an enumerator outside the union of the single-bit enumerators, and `-Wswitch` and `-Wassign-enum` accept a constant combining them
- `[[gnu::cold]]` makes each block calling the function cold in branch weights, and profile data overrides it where present

## [03]-[KEPT_OUT]

Attributes below hide a defect or state a promise the compiler trusts unchecked, so each takes the form beside it:

| [INDEX] | [ATTRIBUTE]                                               | [IN_PLACE]                          | [REASON]                          |
| :-----: | :-------------------------------------------------------- | :---------------------------------- | :-------------------------------- |
|  [01]   | `[[maybe_unused]]`, `gnu::unused`                         | Deletion, unnamed parameter, `_`    | Silences `-Wunused-*`             |
|  [02]   | `[[fallthrough]]`                                         | Adjacent `case` labels              | Returning cases end there         |
|  [03]   | `[[assume]]`, `__builtin_assume`                          | Invariant a constructor checks      | False one is undefined behavior   |
|  [04]   | `gnu::pure`, `gnu::const`                                 | Definition its callers' unit sees   | Unchecked, false one miscompiles  |
|  [05]   | `gnu::nonnull`, `gnu::returns_nonnull`                    | Reference, `std::optional<T&>`      | Null becomes undefined behavior   |
|  [06]   | `_Null_unspecified`, `_Nullable_result`, `assume_nonnull` | `_Nonnull`, `_Nullable` per level   | Leaves levels undecided           |
|  [07]   | `no_thread_safety_analysis`, `no_sanitize`, `no_destroy`  | Cause fixed                         | Silences a check over its code    |
|  [08]   | `suppress`, `unsafe_buffer_usage`                         | Cause fixed                         | Silences a check over its code    |
|  [09]   | `clang::uninitialized`, `[[indeterminate]]`               | Storage its caller passes           | Reopens indeterminate reads       |
|  [10]   | `lifetime_capture_by` of `this`, `global`, or `unknown`   | By-value parameter, `lifetimebound` | Spelling differs by compiler      |
|  [11]   | `clang::blocking`, `allocating`, `nonallocating`          | `nonblocking`, or none              | State no fact a caller needs      |
|  [12]   | `gnu::packed`                                             | Fields in descending alignment      | Misaligns members                 |
|  [13]   | `gnu::constructor`, `gnu::destructor`                     | First entry a caller calls          | Runs before any entry can report  |
|  [14]   | `[[carries_dependency]]`                                  | `memory_order_acquire`              | Pairs with `memory_order_consume` |

- Clang emits no `nonnull` for a `_Nonnull` pointer, so a null argument reaches the function and stays a defined read
- `[[assume]]` can slow code where it is true, as Clang's attribute reference states
- Apple clang spells `lifetime_capture_by` special entities as arguments alone, and LLVM reports that form under `-Wdeprecated-attributes`
- `clang::noescape` applies to pointer arguments alone, so a reference or view parameter states through its type that it is read before return

## [04]-[LEFT_TO_PROJECTS]

Attributes below are sound, and a project decides each once by what reads it:

| [INDEX] | [ATTRIBUTE]                                      | [WORTH_IT_WHERE]                      | [STATED_ELSEWHERE_BY]                  |
| :-----: | :----------------------------------------------- | :------------------------------------ | :------------------------------------- |
|  [01]   | `[[nodiscard]]`                                  | Builds no lint reads                  | `bugprone-unused-return-value`         |
|  [02]   | `[[deprecated]]`                                 | Consumers outside the deleting change | Removal, each consumer rebuilt         |
|  [03]   | `gnu::visibility`, `clang::type_visibility`      | Libraries with no export list         | Export list of the link step           |
|  [04]   | `[[likely]]`, `[[unlikely]]`, `__builtin_expect` | Measurement naming the branch         | `[[gnu::cold]]` function, profile data |
|  [05]   | `always_inline`, `noinline`, `hot`, loop pragma  | Measurement naming the loop           | Optimizer's cost model                 |
|  [06]   | `[[no_unique_address]]`                          | Every target reads one spelling       | Plain member                           |
|  [07]   | `enum_extensibility`                             | Enumeration a later release extends   | Plain enumeration, closed under Clang  |
|  [08]   | `acquired_before`, `acquired_after`              | Calls holding more than one mutex     | One mutex per locked call              |

- `[[nodiscard]]` on an outcome class reports a discard in every build and lets `(void)` discard, where the check reports both in linted builds alone
- Neither libc++ marks `std::expected`, `std::optional`, or `std::unique_ptr` `[[nodiscard]]`, so a discarded one compiles silently
- `[[likely]]` reads on an `if` or `else` substatement, a loop body, or a `case` label alone, and Clang ignores it under profile data and at `-O0`
- `[[no_unique_address]]` is ignored on MSVC targets and `msvc::no_unique_address` on the others, so no spelling serves every compiler
- Use `references/checks.md` for the forms a query check cannot read

## [05]-[LIFETIMES]

Parameters a result can refer to state `[[clang::lifetimebound]]` after their declarator, and the object parameter states it after the member's qualifiers and `noexcept`, before a trailing return type:

```cpp
namespace geometry {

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

constexpr auto front_plane(const Plane& left [[clang::lifetimebound]], const Plane& right [[clang::lifetimebound]], const Vector3d& view) noexcept -> const Plane& {
    const auto away = [&view](const Plane& plane) { return (plane.z_axis.x * view.x) + (plane.z_axis.y * view.y) + (plane.z_axis.z * view.z); };
    return away(right) < away(left) ? right : left;
}

}
```

`front_plane` returns whichever plane turns more toward the camera. `const Plane& drag = front_plane(construction, Plane{...}, view);` binds a reference into a temporary that ends with its full-expression, and `-Wdangling` reports it. `view` takes no attribute, as no result refers to it:
- `-Wlifetime-safety` follows a borrow through its function: one outliving its owner, read after its container changed, or returned from a local
- Constructor parameters a constructed view refers to take `lifetimebound`, the constructed object counting as the result
- Members returning the storage a view holds (a `std::span` member's target) leave the object parameter unmarked, as it outlives the view
- `-Wdangling-capture` reports a temporary passed to a parameter `lifetime_capture_by` marks and reads one statement alone
- Clang marks `std::span`, `std::string_view`, and `std::reference_wrapper` as `gsl::Pointer`, standard containers, `std::optional`, `std::variant`, and `std::unique_ptr` as `gsl::Owner`, and `std::mdspan` as neither
- `gsl` attributes take no type argument, as Clang ignores it
- Use `references/ownership.md` for members lending a view through an explicit object parameter

## [06]-[OWNERS]

Hand-written owners take `[[clang::trivial_abi]]` where nothing records their address, as the attribute makes an owner trivial for the purposes of calls:
- Owners pass and return in registers where their fields fit, and a callee taking one by value destroys it, where its caller does otherwise
- Clang can omit the copy or move constructor call that passes one, so an owner whose address a host, pool, or field records takes no attribute
- Clang ignores the attribute with `-Wignored-attributes` on a class with a virtual member, every copy and move deleted, or a base or field non-trivial for calls
- Fields non-trivial for calls include a `std::vector`, a `__weak` Objective-C object, and a `std::unique_ptr`, which libc++ makes trivial at ABI version 2 alone (`_LIBCPP_ABI_ENABLE_UNIQUE_PTR_TRIVIAL_ABI`)
- `std::vector` growth moves owners one by one with or without the attribute, as libc++ relocates trivially copyable elements alone as bytes
- Use `references/types.md` for the owner the attribute sits on

## [07]-[FUNCTION_EFFECTS]

Real-time paths, the functions a host calls each frame or audio block and every function they call, state `noexcept [[clang::nonblocking]]` after their parameters and before a trailing return type, where they send no Objective-C message:

```cpp
#include <algorithm>
#include <cmath>
#include <cstddef>
#include <numbers>
#include <ranges>
#include <span>

namespace geometry {

struct Point3d {
    double x;
    double y;
    double z;
};

inline auto tessellate_circle(const Point3d& center, double radius, std::span<Point3d> points) noexcept [[clang::nonblocking]] -> void {
    const auto step = 2.0 * std::numbers::pi / static_cast<double>(points.size());
    std::ranges::transform(std::views::iota(0UZ, points.size()), points.begin(), [&center, radius, step](std::size_t index) noexcept {
        const auto angle = step * static_cast<double>(index);
        return Point3d{.x = center.x + (radius * std::cos(angle)), .y = center.y + (radius * std::sin(angle)), .z = center.z};
    });
}

}
```

`tessellate_circle` writes a circle into storage its caller owns, and `-Wfunction-effects` verifies that it and each callee allocate nothing, lock nothing, and throw nothing. Its lambda and `std::ranges::transform` have definitions in the unit, where the analysis infers their effects, and `std::cos` and `std::sin` are builtins with no known effect, which it accepts:
- Callees qualify by their own attribute, by a definition in the unit the analysis verifies, or as `noreturn` and `noexcept`
- Calls to a function defined in another unit are violations, a `std::mutex` lock included
- Calls through a virtual member, a function pointer, or `std::function` are violations unless the callee's type states the attribute
- `std::function` drops the attribute and allocates, so a real-time path takes its callable as a template parameter
- Objective-C messages, `thread_local` variables, `new`, `throw`, and function-local `static` variables are violations, `static constexpr` included, so a real-time path reads a namespace-scope `constexpr` table
- Device encoding and host calls stay in the host callback around the path, and Objective-C methods take no performance constraint
- RealtimeSanitizer reports at run time what a cast hides from the analysis

## [08]-[THREAD_SAFETY]

Guarded fields and the members locking or requiring their mutex state thread-safety attributes naming it, which `-Wthread-safety` reads one function at a time:
- Fields take `__attribute__((guarded_by(mutex_)))` after their declarator, and a pointer or smart pointer whose target the mutex guards takes `pt_guarded_by(mutex_)`, the pointer itself unguarded
- Member functions take theirs before the declaration (`__attribute__((locks_excluded(mutex_))) auto record(...) -> void`)
- Members locking the mutex take `locks_excluded`, and a call made while holding it is a finding, a self-deadlock on `std::mutex`
- Members their callers run holding the mutex take `requires_capability` and lock nothing, and a call made without it is a finding
- Analysis inlines no call, so a lambda body takes `requires_capability` for the mutex its enclosing function holds, and constructors and destructors go unchecked
- Lock types a library leaves unannotated read as no lock, so a wrapper marks its class `capability("mutex")` and its guard `scoped_lockable`
- Wrapper members locking and unlocking take `acquire_capability` and `release_capability`, and shared locks take `acquire_shared_capability`
- Use `references/concurrency.md` for guarded state and an annotated guard

## [09]-[TAIL_CALLS]

Tail calls in a recursion whose depth an input drives state `[[clang::musttail]]`, and Clang fails a marked call it cannot make in tail position, at every optimization level and on every target:
- Marked `return` statements return the call itself, so the recursive case is a statement, never inside `?:` or a lambda
- Caller and callee take the same parameter count and calling convention, with no variadic parameter
- Return and parameter types match up to cv-qualifiers and array bound, the object parameter included
- Every local and parameter in scope is trivially destructible
- Locals end before the call, so a pointer or reference to one passed to the callee is undefined behavior
- Depth holds a bound its caller passes, as a cycle in malformed input turns a stack overflow into an endless loop

## [10]-[C_HEADERS]

C headers state `nothrow` on each entry and a nullability qualifier on each pointer level, and no other attribute:
- Binding generators report attributes outside their handled set (`enum_extensibility`, `flag_enum`, `nonnull`, `visibility`, `warn_unused_result`)
- Nullability qualifiers are type attributes a generator unwraps to their pointer type without a report
- C++ gives a `nothrow` declaration a non-throwing exception specification, so an exception reaching an entry ends the process
- Once a header qualifies one pointer, `-Wnullability-completeness` reports each unqualified pointer level in it
- Use `references/c-abi.md` for the interface these attributes sit on
