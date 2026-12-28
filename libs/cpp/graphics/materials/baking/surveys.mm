#include "surveys.hpp"

#include <simd/simd.h>

#include <bit>
#include <cmath>
#include <cstddef>
#include <functional>
#include <limits>
#include <numbers>
#include <utility>

#include "data/outcomes/borrowed.hpp"
#include "graphics/imaging/relief/heights.h"
#include "graphics/imaging/relief/regions.h"
#include "graphics/materials/fields/reading.h"
#include "graphics/scheduling/plan.h"

using graphics::scheduling::bytes;
using graphics::scheduling::filled;

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Surveys::Support {
    std::int64_t margin{1};
    std::int64_t level{};

    auto joined(Support other) const -> Support { return {.margin = std::max(margin, other.margin), .level = std::max(level, other.level)}; }

    static auto disc(float radius, float texel) -> Support {
        constexpr auto box = 1.0 / 12.0;
        constexpr auto spline = 4.0 * box;
        const auto reach = static_cast<double>(radius) / static_cast<double>(texel);
        const auto level = static_cast<std::int64_t>(std::ceil(std::max(0.0, 0.5 * std::log2((0.25 * reach * reach + box) / (box + spline))) + precision));
        return {.margin = std::int64_t{3} << level, .level = level};
    }

    static auto horizon(const Relief_sky_view& search, float texel) -> Support {
        const auto distance = std::min(static_cast<double>(relief_side), static_cast<double>(search.radius) / static_cast<double>(texel));
        const auto farthest = std::log2(std::max(distance, 1.0));
        const auto pace = farthest / (std::max(search.steps, 2U) - 1U);
        const auto breadth = std::log2(std::max(std::numbers::ln2 * pace, static_cast<double>(std::numeric_limits<float>::min())));
        const auto level = static_cast<std::int64_t>(std::ceil(std::max(0.0, farthest + breadth) + precision));
        return distance < 1.0 ? Support{} : Support{.margin = static_cast<std::int64_t>(std::ceil(distance)) + (std::int64_t{1} << level), .level = level};
    }

private:
    static constexpr auto precision = 1.0 / 256.0;
};

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto usual_finest(float width) -> float { return width / 1024.0F; }

auto carries(const Relief_erosion& weather) -> bool { return weather.ground.dissolving.x > 0.0F; }

auto erosion_bytes(const Domain& domain, const Relief_erosion& stated) -> Held_bytes {
    const auto bit = [](imaging_erosion_role role) static { return std::uint64_t{1U} << role; };
    const imaging_erosion asked{.domain = domain.relief, .process = stated, .continuations = static_cast<std::uint32_t>(domain.bounds.continuation_count)};
    const scheduling_request request{
        .width = static_cast<std::uint32_t>(domain.raster.width),
        .height = static_cast<std::uint32_t>(domain.raster.height),
        .held = bit(imaging_erosion_role_facing)
                | (carries(stated) ? bit(imaging_erosion_role_sources) : 0U)
                | (domain.bounds.charts != nullptr ? bit(imaging_erosion_role_charts) : 0U)
                | (asked.continuations > 0U ? bit(imaging_erosion_role_continuations) : 0U),
        .wanted = bit(imaging_erosion_role_ground) | bit(imaging_erosion_role_runoff) | bit(imaging_erosion_role_soil)
    };
    std::vector<std::max_align_t> storage(imaging_erosion_plan(&asked, &request, nullptr, 0U, nullptr) / sizeof(std::max_align_t) + 1U);
    const auto size = imaging_erosion_plan(&asked, &request, storage.data(), storage.size() * sizeof(std::max_align_t), nullptr);
    const auto planned = size > 0U ? *static_cast<const scheduling_plan*>(__builtin_assume_aligned(storage.data(), alignof(scheduling_plan))) : scheduling_plan{};
    const auto held = [&](scheduling_source source) {
        const auto taken = [&](const scheduling_resource& plane) {
            const auto texels = static_cast<double>(plane.extent[0]) * plane.extent[1] * static_cast<double>(texel_bytes(static_cast<MTLPixelFormat>(plane.format)));
            return plane.source == source ? texels + static_cast<double>(plane.bytes) : 0.0;
        };
        return std::ranges::fold_left(data::outcomes::borrowed(planned.resources, planned.resource_count) | std::views::transform(taken), 0.0, std::plus{})
               / (static_cast<double>(request.width) * request.height);
    };
    return {.kept = held(scheduling_source_caller), .working = held(scheduling_source_scratch)};
}

auto reads_heights(const Relief_requests& requests, const Relief_survey& survey) -> bool {
    return requests.opens || requests.finest > 0.0F || requests.weathering || requests.wash || !survey.fields.empty() || requests.ground != nil;
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto search_weight(const Relief_sky_view& search, float texel) -> double {
    const auto distance = std::min(static_cast<double>(relief_side), static_cast<double>(search.radius) / static_cast<double>(texel));
    const auto spacing = std::log2(std::max(1.0, distance)) / (search.steps - 1U);
    const auto refinements = std::min<double>(std::numeric_limits<float>::digits, std::ceil(std::log2(std::max(1.0, distance * spacing * std::numbers::ln2))));
    return search.slices * (1.0 + (distance < 1.0 ? 0.0 : 2.0 * (search.steps + 2.0 * refinements)));
}

auto convexity_radii(const Program& program) -> std::vector<float> {
    const auto scales = [](float finest) static {
        return std::views::indices(int{material_shape_scales}) | std::views::transform([=](int scale) { return std::ldexp(finest, material_shape_octaves * scale); }) | std::ranges::to<std::vector>();
    };
    auto finest = program.surfaces.nodes
                  | std::views::filter([](const Node& node) static { return node.stage == weathering_stage; })
                  | std::views::transform([](const Node& node) static { return got<material_weathering>(node.made.record).finest; })
                  | std::views::filter([](float size) static { return size > 0.0F; })
                  | std::ranges::to<std::vector>();
    finest.resize(std::max(finest.size(), 1UZ), usual_finest(program.width()));
    auto radii = program.surfaces.fields | std::views::filter([](const Node& node) static { return node.stage == "material_curvature"; }) | std::views::transform([](const Node& node) static {
        return got<material_curvature>(node.made.record).radius;
    }) | std::ranges::to<std::vector>();
    radii.append_range(finest | std::views::transform(scales) | std::views::join);
    std::ranges::sort(radii);
    radii.erase(std::ranges::unique(radii).begin(), radii.end());
    return radii;
}

// --- [PLANNING]

auto Surveys::plan(const Program& program, const Evaluations& evaluations, std::span<const Forming_plan> formings) -> void {
    const auto& surfaces = program.surfaces;
    const auto weathers = [&](std::size_t index) { return surfaces.nodes[index].stage == weathering_stage; };
    held.clear();
    span = program.width();
    nodes_.assign_range(formings | std::views::transform(&Forming_plan::nodes));
    exposed = std::ranges::any_of(nodes_.back(), weathers);
    const auto add_survey = [&](Relief_survey survey) -> std::size_t {
        const auto found =
            std::ranges::find_if(held, [&](const Relief_survey& known) { return Relief_survey{.source = known.source, .external = known.external, .exposure = known.exposure}.answers(survey); });
        const auto added = [&] {
            held.push_back(std::move(survey));
            return held.size() - 1U;
        };
        return found == held.end() ? added() : static_cast<std::size_t>(found - held.begin());
    };
    const auto external = [&](std::size_t at) -> std::optional<std::size_t> { return at == surfaces.formed ? std::optional{add_survey({.source = at, .external = true})} : std::nullopt; };
    const auto measured = [&](const Field_evaluation& evaluation, std::uint32_t number) {
        const auto& field = surfaces.fields[number - 1U];
        const auto stated = got<material_shelter>(field.made.record);
        const Relief_field wanted{.shelters = field.stage == "material_shelter", .radius = stated.radius};
        const auto source = std::size_t{stated.surface != 0U ? stated.surface : evaluation.before};
        const auto formed = std::ranges::find_if(held, [=](const Relief_survey& known) { return known.source == source && !known.external; });
        const auto survey = formed != held.end() ? static_cast<std::size_t>(formed - held.begin()) : add_survey({.source = source});
        auto& fields = held[survey].fields;
        const auto entry = static_cast<std::size_t>(std::ranges::find_if(fields, [&](const Relief_field& known) { return known.answers(wanted); }) - fields.begin());
        fields.insert(fields.end(), entry == fields.size() ? 1U : 0U, wanted);
        return Field_reading{.field = number, .survey = survey, .entry = entry};
    };
    sites.assign(surfaces.nodes.size() + 1U, {});
    sites[0].output = external(0U);
    readings.assign(evaluations.plan.evaluations.size(), {});
    std::ranges::for_each(nodes_.back(), [&](std::size_t index) {
        auto& site = sites[index + 1U];
        const auto exposure = [&] {
            auto found = got<material_weathering>(evaluations.record(index));
            found.burnish = 0.0F;
            return add_survey({.source = surfaces.nodes[index].before, .exposure = found});
        };
        site.input = weathers(index) && !evaluations.record(index).empty() ? std::optional{exposure()} : std::nullopt;
        std::ranges::for_each(evaluations.needed(index), [&](std::size_t evaluation) {
            const auto& stated = evaluations.plan.evaluations[evaluation];
            auto& reads = readings[evaluation];
            reads.append_range(
                reads.empty() ? stated.measured | std::views::transform([&](std::uint32_t field) { return measured(stated, field); }) | std::ranges::to<std::vector>() : std::vector<Field_reading>{});
            site.fields.append_range(reads | std::views::transform(&Field_reading::survey));
        });
        site.output = external(index + 1U);
    });
    std::ranges::for_each(readings, [&](const std::vector<Field_reading>& reads) {
        const bool apart = std::ranges::any_of(reads, [&](const Field_reading& read) { return read.survey != reads.front().survey; });
        std::ranges::for_each(reads, [&](const Field_reading& read) { held[read.survey].entire = held[read.survey].entire || apart; });
    });
}

auto Surveys::behind(std::size_t evaluation) const -> std::optional<const Relief_survey&> {
    const auto& reads = readings[evaluation];
    return reads.empty() || !held[reads.front().survey].covered ? std::nullopt : std::optional<const Relief_survey&>{held[reads.front().survey]};
}

auto Surveys::maps_of(std::size_t evaluation) const -> std::map<std::uint32_t, id<MTLTexture>> {
    std::map<std::uint32_t, id<MTLTexture>> maps{};
    std::ranges::for_each(
        readings[evaluation], [&](const Field_reading& read) { std::ranges::for_each(filled(held[read.survey].fields[read.entry].map), [&](id<MTLTexture> map) { maps.emplace(read.field, map); }); });
    return maps;
}

auto Surveys::inherit(std::vector<Relief_survey> earlier, std::size_t unchanged) -> void {
    std::ranges::for_each(held | std::views::filter([=](const Relief_survey& survey) { return survey.source <= unchanged; }), [&](Relief_survey& survey) {
        const auto found = std::ranges::find_if(earlier, [&](const Relief_survey& known) { return known.answers(survey); });
        std::ranges::for_each(found != earlier.end() ? std::optional{std::move(*found)} : std::nullopt, [&](Relief_survey& known) { survey = std::move(known); });
    });
}

auto Surveys::ask(Wanted_measures more) -> void {
    const Wanted_measures joined{.sky = wanted.sky || more.sky, .shape = wanted.shape || more.shape};
    const bool changed = std::exchange(wanted, joined) != joined;
    std::ranges::for_each(held | std::views::filter([=](const Relief_survey& survey) { return changed && survey.external; }), &Relief_survey::forget);
}

auto Surveys::forget() -> void {
    forming.clear();
    measured = false;
    std::ranges::for_each(held, &Relief_survey::forget);
}

// --- [REQUESTS]

auto Surveys::search_of(Relief_sky_view stated) const -> Relief_sky_view {
    constexpr auto radius_share = 1.0F / 16.0F;
    return {
        .radius = stated.radius > 0.0F ? stated.radius : radius_share * span,
        .slices = stated.slices > 0U ? stated.slices : relief_directions,
        .steps = stated.steps > 0U ? std::max(2U, stated.steps) : relief_directions
    };
}

auto Surveys::search_of(const Relief_requests& requests, const Relief_field& field) const -> Relief_sky_view {
    auto search = requests.search;
    search.radius = field.radius;
    return search_of(search);
}

auto Surveys::requests_of(const Relief_survey& survey) const -> Relief_requests {
    const auto process = [this](const material_weathering& exposure) {
        auto weather = exposure.weather;
        const bool washes = exposure.reach > 0.0F && weather.storm.storms > 0.0F;
        weather.ground.dissolving.x = washes ? 1.0F / weather.storm.storms : 0.0F;
        weather.ground.fixing.x = washes ? 1.0F / exposure.reach : 0.0F;
        return Relief_requests{
            .search = exposure.sky,
            .opens = !environment.finishes(material_property_visibility),
            .weathering = storms == nullptr && weather.storm.storms > 0.0F ? std::optional{weather} : std::nullopt,
            .finest = exposure.finest
        };
    };
    const auto stated = [&] {
        const auto texel = recorder.domain.relief.texel_size.x;
        const auto finest = environment.finest > 0.0F ? environment.finest : wanted.shape && !exposed ? std::max(texel, usual_finest(span)) : 0.0F;
        return Relief_requests{
            .ground = environment.ground,
            .runoff = environment.runoff,
            .search = environment.exposure.value_or(Relief_sky_view{}),
            .opens = !environment.finishes(material_property_visibility) && (environment.exposure || (wanted.sky && !exposed)),
            .weathering = storms == nullptr && environment.ground == nil ? environment.weathering : std::nullopt,
            .wash = environment.wash,
            .grouping = environment.supplied(material_property_region) == nil ? environment.grouping : std::nullopt,
            .finest = environment.finishes(material_property_convexity) ? 0.0F : finest
        };
    };
    return survey.exposure ? process(*survey.exposure) : survey.external ? stated() : Relief_requests{};
}

auto Surveys::pitch() const -> float {
    const auto finest = held | std::views::transform([this](const Relief_survey& survey) {
        const auto requests = requests_of(survey);
        return requests.weathering.transform([&](const Relief_erosion& weather) { return std::min(weather.ground.scale, requests.finest > 0.0F ? requests.finest : weather.ground.scale); });
    });
    const auto least = std::ranges::fold_left(finest | std::views::join, std::numeric_limits<float>::infinity(), std::ranges::min);
    return std::isfinite(least) ? least : 0.0F;
}

// --- [WINDOWS]

auto Surveys::support_of(const Relief_survey& survey) const -> Support {
    const auto texel = recorder.domain.relief.texel_size.x;
    const auto requests = requests_of(survey);
    const auto washed = [&](const material_wash& wash) {
        const auto slope = Support::disc(wash.slope.radius, texel);
        return Support{.margin = static_cast<std::int64_t>(std::ceil(std::abs(wash.path.distance) / texel)) + slope.margin + 2, .level = slope.level};
    };
    const auto stated = Support{}
                            .joined(requests.opens ? Support::horizon(search_of(requests.search), texel) : Support{})
                            .joined(requests.finest > 0.0F ? Support::disc(std::ldexp(requests.finest, material_shape_octaves * (material_shape_scales - 1)), texel) : Support{})
                            .joined(requests.wash.transform(washed).value_or(Support{}));
    const auto read = std::ranges::fold_left(survey.fields, stated, [&](Support joined, const Relief_field& field) {
        return joined.joined(field.shelters ? Support::horizon(search_of(requests, field), texel) : Support::disc(field.radius, texel));
    });
    const auto filled_level = read.level + 2;
    return recorder.domain.covers_all() ? read : Support{.margin = read.margin + (std::int64_t{2} << filled_level), .level = filled_level};
}

auto Surveys::window_over(const Relief_survey& survey, const Window& need) const -> Window {
    const auto& domain = recorder.domain;
    const auto support = support_of(survey);
    const bool entire = whole(survey);
    const auto axis = [&](int at, metal_wrap_mode_code wrap) {
        const auto length = domain.extent[at];
        const auto block = std::int64_t{1} << support.level;
        const auto begins = floor_of(need.first[at] - support.margin, block);
        const auto ends = floor_of(need.end()[at] + support.margin + block - 1, block);
        const bool closes = wrap == metal_wrap_mode_code_periodic;
        const std::pair inside{closes ? begins : std::max(begins, std::int64_t{0}), closes ? ends : std::min(ends, length)};
        return entire || length % block != 0 || inside.second - inside.first >= length ? std::pair{std::int64_t{0}, length} : std::pair{inside.first, inside.second - inside.first};
    };
    const auto [left, width] = axis(0, domain.relief.across);
    const auto [top, height] = axis(1, domain.relief.down);
    return {.first = {.x = left, .y = top}, .size = {.x = width, .y = height}};
}

auto Surveys::covers(const Relief_survey& survey, const Window& need) const -> bool {
    const auto axis = [&](int at) { return survey.mapped.spans(at, recorder.domain.extent) || (survey.covered->first[at] <= need.first[at] && need.end()[at] <= survey.covered->end()[at]); };
    return survey.covered && axis(0) && axis(1);
}

auto Surveys::needs_of(const Window& window, std::size_t count) const -> std::map<std::size_t, Window> {
    std::map<std::size_t, Window> needs{};
    const auto require = [&](std::size_t before, const Window& need) {
        const auto surfaces = std::views::concat(std::views::single(0UZ), nodes_[before] | std::views::transform([](std::size_t index) static { return index + 1U; }));
        std::ranges::for_each(surfaces, [&](std::size_t surface) {
            std::ranges::for_each(sites[surface].each(), [&](std::size_t survey) {
                const auto [known, fresh] = needs.try_emplace(survey, need);
                known->second = fresh ? need : known->second.joined(need);
            });
        });
    };
    require(count, window);
    std::ranges::for_each(std::views::indices(held.size()) | std::views::reverse | std::views::filter([&](std::size_t survey) { return needs.contains(survey); }),
        [&](std::size_t survey) { require(held[survey].source, window_over(held[survey], needs.at(survey))); });
    return needs;
}

auto Surveys::bytes_over(const Relief_survey& survey, const Window& over) const -> Held_bytes {
    constexpr auto pyramid_share = 4.0 / 3.0;
    constexpr auto sky = 4.0 * sizeof(std::uint16_t);
    const auto requests = requests_of(survey);
    const auto erosion = requests.weathering.transform([&](const Relief_erosion& weather) { return erosion_bytes(recorder.domain, weather); }).value_or(Held_bytes{});
    const auto lanes = requests.wash.transform([](const material_wash& wash) static { return wash.lane == 0U ? sizeof(float) : sizeof(simd_float4); }).value_or(0U);
    const auto heights = reads_heights(requests, survey) ? pyramid_share * sizeof(float) : 0.0;
    const auto fields = std::ranges::fold_left(survey.fields, 0.0, [&](double sum, const Relief_field& field) { return sum + (field.shelters ? sky : sizeof(simd_float4)); });
    const auto grouped = requests.grouping ? sizeof(simd_float4) + sizeof(std::uint32_t) + region_bytes() + recorder.domain.nearest_bytes() : 0.0;
    const auto shares = heights > 0.0 && !recorder.domain.covers_all() ? pyramid_share * sizeof(std::uint16_t) : 0.0;
    const auto ground = requests.weathering.transform([](const Relief_erosion& weather) static { return 4.0 * sky + (carries(weather) ? sizeof(float) : 0.0); }).value_or(0.0);
    const bool keeps = requests.finest > 0.0F || requests.weathering || requests.ground != nil;
    const auto kept = (keeps ? heights : 0.0) + (requests.opens ? sky : 0.0) + fields + static_cast<double>(lanes) + erosion.kept + (requests.grouping ? sizeof(std::uint32_t) : 0.0);
    const auto working = (keeps ? 0.0 : heights) + shares + ground + static_cast<double>(lanes) + (lanes > 0U ? sizeof(std::uint32_t) : 0.0) + std::max(erosion.working, grouped);
    return {.kept = over.texels() * kept, .working = over.texels() * working};
}

// --- [MEASURING]

auto Surveys::begin(std::size_t index, const Window& over) -> void {
    auto& survey = held[index];
    const auto requests = requests_of(survey);
    survey.forget();
    survey.mapped = over;
    const auto levels = static_cast<std::size_t>(std::bit_width(static_cast<std::size_t>(over.size.longest())));
    const auto size = MTLSizeMake(static_cast<std::size_t>(over.size.x), static_cast<std::size_t>(over.size.y), 1U);
    const auto ground = [&] { return requests.weathering ? recorder.image(MTLPixelFormatRGBA16Float, size) : nil; };
    const id<MTLTexture> _Nullable heights = reads_heights(requests, survey) ? recorder.storing.image({.format = MTLPixelFormatR32Float, .extent = size, .levels = levels}) : nil;
    forming[index] = {
        .heights = heights,
        .relief = levels_of(heights, 0U),
        .taken = requests.wash ? recorder.image(requests.wash->lane == 0U ? MTLPixelFormatR32Float : MTLPixelFormatRGBA32Float, size) : nil,
        .divided = requests.grouping ? recorder.image(MTLPixelFormatRGBA32Float, size) : nil,
        .matter = ground(),
        .bed = ground(),
        .grains = ground(),
        .stance = ground(),
        .sources = requests.weathering.transform(carries).value_or(false) ? recorder.image(MTLPixelFormatR32Float, size) : nil
    };
}

auto Surveys::planes_of(std::size_t index) const -> std::vector<material_plane> {
    const auto& made = forming.at(index);
    const auto requests = requests_of(held[index]);
    const auto colored = [](id<MTLTexture> _Nullable texture, material_property color, material_property beside) static {
        return material_plane{
            .texture = (__bridge void*)texture, .lanes = {{.property = color, .lane = 0U}, {.property = color, .lane = 1U}, {.property = color, .lane = 2U}, {.property = beside}}, .lane_count = 4U
        };
    };
    const std::array formed{
        material_plane{
            .texture = (__bridge void*)made.matter,
            .lanes = {{.property = material_property_hardness}, {.property = material_property_pores}, {.property = material_property_moisture}, {.property = material_property_loose}},
            .lane_count = 4U
        },
        colored(made.bed, material_property_base, material_property_visibility),
        colored(made.grains, material_property_matter, material_property_rain),
        colored(made.stance, material_property_facing, material_property_splash),
        material_plane{.texture = (__bridge void*)made.relief, .lanes = {{.property = material_property_coat_height}}},
        material_plane{.texture = (__bridge void*)made.sources, .lanes = {{.property = material_property_deposit}}},
        material_plane{.texture = (__bridge void*)made.taken, .lanes = {{.property = requests.wash ? requests.wash->property : material_property_base}}},
        material_plane{.texture = (__bridge void*)made.divided, .lanes = {{.property = requests.grouping ? requests.grouping->property : material_property_base}}}
    };
    return formed | std::views::filter([](const material_plane& plane) static { return plane.texture != nullptr; }) | std::ranges::to<std::vector>();
}

auto Surveys::reduce(id<MTLTexture> _Nullable heights, const Relief_domain& over) -> void {
    const auto levels = heights != nil ? heights.mipmapLevelCount : 1UZ;
    const auto grid = [&](std::size_t level) { return MTLSizeMake(std::max(heights.width >> level, 1UZ), std::max(heights.height >> level, 1UZ), 1U); };
    const bool parted = levels > 1U && !recorder.domain.covers_all();
    const id<MTLTexture> _Nullable shares = parted ? recorder.storing.image({.format = MTLPixelFormatR16Unorm, .extent = grid(0U), .levels = levels}) : nil;
    std::ranges::for_each(std::views::iota(1UZ, levels), [&](std::size_t level) {
        recorder.dispatch("relief_statistics",
            grid(level),
            {levels_of(heights, level), levels_of(heights, level - 1U), levels_of(shares, level), level > 1U ? levels_of(shares, level - 1U) : nil},
            {{.slot = 0U, .value = bytes(Relief_level{})}});
    });
    std::ranges::for_each(std::views::indices(parted ? levels - 1U : 0UZ) | std::views::reverse,
        [&](std::size_t level) { recorder.dispatch("imaging_height_fill", grid(level), {levels_of(heights, level), levels_of(heights, level + 1U)}, {{.slot = 1U, .value = bytes(over)}}); });
}

auto Surveys::map_relief(id<MTLTexture> relief, const Window& over, const Window& need, MTLPixelFormat format, std::array<const char*, 2U> kernels, std::vector<std::byte> settings, double weight)
    -> id<MTLTexture> {
    const auto& domain = recorder.domain;
    const id<MTLTexture> map = recorder.image(format, over.size);
    const auto inside = domain.interior(over, need);
    recorder.enqueue(environment.supply({
        .kernel = {.name = kernels[environment.supplies.empty() ? 0U : 1U]},
        .grid = inside.grid,
        .origin = inside.origin,
        .textures = {map, relief},
        .arguments =
            {{.slot = 0U, .value = std::move(settings)},
                {.slot = 1U, .value = bytes(domain.over(over))},
                {.slot = 2U, .value = bytes(std::array{domain.origin_of(over), metal_grid_origin{.x = domain.bounds.width, .y = domain.bounds.height}})}},
        .weight = weight,
    }));
    return map;
}

auto Surveys::finish(std::size_t index, const Window& over, const Window& need) -> void {
    auto& survey = held[index];
    const auto requests = requests_of(survey);
    const auto& made = forming.at(index);
    const auto raster = recorder.domain.raster;
    const auto measured_over = recorder.domain.over(over);
    const auto heights = made.heights;
    reduce(heights, measured_over);

    // --- [RELIEF]

    const auto opened = [&](const Relief_sky_view& search) {
        const auto weight = search_weight(search, simd_reduce_min(recorder.domain.relief.texel_size));
        return heights != nil ? map_relief(heights, over, need, MTLPixelFormatRGBA16Float, {"relief_sky_view", "material_sky"}, bytes(search), weight) : nil;
    };
    const auto curved = [&](float radius) {
        return heights != nil ? map_relief(heights, over, need, MTLPixelFormatRGBA32Float, {"relief_curvature", "material_curvature"}, bytes(Relief_curvature{.radius = radius}), 1.0) : nil;
    };
    const id<MTLTexture> _Nullable sky = requests.opens ? opened(search_of(requests.search)) : nil;
    std::ranges::for_each(survey.fields, [&](Relief_field& field) {
        const auto opening = [&] {
            const auto search = search_of(requests, field);
            return requests.opens && std::is_eq(search.radius <=> search_of(requests.search).radius) ? sky : opened(search);
        };
        field.map = field.shelters ? opening() : curved(field.radius);
    });

    // --- [MATTER]

    const auto grouped = [&](id<MTLTexture> values) {
        const auto& rule = *requests.grouping;
        const auto& bounds = recorder.domain.bounds;
        const auto search = region_search(recorder.domain, {.low = rule.low, .high = rule.high, .step = rule.step, .channel = rule.lane, .diagonal = rule.diagonal, .capacity = rule.capacity});
        return recorder
            .run<imaging_regions_plan>(search,
                raster,
                {{imaging_region_role_values, values}, {imaging_region_role_elements, borrowed(bounds.charts)}, {imaging_region_role_coverage, borrowed(bounds.positions)}},
                {{imaging_region_role_entries, nil}})
            .texture(imaging_region_role_entries);
    };
    const auto weathered = [&](id<MTLTexture> levels) {
        const auto lane_of = [](id<MTLTexture> plane, MTLTextureSwizzle channel) static {
            const MTLTextureSwizzleChannels channels{.red = channel, .green = MTLTextureSwizzleOne, .blue = MTLTextureSwizzleZero, .alpha = MTLTextureSwizzleOne};
            return levels_of(plane, 0U, 1U, channels);
        };
        const auto lane = [&](MTLTextureSwizzle channel) { return lane_of(made.matter, channel); };
        const auto& domain = recorder.domain;
        const imaging_erosion asked{.domain = domain.relief, .process = *requests.weathering, .continuations = static_cast<std::uint32_t>(domain.bounds.continuation_count)};
        const auto worn = recorder.run<imaging_erosion_plan>(asked,
            raster,
            {{imaging_erosion_role_levels, levels},
                {imaging_erosion_role_sky, sky != nil ? sky : made.bed},
                {imaging_erosion_role_supply, environment.rainfall != nil ? environment.rainfall : lane_of(made.grains, MTLTextureSwizzleAlpha)},
                {imaging_erosion_role_hardness, environment.hardness != nil ? environment.hardness : lane(MTLTextureSwizzleRed)},
                {imaging_erosion_role_pores, lane(MTLTextureSwizzleGreen)},
                {imaging_erosion_role_damp, lane(MTLTextureSwizzleBlue)},
                {imaging_erosion_role_loose, lane(MTLTextureSwizzleAlpha)},
                {imaging_erosion_role_grains, made.grains},
                {imaging_erosion_role_bed, made.bed},
                {imaging_erosion_role_sources, made.sources},
                {imaging_erosion_role_facing, made.stance},
                {imaging_erosion_role_charts, borrowed(domain.bounds.charts)},
                {imaging_erosion_role_continuations, domain.continuations}},
            {{imaging_erosion_role_ground, nil}, {imaging_erosion_role_runoff, nil}, {imaging_erosion_role_soil, nil}});
        return Exposure_maps{.ground = worn.texture(imaging_erosion_role_ground), .runoff = worn.texture(imaging_erosion_role_runoff), .soil = worn.texture(imaging_erosion_role_soil)};
    };
    const auto carried = [&](id<MTLTexture> matter) {
        const auto& wash = *requests.wash;
        const id<MTLTexture> moved = recorder.image(matter.pixelFormat, over.size);
        imaging_relief asked{.domain = measured_over, .downslope = wash.slope, .transport = wash.path};
        asked.transport.channel = wash.lane;
        asked.transport.steps = asked.transport.steps > 0U ? asked.transport.steps : relief_directions;
        recorder.run<imaging_relief_plan>(
            asked, MTLSizeMake(matter.width, matter.height, 1U), {{imaging_relief_role_levels, heights}, {imaging_relief_role_planes, matter}}, {{imaging_relief_role_carried, moved}});
        return moved;
    };
    const auto storm = data::outcomes::borrowed(storms).and_then([&](const Surveys& coarser) { return data::outcomes::borrowed(coarser.held[index].around ? &*coarser.held[index].around : nullptr); });
    const auto worn = filled(requests.weathering ? heights : nil)
                          .transform(weathered)
                          .or_else([&] { return storm.transform([](const Exposure_maps& coarser) static { return coarser; }); })
                          .value_or(Exposure_maps{.ground = requests.ground});
    const Exposure_maps found{
        .sky = sky,
        .ground = worn.ground,
        .runoff = requests.runoff != nil ? requests.runoff : worn.runoff,
        .regions = filled(made.divided).transform(grouped).value_or(nil),
        .heights = requests.finest > 0.0F || (worn.ground != nil && !storm) ? heights : nil,
        .washed = filled(heights != nil ? made.taken : nil).transform(carried).value_or(nil),
        .soil = worn.soil,
        .unworn = storm ? storm->heights : nil,
        .finest = requests.finest,
        .lane = requests.wash ? requests.wash->lane : 0U
    };
    const bool stated = found.sky != nil || found.runoff != nil || found.regions != nil;
    survey.around = stated || found.ground != nil || requests.finest > 0.0F || requests.wash ? std::optional{found} : std::nullopt;
    survey.covered = need;
}

}
