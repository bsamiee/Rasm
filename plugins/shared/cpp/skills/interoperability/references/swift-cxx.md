# [SWIFT_CXX]

Covers direct Swift C++26 interoperability, all `<swift/bridging>` annotations, `<ptrcheck.h>` and `<lifetimebound.h>` bounds contracts, C++ `.apinotes`, `-Swift.h` reverse exports, and the exclusion matrix.

## [01]-[OWNERSHIP_BRIDGING_MACROS]

Value-type bridging macros in `<swift/bridging>` declare ownership, copyability, and escapability so Swift enforces move-only and lifetime rules directly:

| [INDEX] | [MACRO]                              | [SWIFT_ATTR]              | [CONTRACT]                                                            |
| :-----: | :----------------------------------- | :------------------------ | :-------------------------------------------------------------------- |
|  [01]   | `SWIFT_SELF_CONTAINED`               | `import_owned`            | Struct owns every referenced resource; safe to return from methods    |
|  [02]   | `SWIFT_RETURNS_INDEPENDENT_VALUE`    | `import_unsafe`           | Method return holds no borrowed pointer to `this` or arguments        |
|  [03]   | `SWIFT_NONCOPYABLE`                  | `~Copyable`               | Imports C++ type as non-copyable move-only Swift struct               |
|  [04]   | `SWIFT_NONCOPYABLE_WITH_DESTROY(fn)` | `~Copyable`, `destroy:fn` | Non-copyable C struct invoking `fn(value)` when consumed              |
|  [05]   | `SWIFT_COPYABLE_IF(T...)`            | `copyable_if:T...`        | Template imports as `Copyable` when all listed arguments are copyable |
|  [06]   | `SWIFT_NONESCAPABLE`                 | `~Escapable`              | View type cannot outlive borrowed lifetime scope in Swift             |
|  [07]   | `SWIFT_ESCAPABLE`                    | `Escapable`               | Explicitly marks value escapable under strict memory safety           |
|  [08]   | `SWIFT_ESCAPABLE_IF(T...)`           | `escapable_if:T...`       | Template imports as `Escapable` when listed type args are escapable   |

```cpp
struct SWIFT_NONCOPYABLE SWIFT_SELF_CONTAINED Native_buffer {
    Native_buffer(const Native_buffer&) = delete;
    auto operator=(const Native_buffer&) -> Native_buffer& = delete;
    Native_buffer(Native_buffer&&) = default;
    auto operator=(Native_buffer&&) -> Native_buffer& = default;
    ~Native_buffer() = default;
    SWIFT_COMPUTED_PROPERTY auto getSize() const noexcept -> std::uint32_t;
    SWIFT_RETURNS_INDEPENDENT_VALUE auto bytes() const noexcept -> std::span<const std::uint8_t>;
};

typedef struct SWIFT_NONCOPYABLE_WITH_DESTROY(tile_scratch_release) Tile_scratch {
    void* storage;
    std::uint32_t byte_count;
} Tile_scratch;

template <typename Element>
struct SWIFT_COPYABLE_IF(Element) SWIFT_ESCAPABLE_IF(Element) Box_pair { Element first; Element second; };
```

- Deleting copy operations suppresses implicit move operations, so Swift requires defaulted move members and a destructor beside `SWIFT_NONCOPYABLE`
- `SWIFT_NONCOPYABLE_WITH_DESTROY` passes the struct by value to its destroy function when Swift consumes the variable
- `SWIFT_COPYABLE_IF` and `SWIFT_ESCAPABLE_IF` preserve conditional `Copyable` and `Escapable` conformances for generic containers
- Methods returning `std::span` or raw pointers over member storage without `SWIFT_RETURNS_INDEPENDENT_VALUE` need `__lifetimebound`

## [02]-[REFERENCE_AND_SMART_POINTER_MACROS]

Intrusively reference-counted C++ classes and smart pointers bridge into Swift ARC references using seven annotations:

| [INDEX] | [MACRO]                                   | [SWIFT_ATTR]                         | [CONTRACT]                                     |
| :-----: | :---------------------------------------- | :----------------------------------- | :--------------------------------------------- |
|  [01]   | `SWIFT_SHARED_REFERENCE(retain, release)` | `import_reference`, `retain/release` | ARC reference type managed by free hooks       |
|  [02]   | `SWIFT_IMMORTAL_REFERENCE`                | `import_reference`, `immortal`       | Singleton object never retained or released    |
|  [03]   | `SWIFT_UNSAFE_REFERENCE`                  | `import_reference`, `unsafe`         | Unmanaged reference flagged unsafe in Swift    |
|  [04]   | `SWIFT_REFCOUNTED_PTR(accessor)`          | `@_refCountedPtr`                    | Bridges smart pointer to reference type        |
|  [05]   | `SWIFT_RETURNS_RETAINED`                  | `returns_retained`                   | Returns `+1` reference; Swift releases at end  |
|  [06]   | `SWIFT_RETURNS_UNRETAINED`                | `returns_unretained`                 | Returns `+0` borrowed reference; Swift retains |
|  [07]   | `SWIFT_RETURNED_AS_UNRETAINED_BY_DEFAULT` | `returned_as_unretained_by_default`  | Default `+0` convention unless marked retained |

```cpp
class SWIFT_SHARED_REFERENCE(node_retain, node_release) SWIFT_RETURNED_AS_UNRETAINED_BY_DEFAULT Document_node {
public:
    SWIFT_RETURNS_RETAINED static auto create(std::uint32_t id) noexcept -> Document_node*;
    SWIFT_COMPUTED_PROPERTY auto getIdentifier() const noexcept -> std::uint32_t { return id_; }
    friend auto node_retain(Document_node* node) noexcept -> void { if (node != nullptr) node->refs_.fetch_add(1, std::memory_order::relaxed); }
    friend auto node_release(Document_node* node) noexcept -> void { if (node != nullptr && node->refs_.fetch_sub(1, std::memory_order::acq_rel) == 1) delete node; }
private:
    std::atomic<std::uint32_t> refs_{1};
    std::uint32_t id_{0};
};
```

```cpp
template <typename Target>
struct SWIFT_REFCOUNTED_PTR(.get) Ref_ptr {
    Ref_ptr(Target* raw) noexcept : ptr_{raw} { node_retain(ptr_); }
    Ref_ptr(const Ref_ptr& other) noexcept : ptr_{other.ptr_} { node_retain(ptr_); }
    ~Ref_ptr() noexcept { node_release(ptr_); }
    auto get() const noexcept -> Target* { return ptr_; }
private:
    Target* ptr_;
};
```

- `SWIFT_SHARED_REFERENCE` hooks handle null defensively because Swift ARC teardown calls can pass valid or cleared pointers
- `SWIFT_RETURNED_AS_UNRETAINED_BY_DEFAULT` keeps `+0` accessors clean while requiring `SWIFT_RETURNS_RETAINED` on `create()` factories
- `SWIFT_REFCOUNTED_PTR(.get)` requires a `+0` retaining constructor and non-retaining `.get()`, bridging smart pointers directly
- Swift cannot invoke C++ constructors on `SWIFT_SHARED_REFERENCE` classes; expose static `SWIFT_RETURNS_RETAINED` factories

## [03]-[API_PROJECTION_AND_SAFETY_MACROS]

Nine remaining `<swift/bridging>` macros customize naming, protocols, computed properties, mutability, concurrency, private access, and safety:

| [INDEX] | [MACRO]                                  | [SWIFT_ATTR_OR_EFFECT]     | [CONTRACT]                                                    |
| :-----: | :--------------------------------------- | :------------------------- | :------------------------------------------------------------ |
|  [01]   | `SWIFT_NAME(name)`                       | `swift_name(#name)`        | Renames function, method, enum case, or property in Swift     |
|  [02]   | `SWIFT_CONFORMS_TO_PROTOCOL(Mod.Proto)`  | `conforms_to:Mod.Proto`    | Conforms C++ class or specialization to Swift protocol        |
|  [03]   | `SWIFT_COMPUTED_PROPERTY`                | `import_computed_property` | Projects `getFoo()` / `setFoo(_:)` methods as Swift `var foo` |
|  [04]   | `SWIFT_MUTATING`                         | `mutating`                 | Marks `const` C++ method with `mutable` state as `mutating`   |
|  [05]   | `SWIFT_UNCHECKED_SENDABLE`               | `@Sendable`                | Imports thread-safe C++ class/struct as `@unchecked Sendable` |
|  [06]   | `SWIFT_PRIVATE_FILEID("Mod/File.swift")` | `private_fileid:...`       | Grants `private` C++ member access to one Swift source file   |
|  [07]   | `SWIFT_UNSAFE`                           | `unsafe`                   | Marks API unsafe under `.strictMemorySafety()`                |
|  [08]   | `SWIFT_SAFE`                             | `safe`                     | Marks audited API safe under `.strictMemorySafety()`          |
|  [09]   | `SWIFT_NO_SAFE_WRAPPER`                  | `no_safe_wrapper`          | Suppresses synthesized `Span` wrapper over raw pointers       |

- `SWIFT_COMPUTED_PROPERTY` applies to `getX()` / `isReady()` getters and matching `setX(v)` setters, placed before the return type
- `SWIFT_CONFORMS_TO_PROTOCOL(Swift.Sendable)` validates member signatures when Swift compiles the importing module
- `SWIFT_PRIVATE_FILEID` lets a Swift extension in the named file touch private C++ fields without exposing them package-wide
- `SWIFT_SAFE` on a C++ helper wrapping bounded pointers suppresses redundant `unsafe` keywords at Swift call sites

## [04]-[BOUNDS_AND_LIFETIME]

Under `.strictMemorySafety()`, Swift's Clang importer turns pointers annotated with `<ptrcheck.h>` and `<lifetimebound.h>` into bounds-checked `Span` and `MutableSpan` overloads:

```c
#if __has_include(<ptrcheck.h>)
#include <ptrcheck.h>
#elif !defined(__counted_by)
#define __counted_by(n)
#define __sized_by(n)
#endif
#if __has_include(<lifetimebound.h>)
#include <lifetimebound.h>
#elif !defined(__lifetimebound)
#define __lifetimebound
#define __noescape
#endif

[[gnu::nothrow]] uint32_t checksum_bytes(const uint8_t* _Nonnull __counted_by(count) __noescape bytes, size_t count);
```

- `#if __has_include(<ptrcheck.h>)` and `<lifetimebound.h>` keep headers portable across Apple Clang, LLVM `clang-tidy`, and ClangSharp
- Pairing `__counted_by(count)` with `__noescape` instructs Swift to emit a safe `Span<UInt8>` or `MutableSpan<UInt8>` overload
- `__sized_by(byte_count)` annotates byte-counted buffers; `__counted_by_or_null(n)` allows `NULL` with nonzero counts
- `__lifetimebound` on a C++ parameter or `this` binds returned `std::span` / references, catching dangling views at compile time
- Crossing directly with `std::span<const T>` in C++ interop converts via `Span(_unsafeCxxSpan:)` inside an explicit `unsafe` boundary:

```swift
func hashBytes(_ cxxSpan: Cxx_bytes_span) -> UInt64 {
    let view: Span<UInt8> = unsafe Span(_unsafeCxxSpan: cxxSpan)
    return view.indices.reduce(UInt64(0)) { acc, index in acc &* 131 &+ UInt64(view[index]) }
}
```

## [05]-[CPP_APINOTES]

When headers cannot carry `<swift/bridging>` directly, add C++-specific safety, availability, and value-ownership rules in `<ModuleName>.apinotes`:

```yaml
---
Name: PacketEngine
Classes:
- Name: Packet_scratch
  SwiftCopyable: false
  SwiftDestroyOp: packet_scratch_release
Functions:
- Name: packet_engine_checksum
  SwiftSafety: safe
- Name: packet_engine_raw_log
  Availability: nonswift
```

- `SwiftSafety: safe` or `unsafe` overrides `.strictMemorySafety()` checks for audited C/C++ declarations
- `Availability: nonswift` hides incompatible C++ overloads (variadic functions, raw owning pointers) from Swift cleanly
- `SwiftCopyable: false` and `SwiftDestroyOp` project non-intrusive `~Copyable` C/C++ resource types without modifying vendor headers

## [06]-[REVERSE_INTEROP]

C++ consumes Swift types and functions through `-Swift.h` (`-emit-clang-header-path`), exposing functions with `@_expose(Cxx)` or `@c`:

```swift
@_expose(Cxx)
public struct WindowMetrics {
    public let width: Double
    public let height: Double
    public init(width: Double, height: Double) { self.width = width; self.height = height }
    public func aspect() -> Double { height > 0 ? width / height : 1.0 }
}
```

```cpp
#include "LayoutEngine-Swift.h"

auto window_ratio(double width, double height) noexcept -> double {
    return LayoutEngine::WindowMetrics::init(width, height).aspect();
}
```

- Non-throwing Swift functions, value structs, payload-free enums, and `final class` types bridge into `<Module>-Swift.h`
- Swift `Optional<T>`, `String`, and `Array<T>` project into `swift::Optional`, `swift::String`, and `swift::Array` in C++
- Throwing, `async`, generic, or existential Swift APIs do not bridge directly; adapt them via `@c` freestanding exports
- Swift `@c` functions stay independent of C++ interop mode, keeping C and Objective-C++ callers free of `.interoperabilityMode(.Cxx)`

## [07]-[EXCLUSIONS_AND_CONSTRAINTS]

| [INDEX] | [CPP_CONSTRUCT]                       | [SWIFT_INTEROP_BEHAVIOR]                                             |
| :-----: | :------------------------------------ | :------------------------------------------------------------------- |
|  [01]   | `std::expected<T, E>`                 | Not ergonomically bridged; convert to status + out/value at C ABI    |
|  [02]   | `std::variant<Ts...>`                 | Not projected as Swift enum; wrap behind accessor or C tagged union  |
|  [03]   | `std::mdspan`, C++26 reflection       | Rejected or unavailable in Clang importer; keep internal to `.cpp`   |
|  [04]   | `std::move_only_function`             | Unavailable; accept function pointers or Swift `@convention(c)`      |
|  [05]   | Throwing C++ constructors / methods   | `try`/`throw` inside C++ called from Swift terminates via `abort`    |
|  [06]   | Virtual or inherited base classes     | Virtual base classes do not import; flatten or wrap as C handle      |
|  [07]   | Variadic templates / fold expressions | Uninstantiated templates ignored; expose concrete `using` aliases    |
|  [08]   | Scoped `enum class`                   | Imports as open Swift `RawRepresentable` struct without exhaustivity |

- Instantiate C++ class templates via `using` aliases (`using Cxx_bytes_span = std::span<const std::uint8_t>;`) so Swift sees nominal types
- `import CxxStdlib` bridges `std::string`, copyable `std::vector<T>`, and `std::map<K, V>`; convert at boundaries rather than exposing `std.*`
