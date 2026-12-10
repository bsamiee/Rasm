# [METAPROGRAMMING]

Generic and compile-time code eliminates repeated boilerplate through focused concepts, structured binding packs, pack indexing, static reflection, and declaration-derived enumeration metadata.

## [01]-[CONCEPTS_AND_TRAITS]

Declare constraints as `concept` definitions naming exact expressions a template body requires, using concept subsumption in place of tag dispatch:
- Define compile-time traits as variable templates (`template <typename T> inline constexpr bool is_wire_scalar_v = false;`) directly
- Constrain single `auto` parameters with terse concept syntax (`auto encode(std::ranges::contiguous_range auto&& input)`)
- Use a `requires` clause when constraints relate distinct type parameters
- Declare distinct constrained overloads in place of `if constexpr (std::is_same_v<T, U>)` branches so callers extend behavior openly
- Keep SFINAE (`std::enable_if`) out of interfaces; `requires` expressions state syntactic and semantic constraints directly

## [02]-[PACKS_AND_EXPANSION]

Use pack indexing (`Ts...[I]`), structured binding packs (`const auto& [...fields] = record;`), and `template for` expansion statements in place of `std::index_sequence` and `std::apply` helpers:

```cpp
template <typename Record, typename Fn>
constexpr auto all_fields(const Record& record, Fn&& predicate) -> bool {
    const auto& [...fields] = record;
    return (std::invoke(predicate, fields) && ...);
}

template <std::size_t Index, typename... Types>
using Nth_type = Types...[Index];

template <typename Sink, typename... Parts>
constexpr auto visit_all(Sink&& sink, Parts&&... parts) -> void {
    template for (auto&& part : {std::forward<Parts>(parts)...}) {
        std::invoke(sink, std::forward<decltype(part)>(part));
    }
}
```

- Structured binding packs decompose aggregates, `std::array`, and tuple-protocol types inside templates for fold-based hashing, diffing, or codecs
- Pack indexing extracts compile-time positions directly (`Ts...[0]`, `args...[I]`) without recursive template peeling
- `template for` instantiates its body per element with distinct types per step, supporting `if constexpr`, `break`, and `continue`

## [03]-[STATIC_REFLECTION]

Static reflection (`<meta>`) derives enumeration dispatch, C tagged-union decoding, serialization tables, and transposed structures of arrays from declarations once, removing parallel hand-written switches:

```cpp
template <typename Enum>
    requires std::is_enum_v<Enum>
constexpr auto on_enumerator(Enum value, auto arm) -> decltype(auto) {
    template for (constexpr std::meta::info enumerator : std::define_static_array(std::meta::enumerators_of(^^Enum))) {
        if (value == [:enumerator:]) {
            return std::invoke(arm, std::cw<enumerator>);
        }
    }
    std::unreachable();
}

template <typename Enum>
    requires std::is_enum_v<Enum>
constexpr auto enum_name(Enum value) noexcept -> std::optional<std::string_view> {
    template for (constexpr auto enumerator : std::define_static_array(std::meta::enumerators_of(^^Enum))) {
        if (value == [:enumerator:]) {
            return std::meta::identifier_of(enumerator);
        }
    }
    return std::nullopt;
}

consteval auto named_member(std::meta::info scope, std::meta::info like) -> std::meta::info {
    const auto members = std::meta::is_enum_type(scope)
                             ? std::meta::enumerators_of(scope)
                             : std::meta::nonstatic_data_members_of(scope, std::meta::access_context::unchecked());
    const auto found = std::ranges::find_if(members, [&](std::meta::info member) {
        return std::meta::has_identifier(member) && std::meta::identifier_of(member) == std::meta::identifier_of(like);
    });
    return *found;
}

template <typename Sum, typename Raw>
constexpr auto decode_c_tagged(const Raw& raw) -> Sum {
    return on_enumerator(raw.kind, [&](auto kind) { return Sum{raw.data.[:named_member(^^decltype(raw.data), kind.value):]}; });
}
```

`Raw` represents an `extern "C"` tagged union decoded once into a C++ `std::variant` sum. Exact reflection syntax and rules:
- Reflect declarations with `^^T`, `^^E`, and `^^Record::field` (parenthesizing `(^^T)` before `&` or `&&`), and values with `reflect_constant`
- Splice expressions with `[:r:]` (`obj.[:m:]`, `this->[:m:](args)`), types with `typename [:r:]`, and templates with `template [:r:]<Args>`
- Pass `std::meta::access_context` to member queries: `current()` as a defaulted parameter, `unprivileged()` for public, or `unchecked()` for all
- Wrap reflected `std::vector<std::meta::info>` ranges in `std::define_static_array(...)` inside `template for` loops
- Resolve type aliases through `std::meta::dealias(r)` or `std::meta::is_same_type(a, b)`, as `^^Alias != ^^Underlying`
- Attach compile-time metadata after enumerator names (`preview [[=Weight{0.25}]]`) and read via `annotations_of_with_type` and `extract<Weight>`
- Synthesize transposed SoA aggregates inside a `consteval` block using `std::meta::define_aggregate(^^Storage, specs)` and `data_member_spec`
- Validate wire integers against `std::meta::enumerators_of(^^Enum)` before calling `on_enumerator`, as fixed-underlying enums hold any integer

## [04]-[FLAG_ENUM_METADATA]

For `[[clang::flag_enum]]` bitmask combinations and builds targeting `magic_enum`, use the dedicated flag-aware helpers so combined bits parse and format directly:

```cpp
enum class [[clang::flag_enum]] Render_feature : std::uint32_t {
    none = 0u,
    shadows = 1u << 0u,
    reflections = 1u << 1u,
    ambient_occlusion = 1u << 2u,
};

auto parse_features(std::string_view token) noexcept -> std::optional<Render_feature> {
    return magic_enum::enum_flags_cast<Render_feature>(token, magic_enum::case_insensitive);
}

auto feature_labels(Render_feature mask) -> std::string {
    return magic_enum::enum_flags_name(mask);
}
```

- Call `magic_enum::enum_flags_cast`, `enum_flags_name`, and `enum_flags_test` on bitmask enums, as scalar `enum_cast` rejects combined masks
- Keep string-to-enum parsing at input boundaries alone; internal code passes typed enumerators directly
