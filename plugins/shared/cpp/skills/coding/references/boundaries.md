# [BOUNDARIES]

Boundary layers decode external text formats once into validated domain types, serialize domain values without intermediate DOM trees, and format diagnostics once at program entry points.

## [01]-[TEXT_CODECS]

Use `glaze` for compile-time reflected JSON, TOML, YAML, and CSV serialization without exceptions:

```cpp
struct Shader_manifest {
    std::string entry_point{};
    std::uint32_t threadgroup_width{};
    std::vector<std::string> defines{};
};

auto decode_manifest(std::string_view text) -> std::expected<Shader_manifest, glz::error_ctx> {
    Shader_manifest manifest;
    const auto refusal = glz::read<glz::opts{.null_terminated = false, .error_on_missing_keys = true}>(manifest, text);
    return require(!refusal, refusal).transform([&] { return std::move(manifest); });
}
```

- `null_terminated = false` matches a `std::string_view` cut from a larger buffer, and `error_on_missing_keys = true` refuses partial documents
- `glz::write_json(value)` returns `std::expected<std::string, glz::error_ctx>`, and `glz::format_error(refusal, text)` its line and column
- Aggregate structs reflect automatically; specialize `glz::meta<T>` only when remapping wire keys or excluding members
- Validate domain invariants immediately after `glz::read` into refined domain types so raw wire structs stay at the boundary

## [02]-[TEXT_PARSING]

Select parsing tools by grammar complexity, omitting `<regex>` and `<sstream>`:

| [INDEX] | [INPUT_KIND]                     | [TOOL]                                       |
| :-----: | :------------------------------- | :------------------------------------------- |
|  [01]   | Integers and floating-point text | `std::from_chars`                            |
|  [02]   | Fixed compile-time token pattern | `ctre::match`, `ctre::search`, `ctre::range` |
|  [03]   | Untrusted runtime user pattern   | `re2::RE2` (guaranteed linear-time matching) |
|  [04]   | Structured DSL or nested grammar | `lexy` zero-allocation parser combinators    |

```cpp
struct Semver_tag {
    std::uint32_t major{};
    std::uint32_t minor{};
    std::uint32_t patch{};
};

template <std::integral Number>
constexpr auto parse_decimal(std::string_view text) -> std::expected<Number, std::errc> {
    Number value{};
    const auto parsed = std::from_chars(text.data(), text.data() + text.size(), value);
    return require(static_cast<bool>(parsed), parsed.ec)
        .and_then([&] { return require(parsed.ptr == text.data() + text.size(), std::errc::invalid_argument); })
        .transform([&] { return value; });
}

auto parse_semver(std::string_view input) {
    const auto [_, major, minor, patch] = ctre::match<R"((\d+)\.(\d+)\.(\d+))">(input);
    return validate([](auto... numbers) static { return Semver_tag{numbers...}; },
                    parse_decimal<std::uint32_t>(major),
                    parse_decimal<std::uint32_t>(minor),
                    parse_decimal<std::uint32_t>(patch));
}
```

Unmatched `ctre` captures are empty, so `parse_decimal` refuses each one and `validate` joins the refusals with no match test.

For structured grammars with nested delimiters, operator precedence, or syntax diagnostics, declare a `lexy` grammar producing values directly:

```cpp
struct Setting_rule {
    static constexpr auto rule =
        lexy::dsl::identifier(lexy::dsl::ascii::alpha) + lexy::dsl::lit_c<'='> + lexy::dsl::integer<std::uint32_t> + lexy::dsl::eof;
    static constexpr auto value = lexy::callback<Setting_entry>(
        [](auto key, std::uint32_t number) static { return Setting_entry{std::string{key.begin(), key.end()}, number}; });
};

auto parse_setting(std::string_view line) -> std::expected<Setting_entry, std::errc> {
    const auto parsed = lexy::parse<Setting_rule>(lexy::string_input{line}, lexy::noop);
    return require(parsed.is_success(), std::errc::invalid_argument).transform([&] { return parsed.value(); });
}
```

`lexy` recovers from errors and still produces a value, so `is_success()` decides the outcome, and `dsl::eof` refuses trailing input.

## [03]-[FORMATTING_AND_OUTPUT]

Libraries return values or typed refusals, and entry points render text via `std::format`, `std::format_to`, `std::to_chars`, and `std::print`:

```cpp
template <>
struct std::formatter<Semver_tag> : std::formatter<std::string> {
    auto format(const Semver_tag& tag, std::format_context& context) const {
        return std::formatter<std::string>::format(std::format("{}.{}.{}", tag.major, tag.minor, tag.patch), context);
    }
};
```

- Derive `std::formatter<T>` from the formatter of its rendered text, which supplies `parse` and applies width, fill, and alignment
- Format numbers into pre-sized character spans via `std::to_chars` on zero-allocation telemetry paths
- Write program diagnostics through `std::println(stderr, ...)` inside executable entry points alone
- Call `std::observable_checkpoint()` after boundary diagnostic flushes before foreign or trapping calls so UB cannot reorder past output
