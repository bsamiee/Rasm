#include <glaze/core/context.hpp>
#include <glaze/core/read.hpp>
#include <glaze/core/write.hpp>
#include <glaze/file/file_ops.hpp>
#include <glaze/json/generic_fwd.hpp>
#include <glaze/json/read.hpp>
#include <glaze/json/write.hpp>
#include <webp/encode.h>
#include <webp/types.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <expected>
#include <filesystem>
#include <format>
#include <memory>
#include <optional>
#include <print>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/parameters/vectors.h"
#include "graphics/imaging/analysis/appearance.h"
#include "graphics/materials/bake.h"
#include "graphics/materials/design.h"
#include "graphics/materials/interface_digest.h"
#include "graphics/materials/library.h"
#include "graphics/materials/search.h"
#include "graphics/materials/spacings.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/texel.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/pace.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/textures.h"

namespace graphics::materials {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto columns = 512U;
constexpr auto quality = 85.0F;
constexpr auto nearest_share = 1.5F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Shown {
    std::string stage;
    std::string name;
    std::string design;

    auto key() const -> std::string { return stage.empty() ? name : std::format("{}.{}", stage, name); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [INTERFACE]

template <auto Destroy, typename Made>
auto made_by(std::invocable<Made**, const material_error**> auto call) -> std::expected<std::unique_ptr<Made, std::constant_wrapper<Destroy>>, std::string> {
    Made* made{};
    const material_error* error{};
    const auto status = call(&made, &error);
    const std::unique_ptr<const material_error, std::constant_wrapper<material_error_destroy>> held{error};
    std::unique_ptr<Made, std::constant_wrapper<Destroy>> owned{made};
    return status == material_status_done ? std::expected<decltype(owned), std::string>{std::move(owned)}
                                          : std::unexpected{held ? std::format("{} {}", held->place, held->message) : std::format("Material request failed ({})", std::to_underlying(status))};
}

auto done_by(std::invocable<const material_error**> auto call) -> std::expected<void, std::string> {
    const material_error* error{};
    const auto status = call(&error);
    const std::unique_ptr<const material_error, std::constant_wrapper<material_error_destroy>> held{error};
    return status == material_status_done ? std::expected<void, std::string>{}
                                          : std::unexpected{held ? std::string{held->message} : std::format("Material request failed ({})", std::to_underlying(status))};
}

auto design_of(const material_library& library, std::string_view text) {
    return made_by<material_design_destroy, material_design>(
        [&](material_design** design, const material_error** error) { return material_design_read(&library, text.data(), text.size(), design, error); });
}

auto program_of(const material_design& design) {
    return made_by<material_program_destroy, material_program>(
        [&](material_program** program, const material_error** error) { return material_design_compile(&design, nullptr, 0U, nullptr, program, error); });
}

auto bake_of(material_program& program, const material_domain& domain) {
    constexpr scheduling_pace whole{.share = 1.0F};
    return made_by<material_bake_destroy, material_bake>(
        [&](material_bake** bake, const material_error** error) { return material_bake_create(&program, nullptr, &domain, nullptr, 0.0F, whole, bake, error); });
}

// --- [LISTING]

auto stages_of(const material_library& library) -> std::span<const material_stage> {
    const material_stage* first{};
    const auto count = material_library_stages_read(&library, &first);
    return data::outcomes::borrowed(first, count);
}

auto ground_of(const material_library& library) -> packed_float4 {
    const material_channel* first{};
    const auto count = material_library_channels_read(&library, &first);
    return std::ranges::find(data::outcomes::borrowed(first, count), material_property_color, &material_channel::property)->unformed;
}

auto chains_of(const material_library& library) -> std::span<const material_chain> {
    const material_chain* first{};
    const auto count = material_library_chains_read(&library, &first);
    return data::outcomes::borrowed(first, count);
}

// --- [DOMAIN]

auto closed(float side, material_tile_sizes sizes) -> float {
    const auto away = [side](float length) { return std::abs(std::log2(length / side)); };
    auto near = std::array{sizes.shorter, sizes.longer} | std::views::filter([&](float length) { return length > 0.0F && away(length) < std::log2(nearest_share); });
    const auto found = std::ranges::min_element(near, {}, away);
    return found != near.end() ? *found : side;
}

auto domain_of(material_program& program) -> std::expected<material_domain, std::string> {
    const material_spacing* first{};
    std::size_t count{};
    return done_by([&](const material_error** error) { return material_program_spacings_read(&program, &first, &count, error); }).transform([&] {
        const auto steps = data::outcomes::borrowed(first, count) | std::views::transform(&material_spacing::steps) | std::ranges::to<std::vector>();
        const auto stated = material_program_domain_read(&program, 0.0F, columns, columns);
        const auto side = stated.placement.texel * static_cast<float>(columns);
        const auto width = closed(side, material_spacings_across_read(steps.data(), steps.size(), {.width = side, .height = side}));
        const auto height = closed(side, material_spacings_down_read(steps.data(), steps.size(), {.width = width, .height = side}));
        return material_program_domain_read(&program, width, columns, static_cast<std::uint32_t>(std::lround(height / width * static_cast<float>(columns))));
    });
}

// --- [PICTURE]

auto encoded(float linear) -> std::uint8_t { return static_cast<std::uint8_t>(std::lround(255.0F * shading_srgb_encoded(std::clamp(linear, 0.0F, 1.0F)))); }

auto stored(std::span<const packed_float4> texels, std::uint32_t rows, const std::filesystem::path& file) -> std::expected<void, std::string> {
    const auto lanes = texels
                       | std::views::transform([](const packed_float4& texel) static { return std::array{encoded(texel.x), encoded(texel.y), encoded(texel.z)}; })
                       | std::views::join
                       | std::ranges::to<std::vector>();
    std::uint8_t* first{};
    const auto size = WebPEncodeRGB(lanes.data(), static_cast<int>(columns), static_cast<int>(rows), static_cast<int>(3U * columns), quality, &first);
    const std::unique_ptr<std::uint8_t, std::constant_wrapper<WebPFree>> held{first};
    const auto bytes = data::outcomes::borrowed(held.get(), size) | std::views::transform([](std::uint8_t byte) static { return static_cast<char>(byte); }) | std::ranges::to<std::string>();
    return size > 0U && glz::buffer_to_file(bytes, file.string()) == glz::error_code::none ? std::expected<void, std::string>{} : std::unexpected{std::format("{} was not written", file.string())};
}

// --- [LOOKS]

auto shown_by(const material_library& library) -> std::vector<Shown> {
    const auto alone = [](const material_stage& stage) static { return stage.surfaces == 1U && stage.role != material_role_field; };
    const auto presets = [&](const material_stage& stage) {
        return data::outcomes::borrowed(stage.presets, stage.preset_count) | std::views::transform([&stage](const material_preset& preset) {
            return Shown{.stage = stage.name, .name = preset.name, .design = std::format(R"({{"formed": [{{"stage": "{}", "base": "{}"}}]}})", stage.name, preset.name)};
        });
    };
    auto made = stages_of(library) | std::views::filter(alone) | std::views::transform(presets) | std::views::join | std::ranges::to<std::vector>();
    made.append_range(chains_of(library) | std::views::transform([](const material_chain& chain) static { return Shown{.name = chain.name, .design = chain.text}; }));
    return made;
}

auto digest_of(const material_library& library, const Shown& shown, std::string_view shaders) -> std::string {
    const auto stages = stages_of(library);
    const auto lines = shaders | std::views::split('\n') | std::views::transform([](const auto& line) static { return std::string_view{line}; }) | std::ranges::to<std::vector>();
    const auto forms = [](std::string_view line, std::string_view family) static { return line.contains(std::format("/materials/{}/", family)); };
    const auto digest = [&](const auto& design) {
        const auto& graph = *material_design_graph_read(design.get());
        const auto nodes = std::views::concat(data::outcomes::borrowed(graph.nodes, graph.count), data::outcomes::borrowed(graph.fields, graph.field_count));
        const auto read = [&](std::string_view line) {
            const auto holds = [&](const material_stage& stage) { return forms(line, stage.family); };
            return std::ranges::none_of(stages, holds) || std::ranges::any_of(nodes, [&](const material_node& node) {
                return holds(*std::ranges::find(stages, std::string_view{node.stage}, [](const material_stage& stage) static { return std::string_view{stage.name}; }));
            });
        };
        scheduling::Digest held{};
        held.add(std::string_view{material_design_text_read(design.get())});
        std::ranges::for_each(lines | std::views::filter(read), [&](std::string_view line) { held.add(line.substr(0U, line.find(' '))); });
        return std::format("{:016x}", held.value());
    };
    return design_of(library, shown.design).transform(digest).value_or(std::string{});
}

auto numbers(std::ranges::input_range auto lanes) -> glz::generic {
    return std::move(lanes) | std::views::transform([](float lane) static { return glz::generic(static_cast<double>(lane)); }) | std::ranges::to<glz::generic::array_t>();
}

auto measured(const imaging_appearance_measurement& seen) -> glz::generic {
    auto colors = std::span{seen.colors}.first(seen.color_count)
                  | std::views::transform([](const imaging_appearance_color& held) static { return std::bit_cast<std::array<float, sizeof(held) / sizeof(float)>>(held); })
                  | std::views::join;
    auto octaves = std::span{seen.octaves}.first(seen.octave_count)
                   | std::views::transform([](const imaging_appearance_octave& held) static { return std::bit_cast<std::array<float, sizeof(held) / sizeof(float)>>(held); })
                   | std::views::join;
    glz::generic::object_t made{};
    made["colors"] = numbers(std::move(colors));
    made["octaves"] = numbers(std::move(octaves));
    made["finest"] = static_cast<double>(seen.finest);
    made["width"] = static_cast<double>(seen.width);
    return made;
}

auto look_of(const material_library& library, const Shown& shown, const std::string& digest, const std::filesystem::path& pictures) -> std::expected<glz::generic, std::string> {
    const auto formed = [&](const auto& program, const material_domain& domain) {
        const auto rows = domain.height;
        std::vector<packed_float4> texels(std::size_t{columns} * rows);
        shading_texture_memory memory{.first = texels.data(), .width = columns, .height = rows, .lanes = 4U, .scalar = shading_texture_scalar_float32};
        const auto color = [](std::uint32_t lane) static { return material_lane{.property = material_property_color, .lane = lane}; };
        const material_plane plane{.texture = &memory, .lanes = {color(0U), color(1U), color(2U), {.property = material_property_coverage}}, .lane_count = 4U};
        const material_window window{.planes = &plane, .plane_count = 1U};
        return bake_of(*program, domain)
            .and_then([&](const auto& bake) { return done_by([&](const material_error** error) { return material_bake_write(bake.get(), &window, nullptr, 0U, nullptr, nullptr, error); }); })
            .and_then([&] {
                const auto name = std::format("{}.webp", shown.key());
                const auto width = domain.placement.texel * static_cast<float>(columns);
                imaging_appearance_measurement seen{};
                return done_by([&](const material_error** error) {
                    return material_appearance_measure(texels.data(), columns, rows, width, &seen, error);
                }).and_then([&] {
                      return stored(texels, rows, pictures / name);
                  }).transform([&] {
                    glz::generic::object_t made{};
                    made["appearance"] = measured(seen);
                    made["picture"] = name;
                    made["extent"] = numbers(std::array{width, domain.placement.texel * static_cast<float>(rows)});
                    made["digest"] = digest;
                    return glz::generic(std::move(made));
                });
            });
    };
    return design_of(library, shown.design).and_then([](const auto& design) static { return program_of(*design); }).and_then([&](const auto& program) {
        return domain_of(*program).and_then([&](const material_domain& domain) { return formed(program, domain); });
    });
}

// --- [CATALOG]

auto write_looks(const material_library& library, const std::filesystem::path& listed, std::string_view shaders, std::span<const std::string> chosen, std::ptrdiff_t first, std::ptrdiff_t stride)
    -> std::vector<std::string> {
    const auto pictures = listed.parent_path() / listed.stem();
    std::filesystem::create_directories(pictures);
    std::string buffer;
    const auto earlier = glz::file_to_buffer(buffer, listed.string()) == glz::error_code::none ? glz::read_json<glz::generic>(buffer).value_or(glz::generic{}) : glz::generic{};
    const auto member = [](const glz::generic& held [[clang::lifetimebound]], std::string_view key) static {
        return data::outcomes::borrowed(held.get_if<glz::generic::object_t>()).and_then([key](const glz::generic::object_t& object [[clang::lifetimebound]]) {
            return data::outcomes::find(object, key);
        });
    };
    const auto kept = [&](const Shown& shown, std::string_view digest) {
        const auto of = [&member](std::string_view key [[clang::lifetimebound]]) { return [&member, key](const glz::generic& held [[clang::lifetimebound]]) { return member(held, key); }; };
        const auto group = shown.stage.empty() ? member(earlier, "chains") : member(earlier, "stages").and_then(of(shown.stage));
        return group.and_then(of(shown.name)).and_then([&](const glz::generic& look [[clang::lifetimebound]]) {
            const auto text = [&](std::string_view key) {
                return member(look, key).and_then([](const glz::generic& held [[clang::lifetimebound]]) static { return data::outcomes::borrowed(held.get_if<std::string>()); });
            };
            const bool same = text("digest") == digest && text("picture").transform([&](const std::string& name) { return std::filesystem::exists(pictures / name); }).value_or(false);
            return same ? std::optional<const glz::generic&>{look} : std::nullopt;
        });
    };
    const auto ground = ground_of(library);
    glz::generic::object_t made{{"ground", numbers(std::array{ground.x, ground.y, ground.z})}, {"stages", glz::generic::object_t{}}, {"chains", glz::generic::object_t{}}};
    const auto offered = shown_by(library);
    const auto asked = [&](const Shown& shown) { return chosen.empty() || std::ranges::contains(chosen, shown.key()); };
    auto refused = chosen | std::views::filter([&](const std::string& name) { return !std::ranges::contains(offered, name, &Shown::key); }) | std::views::transform([](const std::string& name) static {
        return std::format("{} is no look of the library", name);
    }) | std::ranges::to<std::vector>();
    std::ranges::for_each(offered | std::views::filter(asked) | std::views::drop(first) | std::views::stride(stride), [&](const Shown& shown) {
        const auto digest = digest_of(library, shown, shaders);
        const auto held = kept(shown, digest);
        auto look = held ? std::expected<glz::generic, std::string>{*held} : look_of(library, shown, digest, pictures);
        auto& group = shown.stage.empty() ? made["chains"] : made["stages"][shown.stage];
        look ? void(group[shown.name] = *std::move(look)) : refused.push_back(std::format("{}: {}", shown.key(), look.error()));
    });
    const auto written = glz::write_file_json(made, listed.string(), buffer);
    refused.append_range(std::views::repeat(std::format("{} was not written", listed.string()), written ? 1 : 0));
    return refused;
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto main(int count, char** const words) -> int {
    const auto run = [&] -> std::expected<int, graphics::scheduling::Failure> {
        const auto arguments = data::outcomes::borrowed(words, static_cast<std::size_t>(count));
        std::string shaders;
        const bool read = arguments.size() >= 3U && glz::file_to_buffer(shaders, arguments[2]) == glz::error_code::none;
        const auto library = graphics::materials::made_by<material_library_destroy, material_library>(
            [](material_library** opened, const material_error** error) static { return material_library_open(materials_interface_digest, nullptr, nullptr, 0U, nullptr, opened, error); });
        const bool shared = arguments.size() > 3U && std::string_view{arguments[3]} == "--share";
        std::array<std::ptrdiff_t, 2U> part{};
        const bool parsed = !shared || (arguments.size() >= 5U && !glz::read<glz::opts_validate{}>(part, std::string_view{arguments[4]}));
        const auto [first, stride] = shared ? part : std::array<std::ptrdiff_t, 2U>{0, 1};
        const auto chosen = arguments | std::views::drop(shared ? 5 : 3) | std::ranges::to<std::vector<std::string>>();
        const auto refused = arguments.size() < 3U                     ? std::vector<std::string>{"Expected a catalog path and a shader digest file"}
                             : !parsed || first < 0 || first >= stride ? std::vector<std::string>{"--share expects [index,count] with 0 <= index < count"}
                             : !read                                   ? std::vector{std::format("{} was not read", arguments[2])}
                             : library                                 ? graphics::materials::write_looks(**library, arguments[1], shaders, chosen, first, stride)
                                                                       : std::vector{library.error()};
        std::ranges::for_each(refused, [](const std::string& reason) static { std::println(stderr, "{}", reason); });
        return refused.empty() ? EXIT_SUCCESS : EXIT_FAILURE;
    };
    const auto reported = [&] {
        return graphics::scheduling::contain(run).or_else([](const graphics::scheduling::Failure& failure) static -> std::expected<int, graphics::scheduling::Failure> {
            std::println(stderr, "{}", failure.message);
            return EXIT_FAILURE;
        });
    };
    return graphics::scheduling::contain(reported).value_or(EXIT_FAILURE);
}
