# [ATTRIBUTES]

Covers attributes declarations take and keep out, each with the check, pass, or generator reading it.

## [01]-[RULES]

Declarations carry each required attribute wherever its case holds, and an attribute neither table names stays off Rasm declarations:
- Rows hold attributes Apple clang 21.0.0 and LLVM 23.1.6 both implement in one spelling, as shared packages build under both
- Standard attributes take `[[...]]`, and Clang and GCC attributes take `[[clang::...]]` and `[[gnu::...]]`
- Thread-safety attributes take the GNU spelling `__attribute__((...))`, as `guarded_by`, `pt_guarded_by`, and `locks_excluded` have no other
- Clang parses a class member's GNU attributes after the class body and `[[...]]` in place, so a GNU argument alone names a member declared below
- C face headers take the GNU spelling, as ClangSharp parses them as C17, which has no `[[...]]` syntax
- `vector_size` takes the GNU spelling GCC's and Clang's vector documentation writes
- Readers Clang leaves off (`-Wmissing-noreturn`, `-Wthread-safety`, `-Wfunction-effects`) come from the warning set of `.config/cmake/package.cmake`
- Units built outside that set (an Unreal module) leave those attributes unchecked

## [02]-[REQUIRED]

Each attribute states a fact its reader checks or acts on, and a bare name takes the GNU spelling `__attribute__((<name>))`:

| [INDEX] | [ATTRIBUTE]                         | [DECLARATION]                                    | [READER]                                        |
| :-----: | :---------------------------------- | :----------------------------------------------- | :---------------------------------------------- |
|  [01]   | `[[clang::lifetimebound]]`          | Parameter a result can refer to                  | `-Wdangling`                                    |
|  [02]   | `[[clang::lifetime_capture_by(p)]]` | Parameter a call stores into parameter `p`       | `-Wdangling-capture`                            |
|  [03]   | `[[gsl::Pointer]]`                  | Class viewing storage another object owns        | `-Wdangling-gsl`                                |
|  [04]   | `[[gsl::Owner]]`                    | Class owning storage a view constructs over      | `-Wdangling-gsl`                                |
|  [05]   | `= delete("<reason>")`              | Deleted function                                 | Call diagnostic quoting it                      |
|  [06]   | `[[noreturn]]`                      | Function no path returns from                    | `-Wmissing-noreturn`                            |
|  [07]   | `[[clang::trivial_abi]]`            | Hand-written owner whose address nothing records | Calling convention                              |
|  [08]   | `[[clang::flag_enum]]`              | Enumeration combining enumerators bitwise        | `-Wflag-enum`, `-Wswitch`, `-Wassign-enum`      |
|  [09]   | `noexcept [[clang::nonblocking]]`   | Frame path sending no Objective-C message        | `-Wfunction-effects`                            |
|  [10]   | `[[clang::musttail]]`               | Tail call in recursion an input deepens          | Error where no tail call fits                   |
|  [11]   | `[[gnu::cold]]`                     | Function holding cold work a hot path calls      | Branch weights                                  |
|  [12]   | `guarded_by(m)`                     | Data member mutex `m` guards                     | `-Wthread-safety`                               |
|  [13]   | `pt_guarded_by(m)`                  | Pointer member whose target `m` guards           | `-Wthread-safety`                               |
|  [14]   | `requires_capability(m)`            | Member function its callers run holding `m`      | `-Wthread-safety`                               |
|  [15]   | `locks_excluded(m)`                 | Member function locking `m`                      | `-Wthread-safety`                               |
|  [16]   | `capability("mutex")`               | Lock type libc++ leaves unannotated              | `-Wthread-safety`                               |
|  [17]   | `scoped_lockable`                   | Guard holding such a lock for its scope          | `-Wthread-safety`                               |
|  [18]   | `acquire_capability`                | Member locking such a lock                       | `-Wthread-safety`                               |
|  [19]   | `release_capability`                | Member unlocking such a lock                     | `-Wthread-safety`                               |
|  [20]   | `vector_size(n)`                    | Lane type of a SIMD kernel                       | Code generation                                 |
|  [21]   | `nothrow`                           | C face entry                                     | Exception specification, `custom-c-export`      |
|  [22]   | `_Nonnull`, `_Nullable`             | Each pointer level of a C face header            | `custom-c-export`, `-Wnullability-completeness` |

- `-Wmissing-noreturn` reports a function that could carry `[[noreturn]]`, and `-Winvalid-noreturn` one carrying it that can return
- `-Wflag-enum` reports an enumerator outside the union of the single-bit enumerators, and `-Wswitch` and `-Wassign-enum` accept a constant combining them
- `[[gnu::cold]]` makes each block calling the function cold in branch weights, and profile data overrides it where present

## [03]-[BANNED]

Banned forms take the form beside them, and `custom-attribute-ban` reports each one a query can read:

| [INDEX] | [BANNED]                                                                              | [IN_PLACE]                                      |
| :-----: | :------------------------------------------------------------------------------------ | :---------------------------------------------- |
|  [01]   | `[[nodiscard]]`, `warn_unused_result` in every spelling                               | `bugprone-unused-return-value`                  |
|  [02]   | `[[maybe_unused]]`, `gnu::unused`                                                     | Deletion, unnamed parameter, `_` binding        |
|  [03]   | `[[fallthrough]]`, `clang::fallthrough`                                               | Adjacent `case` labels                          |
|  [04]   | `[[deprecated]]`, `gnu::deprecated`                                                   | Deletion with each consumer rebuilt             |
|  [05]   | `[[likely]]`, `[[unlikely]]`, `__builtin_expect`, `__builtin_expect_with_probability` | `[[gnu::cold]]` function                        |
|  [06]   | `gnu::hot`, `noinline`, `always_inline`, `gnu::flatten`, `clang::optnone`             | Optimizer's own choice                          |
|  [07]   | `#pragma clang loop`, `#pragma unroll`, `clang::code_align`                           | Optimizer's own choice, explicit lanes          |
|  [08]   | `gnu::pure`, `gnu::const`                                                             | Definition the caller's unit sees               |
|  [09]   | `[[assume]]`, `__builtin_assume`                                                      | Invariant a constructor checks                  |
|  [10]   | `gnu::nonnull`, `gnu::returns_nonnull`                                                | Reference, `std::optional<T&>`, `_Nonnull`      |
|  [11]   | `_Null_unspecified`, `_Nullable_result`, `#pragma clang assume_nonnull`               | `_Nonnull` or `_Nullable` on each pointer level |
|  [12]   | `enum_extensibility`                                                                  | Plain enumeration                               |
|  [13]   | `gnu::visibility`, `clang::type_visibility`                                           | Exports `c-abi.md` states                       |
|  [14]   | `nothrow` outside a C face header                                                     | `noexcept`                                      |
|  [15]   | `clang::no_thread_safety_analysis`, `clang::no_destroy`                               | Cause fixed                                     |
|  [16]   | `no_sanitize` in every spelling, `disable_sanitizer_instrumentation`                  | Cause fixed                                     |
|  [17]   | `clang::suppress`, `gsl::suppress`, `clang::unsafe_buffer_usage`                      | Cause fixed                                     |
|  [18]   | `clang::uninitialized`, `[[indeterminate]]`                                           | Storage its caller passes                       |
|  [19]   | `lifetime_capture_by` of `this`, `global`, or `unknown` in either spelling            | By-value parameter, `lifetimebound` constructor |
|  [20]   | `clang::noescape`                                                                     | Parameter form of the ownership table           |
|  [21]   | `clang::nonallocating`                                                                | `nonblocking` on a frame path                   |
|  [22]   | `clang::blocking`, `clang::allocating`                                                | No attribute                                    |
|  [23]   | `acquired_before`, `acquired_after`                                                   | One mutex per locked call                       |
|  [24]   | `[[no_unique_address]]`, `msvc::no_unique_address`                                    | Plain member                                    |
|  [25]   | `[[carries_dependency]]`                                                              | `memory_order_acquire`                          |
|  [26]   | `gnu::packed`                                                                         | Fields in descending alignment                  |
|  [27]   | `gnu::constructor`, `gnu::destructor`                                                 | Face's opening entry                            |

- `[[nodiscard]]`: `bugprone-unused-return-value` reports each discarded result of a `rasm::` function or outcome type, where the attribute lets `(void)` discard
- `[[maybe_unused]]`: it silences `-Wunused-*` over a declaration that goes, and `_` names a discarded binding on both compilers
- `[[fallthrough]]`: arms return their value, cases sharing an arm list their labels together with no statement between, and `-Wimplicit-fallthrough` reports the rest
- `[[deprecated]]`: a removal deletes every mention and rebuilds each consumer in one change, leaving no declaration to warn from
- `[[likely]]`: Clang honors it on an `if` or `else` substatement, a `for` or `while` body, or a `case` label alone, ignores it under profile data and at `-O0`, and `?:` has no statement for it
- `gnu::hot` and inlining directives: each overrules the optimizer with an unmeasured choice, and `hot` overrides profile data besides
- Loop pragmas: each fixes a choice the cost model makes per target (vectorize, unroll, align), and kernels widen through the lanes `memory.md` states
- `gnu::pure`, `gnu::const`: Clang checks neither against the body, so a false one miscompiles callers, and the optimizer infers either from a visible body
- `[[assume]]`: a false assumption is undefined behavior, and Clang's attribute reference states a true one can slow code
- `gnu::nonnull`: a null argument becomes undefined behavior the optimizer reads, where Clang emits no `nonnull` for a `_Nonnull` pointer
- `_Null_unspecified` leaves a pointer undecided, `_Nullable_result` serves Swift's importer alone, and `assume_nonnull` makes each unqualified pointer `_Nonnull` silently
- `enum_extensibility`: Clang treats an enumeration without it as closed, `closed` restating that default
- `visibility`: the link step's export list (`-exported_symbol,_rasm_*`, an ELF version script) states exports
- `nothrow` outside a face: `noexcept` states the same exception specification in the language
- Suppressions: each silences a check over the code it flags, and `unsafe_buffer_usage` on a function silences `-Wunsafe-buffer-usage` inside it
- `clang::uninitialized`: it reopens reads of indeterminate stack values the `-ftrivial-auto-var-init` of `.config/cmake/hardening.cmake` closes, and neither compiler implements `[[indeterminate]]`
- `lifetime_capture_by` special entities: Apple clang 21 spells them as arguments alone, and LLVM 23 reports that form under `-Wdeprecated-attributes`
- `clang::noescape`: ownership's parameter forms state that a reference or view parameter is read before return, and marking some implies the rest escape
- `clang::nonallocating`: a `std::mutex` lock is a call to a function defined elsewhere, which it refuses as `nonblocking` does, leaving function-local `static` variables its one difference
- `clang::blocking`, `clang::allocating`: they disable inference alone, and an unconstrained function states nothing
- `acquired_before`, `acquired_after`: a locked call holds one mutex, so no order exists to state
- `[[no_unique_address]]`: Clang ignores it on MSVC targets and `msvc::no_unique_address` on the others, and no spelling serves every family
- `[[carries_dependency]]`: it pairs with `memory_order_consume`, an order Rasm code never names
- `gnu::packed`: it misaligns members, and `-Waddress-of-packed-member` reports a reference bound to one
- `gnu::constructor`: it runs at load, before any entry can return a status
- Use `references/checks.md` for the forms `custom-attribute-ban` cannot read

## [04]-[LIFETIMES]

Parameters a result can refer to carry `[[clang::lifetimebound]]` after their declarator, and the object parameter carries it after the member's qualifiers and `noexcept`, before a trailing return type:

```cpp
namespace rasm::geometry {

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
- Constructor parameters a constructed view refers to take `lifetimebound`, the constructed object counting as the result
- Members returning the storage a view holds (a `std::span` member's target) leave the object parameter unmarked, as it outlives the view
- Parameters a call stores into another parameter take `[[clang::lifetime_capture_by(<parameter>)]]`
- `-Wdangling-capture` reports a temporary passed to such a parameter and reads one statement, so the named parameter documents the capture alone
- Clang marks `std::span`, `std::string_view`, and `std::reference_wrapper` as `gsl::Pointer`, standard containers, `std::optional`, `std::variant`, and `std::unique_ptr` as `gsl::Owner`, and `std::mdspan` as neither
- Classes viewing storage take `[[gsl::Pointer]]` and owners `[[gsl::Owner]]`, and `-Wdangling-gsl` reports a view built from an owner ending first
- `gsl` attributes take no type argument, as Clang ignores it
- Use `references/ownership.md` for members lending a view through an explicit object parameter

## [05]-[OWNERS]

Hand-written owners take `[[clang::trivial_abi]]` where nothing records their address, as the attribute makes an owner trivial for the purposes of calls:
- Owners pass and return in registers where their fields fit, and a callee taking one by value destroys it, where its caller does otherwise
- Clang can omit the copy or move constructor call that passes one, so an owner whose address a host, pool, or field records takes no attribute
- Clang ignores the attribute with `-Wignored-attributes` on a class with a virtual member, every copy and move deleted, or a base or field non-trivial for calls
- Fields non-trivial for calls include a `std::vector`, a `__weak` Objective-C object, and a `std::unique_ptr`, which libc++ makes trivial at ABI version 2 alone (`_LIBCPP_ABI_ENABLE_UNIQUE_PTR_TRIVIAL_ABI`)
- `std::vector` growth moves owners one by one with or without the attribute, as libc++ relocates trivially copyable elements alone as bytes
- Use `references/types.md` for the owner the attribute sits on

## [06]-[FUNCTION_EFFECTS]

Frame paths, the functions a host calls each frame and every function they call, state `noexcept [[clang::nonblocking]]` after their parameters and before a trailing return type, where they send no Objective-C message:

```cpp
#include <algorithm>
#include <cmath>
#include <cstddef>
#include <numbers>
#include <ranges>
#include <span>

namespace rasm::geometry {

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

`tessellate_circle` writes a rotation widget's circle into storage its caller owns, and `-Wfunction-effects` verifies that it and each callee allocate nothing, lock nothing, and throw nothing. Its lambda and `std::ranges::transform` have definitions in the unit, where the analysis infers their effects, and `std::cos` and `std::sin` are builtins with no known effect, which it accepts:
- Callees qualify by their own attribute, by a definition in the unit the analysis verifies, or as `noreturn` and `noexcept`
- Calls to a function defined in another unit are violations, a `std::mutex` lock included
- Calls through a virtual member, a function pointer, or `std::function` are violations unless the callee's type carries the attribute
- `std::function` drops the attribute and allocates, so a frame path takes its callable as a template parameter
- Objective-C messages, `thread_local` variables, `new`, `throw`, and function-local `static` variables are violations, `static constexpr` included, so a frame path reads a namespace-scope `constexpr` table
- Metal encoding and Rhino SDK calls stay in the host callback around the frame path
- Objective-C methods take no performance constraint, as Clang supports none on them

## [07]-[THREAD_SAFETY]

Guarded fields and the members locking or requiring their mutex carry thread-safety attributes naming it, which `-Wthread-safety` reads one function at a time:
- Fields take `__attribute__((guarded_by(mutex_)))` after their declarator, and a pointer or smart pointer whose target the mutex guards takes `pt_guarded_by(mutex_)`, the pointer itself unguarded
- Member functions take theirs before the declaration (`__attribute__((locks_excluded(mutex_))) auto record(...) -> void`)
- Members locking the mutex take `locks_excluded`, and a call made while holding it is a finding, a self-deadlock on `std::mutex`
- Members their callers run holding the mutex take `requires_capability` and lock nothing, and a call made without it is a finding
- Analysis inlines no call, so a lambda body holds no lock its enclosing function took, and constructors and destructors go unchecked
- Lock types libc++ leaves unannotated read as no lock, so a wrapper marks its class `capability("mutex")` and its guard `scoped_lockable`
- Wrapper members locking and unlocking take `acquire_capability` and `release_capability`
- Use `references/concurrency.md` for guarded state and the locks libc++ annotates

## [08]-[TAIL_CALLS]

Tail calls in a recursion whose depth an input drives carry `[[clang::musttail]]`, and Clang refuses a marked call it cannot make in tail position, at every optimization level and on every target:
- Marked `return` statements return the call itself, so the recursive case is a statement, never inside `?:` or a lambda
- Caller and callee take the same parameter count and calling convention, with no variadic parameter
- Return and parameter types match up to cv-qualifiers and array bound, the object parameter included
- Every local and parameter in scope is trivially destructible
- Locals end before the call, so a pointer or reference to one passed to the callee is undefined behavior
- Depth holds a bound its caller passes, as a cycle in malformed input turns a stack overflow into an endless loop

## [09]-[C_FACES]

C face headers carry `nothrow` on each entry and a nullability qualifier on each pointer level, and no other attribute:
- ClangSharp's generator passes `nothrow` silently and reports each declaration attribute outside its handled set as unsupported
- Unsupported reports (`enum_extensibility`, `flag_enum`, `nonnull`, `visibility`, `warn_unused_result`) each add one to the generator's exit code
- Nullability qualifiers are type attributes the generator unwraps to their pointer type without a report
- C++ gives a `nothrow` declaration a non-throwing exception specification, so an exception reaching an entry ends the process
- Once a header qualifies one pointer, `-Wnullability-completeness` reports each unqualified pointer level in it
- Use `references/c-abi.md` for the face these attributes sit on
