# [METAPROGRAMMING]

## [01]-[CONCEPTS_AND_TRAITS]

Declare constraints as `concept` definitions naming exact expressions a template body requires, using concept subsumption in place of tag dispatch:
- Define compile-time traits as variable templates (`template <typename T> inline constexpr bool is_wire_scalar_v = false;`) directly
- Reuse named concepts in stronger overload constraints so subsumption recognizes the shared atomic constraints
- Select distinct implementations by constraints when overload resolution needs to distinguish supported inputs

## [02]-[PACKS_AND_EXPANSION]

Decompose records with a structured binding pack. Select a type with `Ts...[I]` or a named parameter with `args...[I]` when the index is a constant within the pack:

```cpp
template <typename Record>
constexpr auto all_fields(const Record& record, auto test) -> bool {
    const auto& [... fields] = record;
    return (std::invoke(test, fields) && ...);
}
```

- Structured binding packs use the same array, member, or tuple-protocol decomposition as other structured bindings
- Use `template for` when each expansion needs declarations or statements of its own

## [03]-[STATIC_REFLECTION]

Use static reflection (`<meta>`) to derive enumeration metadata from declarations. Index by underlying value only after proving the values are dense and validating the incoming tag:

```cpp
struct Weight {
    double value;
};

enum class Mode {
    preview [[=Weight{0.25}]] = 10,
    detail [[=Weight{1.0}]] = 20,
};

template <std::meta::info Enumerator>
consteval auto weight_of() -> Weight {
    constexpr auto annotations = std::define_static_array(std::meta::annotations_of_with_type(Enumerator, ^^Weight));
    static_assert(annotations.size() == 1);
    return std::meta::extract<Weight>(annotations.front());
}

template <typename Enum>
consteval auto enum_weights() {
    constexpr auto& [... values] = [:std::meta::reflect_constant_array(std::meta::enumerators_of(^^Enum)):];
    return std::array<std::pair<Enum, Weight>, sizeof...(values)>{std::pair{[:values:], weight_of<values>()}...};
}
```

`enum_weights<Mode>()` returns rows keyed by the enumerator, so sparse values need no holes. Check key uniqueness when an enum allows aliases with the same underlying value.

- Reflect declarations with `^^T`, `^^E`, and `^^Record::field` (parenthesizing `(^^T)` before `&` or `&&`), and values with `reflect_constant`
- Splice expressions with `[:r:]` (`obj.[:m:]`, `this->[:m:](args)`), types with `typename [:r:]`, and templates with `template [:r:]<Args>`
- Default to `std::meta::access_context::current()` for caller access, `unprivileged()` for public access, or `unchecked()` to skip checks
- Bind a reflected range as a pack through `[:std::meta::reflect_constant_array(r):]`, or wrap it in `std::define_static_array(r)` for `template for`
- Resolve type aliases through `std::meta::dealias(r)` or `std::meta::is_same_type(a, b)`, as `^^Alias != ^^Underlying`
- Annotate union members with typed tags, then build decoder rows with `substitute` and `extract`
- Check the tag and confirm the selected member is active before reading it
- Synthesize transposed SoA aggregates inside a `consteval` block using `std::meta::define_aggregate(^^Storage, specs)` and `data_member_spec`

## [04]-[FLAG_ENUM_METADATA]

Declare unsigned bitmasks with a distinct single bit for each flag. Mark flag enums with `[[clang::flag_enum]]` for flag-aware Clang diagnostics. Use `magic_enum::enum_flags_*` for combinations, and set `magic_enum::customize::enum_range<T>::is_flags` for generic enum APIs that depend on flag metadata:
- Text to mask -> `magic_enum::enum_flags_cast<Render_feature>("shadows|reflections", '|', magic_enum::case_insensitive)`, a `std::optional`
- Mask to text -> `magic_enum::enum_flags_name(mask)`
- Mask holding every requested flag -> `magic_enum::enum_flags_test(mask, flags)`, which returns false for a zero request
