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
#include <flat_set>
#include <format>
#include <iterator>
#include <map>
#include <memory>
#include <optional>
#include <print>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <thread>
#include <utility>
#include <vector>

#include <glaze/core/common.hpp>
#include <glaze/core/context.hpp>
#include <glaze/core/read.hpp>
#include <glaze/core/write.hpp>
#include <glaze/file/file_ops.hpp>
#include <glaze/json/generic_fwd.hpp>
#include <glaze/json/read.hpp>
#include <glaze/json/write.hpp>
#include <webp/encode.h>
#include <webp/types.h>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/requirements.hxx"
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
#include "graphics/scheduling/queue.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/textures.h"

namespace graphics::material_looks {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [INTERFACE]

template <typename... Arguments>
auto request(std::invocable<Arguments&..., void**> auto call, Arguments... arguments) -> std::expected<void, std::string> {
    std::unique_ptr<void, std::constant_wrapper<material_error_destroy>> error{};
    const auto status = call(arguments..., std::out_ptr(error));
    return data::outcomes::require(status == scheduling_status_done,
        [&] { return std::unexpected{error ? std::string{material_error_read(error.get()).message} : std::format("Material request failed ({})", std::to_underlying(status))}; });
}

template <typename Made, auto Destroy, typename... Arguments>
auto owned(std::invocable<Arguments..., Made**, void**> auto call, Arguments... arguments) {
    std::unique_ptr<Made, std::constant_wrapper<Destroy>> made{};
    const auto outcome = request(call, arguments..., std::out_ptr(made));
    return outcome.transform([&] { return std::move(made); });
}

template <typename Row>
auto listed_by(const material_library& library, std::size_t (*read)(const material_library*, const Row**)) -> std::span<const Row> {
    const Row* first{};
    const auto count = read(&library, &first);
    return data::outcomes::borrowed(first, count);
}

// --- [PICTURE]

auto domain_of(material_program& program) {
    constexpr auto columns = 512U;
    const material_spacing* first{};
    std::size_t count{};
    return request(material_program_spacings_read, &program, &first, &count).transform([&] {
        const auto stated = material_program_domain_read(&program, 0.0F, columns, columns);
        const auto side = stated.placement.texel * static_cast<float>(columns);
        const auto steps = data::outcomes::borrowed(first, count) | std::views::transform(&material_spacing::steps) | std::ranges::to<std::vector>();
        const auto nearest = [&](auto read, float width) {
            const auto [shorter, longer] = read(steps.data(), steps.size(), material_tile{.width = width, .height = side});
            const auto away = [side](float length) { return std::abs(std::log2(length / side)); };
            auto near = std::array{shorter, longer} | std::views::filter([&](float length) { return length > 0.0F && away(length) < std::log2(1.5F); });
            const auto found = std::ranges::min_element(near, {}, away);
            return found != near.end() ? *found : side;
        };
        const auto width = nearest(material_spacings_across_read, side);
        const auto height = nearest(material_spacings_down_read, width);
        return material_program_domain_read(&program, width, columns, static_cast<std::uint32_t>(std::lround(height / width * static_cast<float>(columns))));
    });
}

auto stored(std::span<const packed_float4> texels, const material_domain& domain, const std::filesystem::path& file) {
    const auto rgb = [](const packed_float4& texel) static {
        const auto encoded = [](float linear) static { return static_cast<std::uint8_t>(std::lround(255.0F * shading_srgb_encoded(std::clamp(linear, 0.0F, 1.0F)))); };
        return std::array{encoded(texel.x), encoded(texel.y), encoded(texel.z)};
    };
    constexpr auto channels = decltype(rgb(packed_float4{})){}.size();
    std::vector<std::uint8_t> lanes;
    lanes.reserve(texels.size() * channels);
    lanes.append_range(texels | std::views::transform(rgb) | std::views::join);
    std::unique_ptr<void, std::constant_wrapper<WebPFree>> held{};
    const auto size = WebPEncodeRGB(lanes.data(), static_cast<int>(domain.width), static_cast<int>(domain.height), static_cast<int>(channels * domain.width), 85.0F, std::out_ptr<std::uint8_t*>(held));
    const auto bytes = data::outcomes::borrowed(static_cast<const char*>(held.get()), size);
    return data::outcomes::require(size > 0U && glz::buffer_to_file(bytes, file.string()) == glz::error_code::none, [&] { return std::unexpected{std::format("{} was not written", file.string())}; });
}

auto measured(const imaging_appearance_measurement& seen) -> glz::generic {
    const auto lanes = []<typename Row>(std::span<const Row> rows) static {
        const auto unpack = [](const Row& row) static { return std::bit_cast<std::array<float, sizeof(Row) / sizeof(float)>>(row); };
        return rows | std::views::transform(unpack) | std::views::join | std::ranges::to<glz::generic::array_t>();
    };
    glz::generic::object_t made{};
    made.emplace("colors", lanes(std::span{seen.colors}.first(seen.color_count)));
    made.emplace("octaves", lanes(std::span{seen.octaves}.first(seen.octave_count)));
    made.emplace("finest", seen.finest);
    made.emplace("width", seen.width);
    return made;
}

auto look_of(const material_design& design, std::string name, std::string digest, const std::filesystem::path& pictures, scheduling_pace pace) {
    const auto formed = [&](material_program& program, const material_domain& domain) {
        std::vector<packed_float4> texels(std::size_t{domain.width} * domain.height);
        shading_texture_memory memory{.first = texels.data(), .width = domain.width, .height = domain.height, .lanes = sizeof(packed_float4) / sizeof(float), .scalar = shading_texture_scalar_float32};
        const auto color = [](std::uint32_t lane) static { return material_lane{.property = material_property_color, .lane = lane}; };
        const material_plane plane{.texture = &memory, .lanes = {color(0U), color(1U), color(2U), {.property = material_property_coverage}}, .lane_count = memory.lanes};
        const material_window window{.planes = &plane, .plane_count = 1U};
        const auto width = domain.placement.texel * static_cast<float>(domain.width);
        imaging_appearance_measurement seen{};
        return owned<material_bake, material_bake_destroy>(material_bake_create, &program, nullptr, &domain, nullptr, 0.0F, pace)
            .and_then([&](const auto& bake) { return request(material_bake_write, bake.get(), &window, nullptr, 0U, nullptr, nullptr); })
            .and_then([&] { return request(material_appearance_measure, texels.data(), domain.width, domain.height, width, &seen); })
            .and_then([&] { return stored(texels, domain, pictures / name); })
            .transform([&] {
                glz::generic::object_t look{};
                look.emplace("appearance", measured(seen));
                look.emplace("picture", std::move(name));
                look.emplace("extent", glz::generic::array_t{width, domain.placement.texel * static_cast<float>(domain.height)});
                look.emplace("digest", std::move(digest));
                return glz::generic(std::move(look));
            });
    };
    return owned<material_program, material_program_destroy>(material_design_compile, &design, nullptr, 0UZ, nullptr).and_then([&](const auto& program) {
        return domain_of(*program).and_then([&](const material_domain& domain) { return formed(*program, domain); });
    });
}

// --- [CATALOG]

struct Shown {
    std::string_view stage{};
    std::string_view name;
    std::string_view chain{};
    std::string key{stage.empty() ? std::string{name} : std::format("{}.{}", stage, name)};

    auto open(const material_library& library) const {
        const auto read = [&](std::string_view text) { return owned<material_design, material_design_destroy>(material_design_read, &library, text.data(), text.size()); };
        const auto preset = [&] {
            return glz::write_json(glz::obj{"formed", glz::arr{glz::obj{"stage", stage, "base", name}}})
                .transform_error([&](const auto&) { return std::format("Design text for {} could not be written", key); })
                .and_then(read);
        };
        return stage.empty() ? read(chain) : preset();
    }
};

auto shown_by(std::span<const material_stage> stages, std::span<const material_chain> chains) {
    const auto alone = [](const material_stage& stage) static { return stage.surfaces == 1U && stage.role != material_role_field; };
    const auto presets = [](const material_stage& stage) static {
        return data::outcomes::borrowed(stage.presets, stage.preset_count) | std::views::transform([&stage](const material_preset& preset) { return Shown{.stage = stage.name, .name = preset.name}; });
    };
    const auto named = [](const material_chain& chain) static { return Shown{.name = chain.name, .chain = chain.text}; };
    return std::views::concat(stages | std::views::filter(alone) | std::views::transform(presets) | std::views::join, chains | std::views::transform(named)) | std::ranges::to<std::vector>();
}

auto shader_digests(std::span<const material_stage> stages, std::string_view shaders) {
    auto families =
        stages | std::views::transform([](const material_stage& stage) static { return std::pair{std::string_view{stage.name}, std::string_view{stage.family}}; }) | std::ranges::to<std::map>();
    const auto paths = families | std::views::values | std::ranges::to<std::flat_set<std::string_view>>() | std::views::transform([](std::string_view family) static {
        return std::pair{family, std::format("/materials/{}/", family)};
    }) | std::ranges::to<std::vector>();
    auto sources = shaders | std::views::split('\n') | std::views::transform([&](const auto& row) {
        const std::string_view line{row};
        return std::pair{line.substr(0U, line.find(' ')), paths | std::views::filter([&](const auto& path) { return line.contains(path.second); }) | std::views::keys | std::ranges::to<std::vector>()};
    }) | std::ranges::to<std::vector>();
    return [by_stage = std::move(families), hashes = std::move(sources)](const material_design& design) {
        const auto& graph = *material_design_graph_read(&design);
        const auto nodes = std::views::concat(data::outcomes::borrowed(graph.nodes, graph.count), data::outcomes::borrowed(graph.fields, graph.field_count));
        const auto used = nodes
                          | std::views::transform([&](const material_node& node) { return data::outcomes::find(by_stage, node.stage); })
                          | std::views::join
                          | std::ranges::to<std::flat_set<std::string_view>>();
        const auto read = [&](const auto& source) { return source.second.empty() || std::ranges::any_of(source.second, [&](std::string_view family) { return used.contains(family); }); };
        scheduling::Digest held{};
        held.add(std::string_view{material_design_text_read(&design)});
        std::ranges::for_each(hashes | std::views::filter(read) | std::views::keys, [&](std::string_view hash) { held.add(hash); });
        return std::format("{:016x}", held.value());
    };
}

auto write_looks(const material_library& library,
    const std::filesystem::path& listed,
    std::string_view shaders,
    std::span<const char* const> chosen,
    std::ptrdiff_t first,
    std::ptrdiff_t stride,
    scheduling_pace pace) {
    const auto pictures = listed.parent_path() / listed.stem();
    std::filesystem::create_directories(pictures);
    std::string buffer;
    glz::generic earlier{};
    const bool loaded = glz::file_to_buffer(buffer, listed.string()) == glz::error_code::none && !glz::read_json(earlier, buffer);
    const auto cached = loaded ? std::optional<glz::generic&>{earlier} : std::nullopt;
    const auto member = [](std::optional<glz::generic&> parent, std::string_view key) static { return parent && parent->is_object() ? data::outcomes::find(parent->get_object(), key) : std::nullopt; };
    const auto stages = listed_by(library, material_library_stages_read);
    const auto channels = listed_by(library, material_library_channels_read);
    const auto ground = std::ranges::find(channels, material_property_color, &material_channel::property)->unformed;
    const auto digest_of = shader_digests(stages, shaders);
    glz::generic::object_t made{{"ground", glz::generic::array_t{ground.x, ground.y, ground.z}}, {"stages", glz::generic::object_t{}}, {"chains", glz::generic::object_t{}}};
    const auto offered = shown_by(stages, listed_by(library, material_library_chains_read));
    const auto asked = [&](const Shown& shown) { return chosen.empty() || std::ranges::contains(chosen, shown.key); };
    auto refused = chosen | std::views::filter([&](std::string_view name) { return !std::ranges::contains(offered, name, &Shown::key); }) | std::views::transform([](std::string_view name) static {
        return std::format("{} is no look of the library", name);
    }) | std::ranges::to<std::vector>();
    std::ranges::for_each(offered | std::views::filter(asked) | std::views::drop(first) | std::views::stride(stride), [&](const Shown& shown) {
        auto look = shown.open(library).and_then([&](const auto& design) {
            auto digest = digest_of(*design);
            const auto group = shown.stage.empty() ? member(cached, "chains") : member(member(cached, "stages"), shown.stage);
            const auto prior = member(group, shown.name);
            const auto text = [&](std::string_view key) {
                return member(prior, key).and_then([](const glz::generic& held [[clang::lifetimebound]]) static { return data::outcomes::borrowed(held.get_if<std::string>()); });
            };
            const auto picture = text("picture");
            return text("digest") == digest && picture && std::filesystem::exists(pictures / *picture) ? std::expected<glz::generic, std::string>{std::move(*prior)}
                                                                                                       : look_of(*design, shown.key + ".webp", std::move(digest), pictures, pace);
        });
        auto& group = shown.stage.empty() ? made["chains"] : made["stages"][shown.stage];
        look ? void(group[shown.name] = *std::move(look)) : refused.push_back(std::format("{}: {}", shown.key, look.error()));
    });
    const auto written = glz::write_file_json(made, listed.string(), buffer);
    refused.append_range(written ? std::optional{std::format("{} was not written", listed.string())} : std::nullopt);
    return refused;
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto main(int count, char** const words, char** const environment) -> int {
    const auto run = [&] -> std::expected<std::vector<std::string>, graphics::scheduling::Failure> {
        const auto arguments = data::outcomes::borrowed(words, static_cast<std::size_t>(count));
        const bool shared = arguments.size() > 3U && std::string_view{arguments[3]} == "--share";
        std::array<std::ptrdiff_t, 2U> part{};
        const bool parsed = !shared || (arguments.size() >= 5U && !glz::read<glz::opts_validate{}>(part, std::string_view{arguments[4]}));
        const auto [first, stride] = shared ? part : std::array<std::ptrdiff_t, 2U>{0, 1};
        std::string shaders;
        const auto generate = [&] {
            constexpr std::string_view level = "CMAKE_BUILD_PARALLEL_LEVEL=";
            const auto settings = std::ranges::subrange{environment, std::unreachable_sentinel} | std::views::take_while([](const char* row) static { return row != nullptr; });
            const auto budget = std::ranges::find_if(settings, [&](std::string_view row) { return row.starts_with(level); });
            const auto jobs = budget == settings.end() ? 0U : glz::read_json<unsigned>(std::string_view{*budget}.substr(level.size())).value_or(0U);
            const scheduling_pace pace{.share = static_cast<float>(jobs) / static_cast<float>(std::max(1U, std::thread::hardware_concurrency()))};
            const auto library = graphics::material_looks::owned<material_library, material_library_destroy>([](material_library** opened, void** error) static {
                const auto verified = material_interface_verify(materials_interface_digest);
                return verified == scheduling_status_done ? material_library_open(nullptr, nullptr, 0U, nullptr, opened, error) : verified;
            });
            return library ? graphics::material_looks::write_looks(**library, arguments[1], shaders, arguments.subspan(shared ? 5UZ : 3UZ), first, stride, pace) : std::vector{library.error()};
        };
        return arguments.size() < 3U                                                 ? std::vector<std::string>{"Expected a catalog path and a shader digest file"}
               : !parsed || first < 0 || first >= stride                             ? std::vector<std::string>{"--share expects [index,count] with 0 <= index < count"}
               : glz::file_to_buffer(shaders, arguments[2]) != glz::error_code::none ? std::vector{std::format("{} was not read", arguments[2])}
                                                                                     : generate();
    };
    return graphics::scheduling::contain([&] -> std::expected<int, graphics::scheduling::Failure> {
        const auto result = graphics::scheduling::contain(run);
        const auto report = [](const std::string& reason) static { std::println(stderr, "{}", reason); };
        const auto refused = result ? std::span<const std::string>{*result} : std::span<const std::string>{&result.error().message, 1UZ};
        std::ranges::for_each(refused, report);
        return refused.empty() ? EXIT_SUCCESS : EXIT_FAILURE;
    }).value_or(EXIT_FAILURE);
}
