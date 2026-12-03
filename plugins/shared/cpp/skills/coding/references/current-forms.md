# [CURRENT_FORMS]

Covers members replacing older forms, the libraries and standards holding each, and the packages standing in for absent ones.

## [01]-[FORMS]

Forms recalled from an older standard take the member that replaced them. `Clang` marks a language form Apple clang 21 and LLVM 23 compile, `All` a member Xcode's libc++, LLVM's libc++, and the MSVC STL hold, and `Both libc++` one the MSVC STL lacks:

| [INDEX] | [OLDER_FORM]                                          | [CURRENT_FORM]                                                  | [HELD_BY]   |
| :-----: | :---------------------------------------------------- | :-------------------------------------------------------------- | :---------- |
|  [01]   | CRTP base, one overload per `const` or `&&` qualifier | `this Self&& self` parameter, `std::forward_like`               | Clang       |
|  [02]   | Recursive pack template, `std::index_sequence`        | Pack indexing `Ts...[0]`, binding pack `auto [... xs]`, fold    | Clang       |
|  [03]   | Tuple or brace list walked by an index sequence       | `template for` over a tuple, aggregate, or brace list           | LLVM        |
|  [04]   | `= delete` beside a comment                           | `= delete("<reason>")`                                          | Clang       |
|  [05]   | Tag dispatch, `static_assert` over a trait in a body  | Concept, `requires`, `if constexpr (requires { ... })`          | All         |
|  [06]   | Output parameter, `std::pair<T, bool>`, sentinel      | `std::optional`, `std::expected`, aggregate return              | All         |
|  [07]   | Nullable `T*` parameter or return                     | `std::optional<T&>`                                             | Both libc++ |
|  [08]   | `std::stoi`, `strtol`, `sscanf`, stream extraction    | `std::from_chars`, its `ec` parting out of range from malformed | All         |
|  [09]   | Streams, `printf`, `std::to_string`, concatenation    | `std::format`, `std::print`, `std::format_to_n`                 | All         |
|  [10]   | `std::map` or `std::set` read more than written       | `std::flat_map`, `std::flat_set`                                | All         |
|  [11]   | `std::visit` with a visitor class, `std::get`         | Member `visit` over an overload set of lambdas                  | Both libc++ |
|  [12]   | Pointer with a length, row and column arithmetic      | `std::span`, `std::mdspan` indexed `[row, column]`              | All         |
|  [13]   | `std::bind` and its placeholders                      | `std::bind_front`, `std::bind_back`                             | All         |
|  [14]   | Binder storing a function pointer                     | `std::bind_front<f>(args...)`                                   | LLVM        |
|  [15]   | Loop pushing into a container, `std::accumulate`      | `std::ranges::to`, `append_range`, `std::ranges::fold_left`     | All         |
|  [16]   | Fold seeded by an element or run from the back        | `std::ranges::fold_left_first`, `fold_right`                    | LLVM, MSVC  |
|  [17]   | `std::views::iota` from a zero typed as its count     | `std::views::indices(count)`                                    | Both libc++ |
|  [18]   | Counter beside a range                                | `std::views::enumerate`                                         | LLVM, MSVC  |
|  [19]   | Index loop over neighbors or parallel arrays          | `std::views::pairwise`, `adjacent`, `zip`, `chunk_by`           | All         |
|  [20]   | Every nth element by index                            | `std::views::stride`                                            | LLVM, MSVC  |
|  [21]   | Ranges copied into one                                | `std::views::concat`                                            | LLVM        |

## [02]-[LIBRARY_DIFFERENCES]

Code more than one standard library compiles takes the members each of them holds, and a member fewer hold stays in code those compile:
- Configure probes and `requires` expressions pick a member, and a feature-test macro does where its library's documentation states it
- Xcode's libc++ leaves `__cpp_lib_ranges_fold` undefined beside its `fold_left` and defines `__cpp_lib_bind_front` as `202306L` with no `bind_front<f>`
- Positions over every library come from `zip` with `std::views::iota(0UZ, std::ranges::size(range))`, as `enumerate` and `indices` each miss one
- Xcode's libc++ recurses in the `operator==` constraint of a non-void `std::expected` in a container or view, where LLVM's does not (PR160431)
- Iterating a `std::optional` needs `-fexperimental-library` in both libc++ releases
- `std::span` from a braced list builds under Xcode's libc++ alone, and a list passes as `std::array`
- Saturating members are `std::add_sat` and `std::saturate_cast` in Xcode's libc++, `std::saturating_add` and `saturating_cast` in LLVM's
- `<cmath>` computations (`std::sqrt`, `std::fma`, `std::round`) are `constexpr` in neither libc++
- `trivially_relocatable_if_eligible` left C++26 and Apple clang still parses it, so no declaration spells it
- C++26 contracts and `<meta>` reflection build under neither Clang, `#embed` builds as a C23 extension (`-Wc23-extensions`)

## [03]-[ABSENT_MEMBERS]

Members a library lacks come from the package implementing their proposal, named by vcpkg port or repository, or from the standard form beside them:

| [INDEX] | [MEMBER]                               | [ABSENT_FROM] | [TAKES_ITS_PLACE]                                          |
| :-----: | :------------------------------------- | :------------ | :--------------------------------------------------------- |
|  [01]   | `std::function_ref`                    | All           | `std23::function_ref` (`zhihaoy/nontype_functional`)       |
|  [02]   | `std::move_only_function`              | Both libc++   | `std23::move_only_function` (`zhihaoy/nontype_functional`) |
|  [03]   | `std::copyable_function`               | All           | `std::function`                                            |
|  [04]   | `std::generator`                       | Both libc++   | View, output callable                                      |
|  [05]   | `std::execution` senders               | All           | `stdexec`                                                  |
|  [06]   | `std::indirect`, `std::polymorphic`    | All           | `jbcoe-value-types`, `std::unique_ptr` with a deep copy    |
|  [07]   | `std::submdspan`                       | All           | `mdspan` (Kokkos), `std::layout_stride` over `subspan`     |
|  [08]   | `std::simd`                            | All           | `highway`, `xsimd`, Clang vector types                     |
|  [09]   | `<stacktrace>`                         | Both libc++   | `cpptrace`, `boost-stacktrace`                             |
|  [10]   | `std::inplace_vector`                  | All           | `std::array` with a count                                  |
|  [11]   | `std::atomic<std::shared_ptr<T>>`      | Both libc++   | `std::shared_ptr` swapped under a mutex                    |
|  [12]   | `std::hazard_pointer`, RCU             | All           | `std::shared_ptr` swapped under a mutex, `liburcu`         |
|  [13]   | `std::start_lifetime_as`               | Both libc++   | `std::bit_cast` of a `std::array<std::byte, N>`            |
|  [14]   | `views::chunk`, `slide`                | Both libc++   | `std::mdspan` rows, `adjacent<N>` of a constant width      |
|  [15]   | `views::cartesian_product`, `as_const` | Both libc++   | Nested `for`, `std::as_const` over the range               |
|  [16]   | Contracts                              | Clang         | Trap where the contract would sit (`results.md`)           |
|  [17]   | `<meta>` reflection                    | Clang         | One exhaustive `switch` per table                          |

- Stand-ins implement the whole member, and a weaker hand copy is written for none
- Packages a project takes join its manifest, and code calling one states no second form beside it

## [04]-[CPP20]

Hosts fixing C++20 take these forms, each a member of that standard or of a named package:

| [INDEX] | [LATER_FORM]                      | [CPP20_FORM]                                                      |
| :-----: | :-------------------------------- | :---------------------------------------------------------------- |
|  [01]   | `std::expected<T, E>`             | `expected-lite` (`nonstd::expected`), or the host's result type   |
|  [02]   | `std::optional<T&>`               | `T*` its caller tests                                             |
|  [03]   | `optional::transform`, `and_then` | Test and read in one scope                                        |
|  [04]   | Explicit object parameter         | One `const` overload and one non-`const` overload                 |
|  [05]   | Member `visit`                    | `std::visit` over the same overload set                           |
|  [06]   | Pack indexing, binding packs      | `std::tuple_element`, fold over `std::apply`                      |
|  [07]   | `std::print`                      | `std::format` written through the host's log                      |
|  [08]   | `views::zip`, `ranges::to`        | Index loop over `std::span`, iterator pair constructor            |
|  [09]   | `fold_left`                       | `std::accumulate` from a seed of the result's type                |
|  [10]   | `std::flat_map`, `std::mdspan`    | Sorted `std::vector` of pairs, `mdspan` (Kokkos)                  |
|  [11]   | `std::out_ptr`                    | `reset` after the call from a local pointer                       |
|  [12]   | `std::byteswap`, `to_underlying`  | `__builtin_bswap32`, `static_cast` to `std::underlying_type_t<E>` |
|  [13]   | `std::unreachable`                | `__builtin_unreachable`                                           |
|  [14]   | `= delete("<reason>")`            | `= delete`                                                        |
|  [15]   | `_` placeholder in a binding      | Named binding each                                                |

- C++20 already holds `std::format`, `std::span`, `std::bind_front`, `std::jthread`, atomic `wait`, concepts, and designated initializers
