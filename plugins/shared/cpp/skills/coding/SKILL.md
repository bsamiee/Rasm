---
name: coding
description: "Use when writing or reviewing C++ or Objective-C++, covering functional value design, std::expected, ranges, and boundary safety"
---

# [CPP_CODING]

Covers C++26 and Objective-C++ library architecture, value ownership, error boundaries, and build tool integration. Read `docs/functional/Cpp.md` in full for expression patterns, shapes, ranges, senders, and reflection, and `docs/Naming.md` for naming rules.

Use `cpp:build` for CMake, vcpkg, presets, and sanitizers, `cpp:interoperability` for C ABI headers and cross-language bindings, `cpp:metal` for Metal Shading Language kernels and host encoders, and `cpp:debugging` for runtime failures and crash reports.

## [01]-[MODULE_AND_HEADER_BOUNDARIES]

Each domain concept owns one header and implementation unit with narrow public APIs and explicit dependency direction:
- Public headers expose value types, concepts, refusal enumerations, and free operations in the owning namespace found by ADL
- Isolate host SDK types (Objective-C++, AppKit, Rhino, Unreal, Metal) in `.mm` or private headers so domain headers compile without host SDKs
- Keep C ABI exports in `.h` headers with plain-data types, explicit status codes, and zero C++ exceptions or owning raw pointers
- Avoid umbrella headers, catch-all dirs (`utils`/`helpers`/`common`), and 1-file mini-folders; group boundary units by domain (`runtime/`, `events/`)

## [02]-[OWNERSHIP_AND_LIFETIME]

Every resource has one deterministic RAII owner and every view borrows without taking ownership:

| [INDEX] | [ROLE]                   | [FORM]                                                     |
| :-----: | :----------------------- | :--------------------------------------------------------- |
|  [01]   | Exclusive C/host handle  | `std::unique_ptr<T, CustomDeleter>` with stateless deleter |
|  [02]   | Contiguous borrowed view | `std::span<const T>`, `std::string_view`                   |
|  [03]   | Borrowed callable        | `std::function_ref<R(Args...) const>`                      |
|  [04]   | Owned move-only callable | `std::move_only_function<R(Args...)>`                      |
|  [05]   | Recursive value member   | `std::indirect<T>` or `std::polymorphic<Base>`             |
|  [06]   | C out-parameter fill     | `std::out_ptr` or `std::inout_ptr` into an owning handle   |

- Prefer immutable values passed by value or `const&` and returned by value; use `std::optional<T&>` or `std::expected<T, E>` over out-params
- Mark single-argument constructors `explicit`, non-throwing operations `noexcept`, and outcome-returning functions `[[nodiscard]]`
- Prefer `constexpr`/`consteval` where inputs allow, and localize Objective-C++ ARC bridging (`__bridge`, `CFBridgingRetain`/`Release`)

## [03]-[ERROR_BOUNDARIES]

Domain functions return `std::expected<T, E>` for expected failure, `std::optional<T>` for absence without reason, and C++26 contracts (`pre`, `post`, `contract_assert`) for violated preconditions:
- Keep `try`/`catch` at host, C ABI, or third-party boundaries (`custom-try-boundary`), translating once to refusal values or status codes
- Never silently drop errors inside empty `catch (...)` blocks or convert expected failures into sentinel integers (`-1`, `nullptr`, empty string)
- Prefer strongly typed refusal enums or variant error values over prose strings; format human-readable messages once at boundary reporting sites

## [04]-[RANGES_AND_COMPOSITION]

Prefer standard library algorithms, views, and value pipelines over raw index loops and manual buffer mutation:
- Pass views by value or forwarding reference (never `const&`), as `views::filter`, `views::drop_while`, and `views::chunk_by` cache `begin()`
- Materialize views via `std::ranges::to<Container>()` at ownership boundaries in place of manual `reserve` and `push_back` loops
- Collapse repeated enum or struct code via reflection (`std::meta`), structured-binding packs, or templates over preprocessor macros
- Keep `.clang-tidy` (`custom-*` checks) and `clang-format` clean without `NOLINT` suppressions; fix or rebuild wrong checks at source
