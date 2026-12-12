# [BOUNDARIES]

## [01]-[TEXT_CODECS]

Use Glaze for reflected JSON, TOML, YAML, and CSV codecs. Check local parse status before constructing the domain value:

```cpp
struct Manifest {
    std::string entry{};
    std::vector<std::string> arguments{};
};

struct Manifest_options : glz::opts {
    bool validate_trailing_whitespace = true;
};

auto read_manifest(std::string_view text) -> std::expected<Manifest, glz::error_ctx> {
    constexpr auto options = Manifest_options{{.null_terminated = false, .error_on_missing_keys = true}};
    Manifest manifest;
    const auto status = glz::read<options>(manifest, text);
    return status ? std::expected<Manifest, glz::error_ctx>{std::unexpect, status} : std::move(manifest);
}
```

- Set `null_terminated = false` for an unterminated view. Enable `validate_trailing_whitespace` to reject extra data after a JSON value
- Set `error_on_missing_keys` to require non-nullable keys. Also set `skip_null_members = false` to require nullable keys
- `glz::write_json(value)` returns `glz::expected<std::string, glz::error_ctx>`, and `glz::format_error(refusal, text)` reports its location
- Aggregate structs reflect automatically; specialize `glz::meta<T>` where wire metadata differs from declarations
- Decode application constraints from the parsed fields before passing values to domain operations

## [02]-[TEXT_PARSING]

Select parsing tools by grammar complexity:

| [INDEX] | [INPUT_KIND]                     | [TOOL]                                       |
| :-----: | :------------------------------- | :------------------------------------------- |
|  [01]   | Integers and floating-point text | `std::from_chars`                            |
|  [02]   | Fixed compile-time token pattern | `ctre::match`, `ctre::search`, `ctre::range` |
|  [03]   | Untrusted runtime user pattern   | `re2::RE2` (guaranteed linear-time matching) |
|  [04]   | Structured DSL or nested grammar | `lexy` parser combinators                    |

```cpp
struct Version_core {
    std::uint32_t major{};
    std::uint32_t minor{};
    std::uint32_t patch{};
};

template <std::integral Number>
    requires requires(const char* input, Number& value) { std::from_chars(input, input, value); }
constexpr auto parse_decimal(std::string_view text) -> std::expected<Number, std::errc> {
    Number value{};
    const auto parsed = std::from_chars(text.data(), text.data() + text.size(), value);
    return require(static_cast<bool>(parsed), parsed.ec)
        .and_then([&] { return require(parsed.ptr == text.data() + text.size(), std::errc::invalid_argument); })
        .transform([&] { return value; });
}

auto parse_version_core(std::string_view input) {
    const auto match = ctre::match<R"((0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*))">(input);
    return require(static_cast<bool>(match), immer::flex_vector<std::errc>{std::errc::invalid_argument}).and_then([&] {
        const auto [_, major, minor, patch] = match;
        return validate([](auto... numbers) static { return Version_core{numbers...}; },
                        parse_decimal<std::uint32_t>(major.to_view()),
                        parse_decimal<std::uint32_t>(minor.to_view()),
                        parse_decimal<std::uint32_t>(patch.to_view()));
    });
}
```

`parse_version_core` accepts bounded numeric SemVer components. Check the match before reading captures. `require` converts the match status to `std::expected<void, Error>`, and `validate` joins independent conversion errors before constructing the result.

For structured grammars with nested delimiters, operator precedence, or syntax diagnostics, declare a `lexy` grammar producing values directly:

```cpp
struct Setting_entry {
    std::string key;
    std::uint32_t number;
};

struct Setting_rule {
    static constexpr auto rule =
        lexy::dsl::identifier(lexy::dsl::ascii::alpha) + lexy::dsl::lit_c<'='> + lexy::dsl::integer<std::uint32_t> + lexy::dsl::eof;
    static constexpr auto value = lexy::callback<Setting_entry>(
        [](auto key, std::uint32_t number) static { return Setting_entry{std::string{key.begin(), key.end()}, number}; });
};

auto parse_setting(std::string_view line, auto errors) {
    auto parsed = lexy::parse<Setting_rule>(lexy::string_input{line}, std::move(errors));
    using Result = std::expected<Setting_entry, typename decltype(parsed)::error_type>;
    return parsed.is_success() ? Result{std::move(parsed).value()} : Result{std::unexpect, std::move(parsed).errors()};
}
```

`Setting_entry` owns the parsed key and number. Supply an error callback whose result owns its diagnostics. `is_success()` refuses recovered errors, and `dsl::eof` refuses trailing input.

## [03]-[FORMATTING_AND_OUTPUT]

Libraries return values or typed refusals, and entry points render text via `std::format`, `std::format_to`, `std::to_chars`, and `std::print`:

```cpp
template <>
struct std::formatter<Version_core> : std::formatter<std::string> {
    auto format(const Version_core& tag, std::format_context& context) const {
        return std::formatter<std::string>::format(std::format("{}.{}.{}", tag.major, tag.minor, tag.patch), context);
    }
};
```

- Derive `std::formatter<T>` from the formatter of its rendered text when callers need width, fill, and alignment for the whole value
- Format numbers into pre-sized character spans via `std::to_chars` on zero-allocation telemetry paths
- Write program diagnostics through `std::println(stderr, ...)` at the reporting boundary
- Before a possible undefined operation, flush the diagnostic stream, check success, then call `std::observable_checkpoint()`
