# [METAPROGRAMMING]

Generic and compile-time code eliminates repeated boilerplate through focused concepts, structured binding packs, pack indexing, static reflection, and declaration-derived enumeration metadata.

## [01]-[CONCEPTS_AND_TRAITS]

Declare constraints as `concept` definitions naming exact expressions a template body requires, using concept subsumption in place of tag dispatch:
- Define compile-time traits as variable templates (`template <typename T> inline constexpr bool is_wire_scalar_v = false;`) directly
- Declare distinct constrained overloads in place of `if constexpr (std::is_same_v<T, U>)` branches so callers extend behavior openly

## [02]-[PACKS_AND_EXPANSION]

Structured binding packs (`const auto& [... fields] = record;`) and pack indexing (`Ts...[I]`) decompose records and argument lists inside a template, in place of `std::index_sequence` and `std::apply` helpers:

```cpp
template <typename Record>
constexpr auto all_fields(const Record& record, auto test) -> bool {
    const auto& [... fields] = record;
    return (std::invoke(test, fields) && ...);
}
```

- Structured binding packs decompose aggregates, `std::array`, and tuple-protocol types, and one fold over `fields...` derives a hash, diff, or codec
- `template for` repeats a statement per element with a distinct type per step, for bodies no fold expression holds

## [03]-[STATIC_REFLECTION]

Static reflection (`<meta>`) derives enumeration dispatch, C tagged-union decoding, serialization tables, and transposed structures of arrays from declarations once, removing parallel hand-written switches:

```cpp
template <auto Project, typename Enum>
constexpr auto derive(Enum value) {
    constexpr auto& [... enumerators] = [:std::meta::reflect_constant_array(std::meta::enumerators_of(^^Enum)):];
    static_assert(std::ranges::equal(std::array{std::to_underlying([:enumerators:])...}, std::views::indices(sizeof...(enumerators))));
    static constexpr std::array rows{Project(enumerators)...};
    return rows[std::to_underlying(value)];
}

template <std::meta::info Member, typename Sum, typename Raw>
constexpr auto lift(const Raw& raw) -> Sum {
    return raw.data.[:Member:];
}

template <typename Sum, typename Raw>
constexpr auto decode_c_tagged(const Raw& raw) -> std::expected<Sum, std::errc> {
    using Kind = decltype(Raw::kind);
    constexpr auto count = std::meta::enumerators_of(^^Kind).size();
    const auto index = std::to_underlying(raw.kind);
    return require(std::in_range<std::size_t>(index) && static_cast<std::size_t>(index) < count, std::errc::invalid_argument).transform([&] {
        return derive<[](std::meta::info kind) consteval {
            const auto members = nonstatic_data_members_of(^^decltype(Raw::data), std::meta::access_context::unprivileged());
            const auto member = std::ranges::find(members, identifier_of(kind), [](std::meta::info r) consteval { return identifier_of(r); });
            const auto arguments = std::array{reflect_constant(*member), ^^Sum, ^^Raw};
            return extract<Sum (*)(const Raw&)>(substitute(^^lift, arguments));
        }>(raw.kind)(raw);
    });
}
```

`derive<Project>` builds rows for a nonempty enumeration numbered 0 to N-1 and indexes them by a validated value. `decode_c_tagged` checks the tag before indexing, derives function pointers by matching enumerator and union member names, and requires the caller to supply the matching active member. A missing member fails compilation. Calls on `std::meta::info` find reflection functions through ADL:
- Reflect declarations with `^^T`, `^^E`, and `^^Record::field` (parenthesizing `(^^T)` before `&` or `&&`), and values with `reflect_constant`
- Splice expressions with `[:r:]` (`obj.[:m:]`, `this->[:m:](args)`), types with `typename [:r:]`, and templates with `template [:r:]<Args>`
- Pass `std::meta::access_context` to member queries: `current()` as a defaulted parameter, `unprivileged()` for public, or `unchecked()` for all
- Bind a reflected range as a pack through `[:std::meta::reflect_constant_array(r):]`, or wrap it in `std::define_static_array(r)` for `template for`
- Resolve type aliases through `std::meta::dealias(r)` or `std::meta::is_same_type(a, b)`, as `^^Alias != ^^Underlying`
- Annotate enumerators after their names (`preview [[=Weight{0.25}]]`), read by `extract<Weight>(annotations_of_with_type(e, ^^Weight)[0])`
- Synthesize transposed SoA aggregates inside a `consteval` block using `std::meta::define_aggregate(^^Storage, specs)` and `data_member_spec`

## [04]-[FLAG_ENUM_METADATA]

Declare bitmasks as `enum class [[clang::flag_enum]] Render_feature : std::uint32_t` with power-of-2 enumerators, and parse and format combined masks through the flag-aware `magic_enum` members, as scalar `enum_cast` rejects them:
- Text to mask -> `magic_enum::enum_flags_cast<Render_feature>("shadows|reflections", '|', magic_enum::case_insensitive)`, a `std::optional`
- Mask to text -> `magic_enum::enum_flags_name(mask)`
- Mask holding every requested flag -> `magic_enum::enum_flags_test(mask, flags)`, which returns false for a zero request
