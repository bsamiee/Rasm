# [SWIFT_CXX]

Covers direct calls between Swift and C++.

## [01]-[OWNERSHIP_BRIDGING_MACROS]

Value-type macros of `<swift/bridging>` declare ownership, copyability, and escapability:

| [INDEX] | [MACRO]                              | [SWIFT_ATTR]              | [CONTRACT]                                                            |
| :-----: | :----------------------------------- | :------------------------ | :-------------------------------------------------------------------- |
|  [01]   | `SWIFT_SELF_CONTAINED`               | `import_owned`            | Struct owns every referenced resource; safe to return from methods    |
|  [02]   | `SWIFT_RETURNS_INDEPENDENT_VALUE`    | `import_unsafe`           | Method return holds no borrowed pointer to `this` or arguments        |
|  [03]   | `SWIFT_NONCOPYABLE`                  | `~Copyable`               | Imports C++ type as non-copyable move-only Swift struct               |
|  [04]   | `SWIFT_NONCOPYABLE_WITH_DESTROY(fn)` | `~Copyable`, `destroy:fn` | Non-copyable C struct destroyed by `fn(value)` at end of lifetime     |
|  [05]   | `SWIFT_COPYABLE_IF(T...)`            | `copyable_if:T...`        | Template imports as `Copyable` when all listed arguments are copyable |
|  [06]   | `SWIFT_NONESCAPABLE`                 | `~Escapable`              | View type cannot outlive borrowed lifetime scope in Swift             |
|  [07]   | `SWIFT_ESCAPABLE`                    | `Escapable`               | Explicitly marks value escapable under strict memory safety           |
|  [08]   | `SWIFT_ESCAPABLE_IF(T...)`           | `escapable_if:T...`       | Template imports as `Escapable` when listed type args are escapable   |

```cpp
struct SWIFT_SELF_CONTAINED Native_buffer {
    std::vector<std::uint8_t> storage;

    auto bytes() const noexcept __lifetimebound -> std::span<const std::uint8_t> { return storage; }
};

typedef struct SWIFT_NONCOPYABLE_WITH_DESTROY(tile_scratch_release) Tile_scratch {
    void* _Nullable storage;
    std::uint32_t byte_count;
} Tile_scratch;

void tile_scratch_release(Tile_scratch value) noexcept;

template <typename Element>
struct SWIFT_COPYABLE_IF(Element) SWIFT_ESCAPABLE_IF(Element) Box_pair {
    Element first;
    Element second;
};
```

- `SWIFT_NONCOPYABLE_WITH_DESTROY` consumes the final owner by value when its lifetime ends. Moving ownership leaves destruction to the new owner
- Borrowed views into members need lifetime annotations even when the owner is `SWIFT_SELF_CONTAINED`

## [02]-[REFERENCE_AND_SMART_POINTER_MACROS]

Intrusively counted C++ classes and smart pointers become Swift ARC references:

| [INDEX] | [MACRO]                                   | [SWIFT_ATTR]                         | [CONTRACT]                                     |
| :-----: | :---------------------------------------- | :----------------------------------- | :--------------------------------------------- |
|  [01]   | `SWIFT_SHARED_REFERENCE(retain, release)` | `import_reference`, `retain/release` | ARC reference type managed by hooks            |
|  [02]   | `SWIFT_IMMORTAL_REFERENCE`                | `import_reference`, `immortal`       | Singleton object never retained or released    |
|  [03]   | `SWIFT_UNSAFE_REFERENCE`                  | `import_reference`, `unsafe`         | Unmanaged reference flagged unsafe in Swift    |
|  [04]   | `SWIFT_REFCOUNTED_PTR(accessor)`          | `@_refCountedPtr`                    | Bridges smart pointer to reference type        |
|  [05]   | `SWIFT_RETURNS_RETAINED`                  | `returns_retained`                   | Returns `+1` reference; Swift releases at end  |
|  [06]   | `SWIFT_RETURNS_UNRETAINED`                | `returns_unretained`                 | Returns `+0` borrowed reference; Swift retains |
|  [07]   | `SWIFT_RETURNED_AS_UNRETAINED_BY_DEFAULT` | `returned_as_unretained_by_default`  | Default `+0` convention unless marked retained |

```cpp
class SWIFT_SHARED_REFERENCE(node_retain, node_release) SWIFT_RETURNED_AS_UNRETAINED_BY_DEFAULT Document_node
    : public boost::intrusive_ref_counter<Document_node> {
public:
    SWIFT_RETURNS_RETAINED static auto create(std::uint32_t id) noexcept -> Document_node* _Nullable {
        return contain(static_cast<Document_node*>(nullptr), [=] { return boost::intrusive_ptr{new Document_node{id}}.detach(); });
    }

    SWIFT_COMPUTED_PROPERTY auto getIdentifier() const noexcept -> std::uint32_t { return id_; }

private:
    explicit Document_node(std::uint32_t id) noexcept
        : id_{id} {}

    std::uint32_t id_;
};

inline auto node_retain(Document_node* _Nonnull node) noexcept -> void { intrusive_ptr_add_ref(node); }

inline auto node_release(Document_node* _Nonnull node) noexcept -> void { intrusive_ptr_release(node); }

template <typename Target>
struct SWIFT_REFCOUNTED_PTR(.get) Ref_ptr {
    boost::intrusive_ptr<Target> held;

    Ref_ptr(Target* _Nullable raw) noexcept
        : held{raw} {}

    auto get() const noexcept -> Target* _Nullable { return held.get(); }
};
```

- `contain` maps allocation failure to null at the factory boundary
- Mark a public constructor or a static factory `SWIFT_RETURNS_RETAINED` when it hands Swift a new reference
- Use a factory that contains exceptions when allocation or construction can fail
- Swift passes reference arguments to C++ at `+0` for the call. Retain explicitly to store an argument
- Provide a retaining constructor and a borrowing accessor for a bridged smart pointer. Annotate both `_Nonnull` for types without a null state
- Smart pointers passed by value bridge as the underlying reference type. Use `asReference` to explicitly convert a smart pointer in Swift
- Returning a shared reference from Swift to C++ transfers one reference to the C++ caller

## [03]-[API_PROJECTION_AND_SAFETY_MACROS]

Macros of names, protocols, properties, concurrency, access, and safety:

| [INDEX] | [MACRO]                                  | [SWIFT_ATTR_OR_EFFECT]     | [CONTRACT]                                                    |
| :-----: | :--------------------------------------- | :------------------------- | :------------------------------------------------------------ |
|  [01]   | `SWIFT_NAME(name)`                       | `swift_name(#name)`        | Renames function, method, enum case, or property in Swift     |
|  [02]   | `SWIFT_CONFORMS_TO_PROTOCOL(Mod.Proto)`  | `conforms_to:Mod.Proto`    | Conforms C++ class or specialization to Swift protocol        |
|  [03]   | `SWIFT_COMPUTED_PROPERTY`                | `import_computed_property` | Projects `getFoo()` / `setFoo(_:)` methods as Swift `var foo` |
|  [04]   | `SWIFT_MUTATING`                         | `mutating`                 | Marks `const` C++ method with `mutable` state as `mutating`   |
|  [05]   | `SWIFT_UNCHECKED_SENDABLE`               | `@Sendable`                | Imports audited C++ class/struct as `@unchecked Sendable`     |
|  [06]   | `SWIFT_PRIVATE_FILEID("Mod/File.swift")` | `private_fileid:...`       | Grants `private` C++ member access to one Swift source file   |
|  [07]   | `SWIFT_UNSAFE`                           | `unsafe`                   | Marks API unsafe under `.strictMemorySafety()`                |
|  [08]   | `SWIFT_SAFE`                             | `safe`                     | Marks audited API safe under `.strictMemorySafety()`          |
|  [09]   | `SWIFT_NO_SAFE_WRAPPER`                  | `no_safe_wrapper`          | Suppresses synthesized `Span` wrapper over raw pointers       |

- Apply `SWIFT_COMPUTED_PROPERTY` to the getter and its matching setter when present
- Audit every reference and mutation path before declaring `Sendable` or using `SWIFT_SAFE`

## [04]-[BOUNDS_AND_LIFETIME]

Annotate C buffers and C++ views for `Span` or `MutableSpan` overloads, which Swift synthesizes with no feature flag. Pass `-strict-memory-safety` to diagnose unsafe uses when type-checking the Swift client.

```c
#include <stddef.h>
#include <stdint.h>
#include <ptrcheck.h>
#include <lifetimebound.h>

[[gnu::nothrow]] uint32_t checksum_bytes(const uint8_t* _Nonnull __counted_by(count) bytes __noescape, size_t count);
```

- Pair `__counted_by(count)` with `__noescape` when the callee accesses the input only during the call
- `_Nullable` pointers with `__counted_by` import as a nonoptional `Span`, and null then stands for a zero count alone
- Use `__sized_by(byte_count)` for byte extents and `__counted_by_or_null(n)` when null stands for an absent buffer regardless of count
- Tie a returned `std::span` to its owner with `__lifetimebound`, which removes the default overload of its whole function
- Use `__lifetime_capture_by` when an argument's borrow is stored in another argument or in `this`
- Safe Swift overloads read bounds on parameters, results, and `this` alone, so record fields and output pointers need their own accessor
- Keep storage from moving or disappearing through aliases while a borrowed span is live

Targets wrapping lifetime-bound functions enable experimental feature `SafeInteropWrappers`, which imports `__lifetimebound` results as borrowed `Span` values and keeps a `_Nullable` pointer's `Span` optional. Swift will not stabilize it, so other targets leave it off:

```swift
func hashBytes(_ buffer: borrowing Native_buffer) -> UInt64 {
    let view: Span<UInt8> = buffer.bytes()
    return view.indices.reduce(UInt64(0)) { acc, index in acc &* 131 &+ UInt64(view[index]) }
}
```

## [05]-[CPP_APINOTES]

When headers cannot carry `<swift/bridging>` directly, add C++-specific safety, availability, and value-ownership rules in `<ModuleName>.apinotes`:

```yaml
---
Name: PacketEngine
Tags:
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
- For a method's `Lifetimebound: true` parameter entry, `Position: -1` denotes `this`
- `Where: { Parameters: [int, float] }` on an entry selects one C++ overload under Swift 6.5, and fails the whole module under Swift 6.4

## [06]-[REVERSE_INTEROP]

Generate `<Module>-Swift.h` with `-emit-clang-header-path` and C++ interoperability enabled. C++ calls Swift functions and methods through the generated module namespace.

```swift
public struct WindowMetrics {
    public let width: Double
    public let height: Double
    public init(width: Double, height: Double) { self.width = width; self.height = height }
    public func aspect() -> Double { height > 0 ? width / height : 1.0 }
}
```

```cpp
#include "LayoutEngine-Swift.h"

auto window_ratio(double width, double height) noexcept -> double { return LayoutEngine::WindowMetrics::init(width, height).aspect(); }
```

- Generated headers expose supported Swift classes, structs, functions, and enums with at most one associated value per case
- Swift `Optional<T>`, `String`, and `Array<T>` project into `swift::Optional`, `swift::String`, and `swift::Array` in C++
- Adapt unsupported Swift signatures at a synchronous, nonthrowing boundary with representable arguments and results

## [07]-[CONSTRAINTS]

| [INDEX] | [CPP_CONSTRUCT]                      | [SWIFT_INTEROP_BEHAVIOR]                                                |
| :-----: | :----------------------------------- | :---------------------------------------------------------------------- |
|  [01]   | `std::expected<T, E>`                | Project status and value explicitly                                     |
|  [02]   | `std::variant<Ts...>`                | Expose case accessors or a C tagged union                               |
|  [03]   | Unsupported compiler features        | Keep implementation in `.cpp` behind importable declarations            |
|  [04]   | `std::function`                      | Swift closures can initialize imported concrete specializations         |
|  [05]   | Throwing C++ constructors or methods | Contain exceptions in C++ before returning to Swift                     |
|  [06]   | C++ class inheritance                | Inherited members import on the concrete type                           |
|  [07]   | Class template                       | Expose a concrete specialization (`using Buffer = std::vector<float>;`) |
|  [08]   | Scoped `enum class`                  | Imports as a Swift enum with raw values                                 |

- `CxxStdlib` supplies conversions for common types such as `std::string`, `std::vector<T>`, and `std::map<K, V>`
- Import headers through a Clang module map. Swift cannot import C++ named modules
- Enable C++ interoperability for SwiftPM clients even when a dependency uses `internal import` for C++
