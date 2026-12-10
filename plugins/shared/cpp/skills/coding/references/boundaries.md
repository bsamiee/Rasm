# [BOUNDARIES]

Boundary layers decode external text formats once into validated domain types, serialize domain values without intermediate DOM trees, and format diagnostics once at program entry points.

## [01]-[TEXT_CODECS]

Use `glaze` for compile-time reflected JSON, TOML, YAML, and CSV serialization with strict schema validation and zero exceptions:

```cpp
struct Shader_manifest {
    std::string entry_point{};
    std::uint32_t threadgroup_width{};
    std::vector<std::string> defines{};
};

struct Codec_error {
    glz::error_code code{};
    std::size_t location{};
};

auto decode_manifest(std::string_view json_text) -> std::expected<Shader_manifest, Codec_error> {
    Shader_manifest manifest{};
    constexpr auto strict = glz::opts{.error_on_unknown_keys = true};
    const auto err = glz::read<strict>(manifest, json_text);
    return err ? std::expected<Shader_manifest, Codec_error>{std::unexpected{Codec_error{.code = err.ec, .location = err.location}}}
               : std::expected<Shader_manifest, Codec_error>{std::move(manifest)};
}

auto encode_manifest(const Shader_manifest& manifest) -> std::expected<std::string, Codec_error> {
    return glz::write_json(manifest).transform_error([](const glz::error_ctx& err) static noexcept {
        return Codec_error{.code = err.ec, .location = err.location};
    });
}
```

- Aggregate structs reflect automatically; specialize `glz::meta<T>` only when remapping wire keys or excluding members
- Validate domain invariants immediately after `glz::read` into refined domain types so raw wire structs stay at the boundary
- Enable `glz::opts{.error_on_unknown_keys = true}` on strict configuration schemas to reject misspelled keys at load time
- Translate `glz::error_ctx` into the owning module's typed refusal record once at the boundary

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
constexpr auto parse_decimal(std::string_view text) noexcept -> std::expected<Number, std::errc> {
    Number value{};
    const auto end = std::to_address(text.end());
    const auto [ptr, ec] = std::from_chars(std::to_address(text.begin()), end, value);
    return (ec == std::errc{} && ptr == end)
               ? std::expected<Number, std::errc>{value}
               : std::unexpected{ec == std::errc{} ? std::errc::invalid_argument : ec};
}

constexpr auto parse_semver(std::string_view input) noexcept -> std::expected<Semver_tag, std::errc> {
    const auto [whole, major_s, minor_s, patch_s] = ctre::match<R"((\d+)\.(\d+)\.(\d+))">(input);
    return require(static_cast<bool>(whole), std::errc::invalid_argument).and_then([&] {
        return parse_decimal<std::uint32_t>(major_s).and_then([&](std::uint32_t major) {
            return parse_decimal<std::uint32_t>(minor_s).and_then([&](std::uint32_t minor) {
                return parse_decimal<std::uint32_t>(patch_s).transform([&](std::uint32_t patch) {
                    return Semver_tag{.major = major, .minor = minor, .patch = patch};
                });
            });
        });
    });
}
```

For structured grammars with nested delimiters, operator precedence, or syntax diagnostics, declare a `lexy` grammar producing values directly:

```cpp
struct Key_value_rule {
    static constexpr auto rule = [] static {
        namespace dsl = lexy::dsl;
        return dsl::capture(dsl::identifier(dsl::ascii::alpha)) + dsl::lit_c<'='> + dsl::integer<std::uint32_t>(dsl::digits<>);
    }();
    static constexpr auto value = lexy::construct<Setting_entry>;
};

auto parse_setting(std::string_view line) -> std::optional<Setting_entry> {
    const auto result = lexy::parse<Key_value_rule>(lexy::string_input(line), lexy::noop);
    return result.has_value() ? std::optional{result.value()} : std::nullopt;
}
```

- `std::from_chars` parses locale-independently with zero allocation and rejects trailing garbage when `ptr != end`
- `ctre` compiles patterns into deterministic state machines at compile time with structured-binding captures over `std::string_view`

## [03]-[FORMATTING_AND_OUTPUT]

Keep library code free of standard output calls; libraries return values or typed refusals and entry points render text via `std::format`, `std::format_to`, `std::to_chars`, and `std::print`:

```cpp
template <>
struct std::formatter<Semver_tag> {
    static constexpr auto parse(std::format_parse_context& ctx) -> std::format_parse_context::iterator {
        return ctx.begin();
    }

    static auto format(const Semver_tag& tag, std::format_context& ctx) -> std::format_context::iterator {
        return std::format_to(ctx.out(), "{}.{}.{}", tag.major, tag.minor, tag.patch);
    }
};
```

- Format domain types through `std::formatter<T>` specializations so `std::format`, `std::format_to`, and `std::print` compose without streams
- Format numbers into pre-sized character spans via `std::to_chars` on zero-allocation telemetry paths
- Write program diagnostics through `std::println(stderr, ...)` inside executable entry points alone
- Call `std::observable_checkpoint()` after boundary diagnostic flushes before foreign or trapping calls so UB cannot reorder past output
