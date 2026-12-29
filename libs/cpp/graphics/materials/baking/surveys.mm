#include "surveys.hxx"

#include <glaze/core/meta.hpp>
#include <simd/simd.h>

#include <bit>
#include <cmath>
#include <cstddef>
#include <functional>
#include <initializer_list>
#include <limits>
#include <numbers>
#include <utility>

#include "data/outcomes/borrowed.hxx"
#include "graphics/imaging/relief/heights.h"
#include "graphics/imaging/relief/regions.h"
#include "graphics/materials/fields/reading.h"
#include "graphics/materials/weathering/exposure.h"

using graphics::scheduling::filled;

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Surveys::Support {
    std::int64_t margin{1};
    std::uint32_t level{};

    auto joined(Support other) const -> Support { return {.margin = std::max(margin, other.margin), .level = std::max(level, other.level)}; }

    static auto disc(float radius, float texel) -> Support {
        constexpr auto box = 1.0 / 12.0;
        constexpr auto spline = 4.0 * box;
        const auto reach = static_cast<double>(radius) / static_cast<double>(texel);
        const auto level = level_of(0.5 * std::log2((0.25 * reach * reach + box) / (box + spline)));
        return {.margin = static_cast<std::int64_t>(3ULL << level), .level = level};
    }

    static auto horizon(const imaging_relief_sky_view& search, float texel) -> Support {
        const auto distance = std::min(static_cast<double>(imaging_relief_side), static_cast<double>(search.radius) / static_cast<double>(texel));
        const auto farthest = std::log2(std::max(distance, 1.0));
        const auto pace = farthest / (std::max(search.steps, 2U) - 1U);
        const auto breadth = std::log2(std::max(std::numbers::ln2 * pace, static_cast<double>(std::numeric_limits<float>::min())));
        const auto level = level_of(farthest + breadth);
        return distance < 1.0 ? Support{} : Support{.margin = static_cast<std::int64_t>(std::ceil(distance)) + static_cast<std::int64_t>(1ULL << level), .level = level};
    }

private:
    static auto level_of(double octave) -> std::uint32_t {
        constexpr auto precision = 1.0 / 256.0;
        return static_cast<std::uint32_t>(std::min(std::ceil(std::max(0.0, octave) + precision), double{std::numeric_limits<std::uint32_t>::digits}));
    }
};

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto usual_finest(float width) -> float { return width / 1024.0F; }

auto carries(const imaging_relief_erosion& weather) -> bool { return weather.ground.dissolving.x > 0.0F; }

auto reads_heights(const Relief_requests& requests, const Relief_survey& survey) -> bool {
    return requests.opens || requests.finest > 0.0F || requests.weathering || requests.wash || !std::ranges::all_of(survey.fields, &Relief_field::pieces);
}

auto pieces_side(double texels) -> std::uint32_t {
    constexpr auto texels_a_piece = 16.0;
    constexpr auto least = 16.0;
    return std::bit_ceil(static_cast<std::uint32_t>(std::clamp(std::ceil(std::sqrt(texels / texels_a_piece)), least, double{material_pieces_side})));
}

auto planes_of(const Relief_requests& requests, const Relief_survey& survey) -> std::map<Formed_map, Formed_plane> {
    std::map<Formed_map, Formed_plane> made{};
    const auto lanes = [](material_property property, std::uint32_t count) static { return lanes_of(std::array{material_lane{.property = property}}, 0U, count); };
    const auto state = [&](Formed_map map, MTLPixelFormat format, std::vector<material_lane> held) { made.emplace(map, Formed_plane{.format = format, .lanes = std::move(held)}); };
    const auto stated = [&](Formed_map map, MTLPixelFormat format, material_property property) { state(map, format, lanes(property, material_property_lanes(property))); };
    std::ranges::for_each(requests.weathering, [&](const imaging_relief_erosion& weather) {
        const auto colored = [&](material_property color, material_property beside) {
            auto held = lanes(color, 3U);
            held.push_back({.property = beside});
            return held;
        };
        state(Formed_map::matter,
            MTLPixelFormatRGBA16Float,
            {{.property = material_property_hardness}, {.property = material_property_pores}, {.property = material_property_moisture}, {.property = material_property_loose}});
        state(Formed_map::bed, MTLPixelFormatRGBA16Float, colored(material_property_base, material_property_visibility));
        state(Formed_map::grains, MTLPixelFormatRGBA16Float, lanes(material_property_matter, 3U));
        state(Formed_map::falls, MTLPixelFormatRG16Float, {{.property = material_property_rain}, {.property = material_property_dustfall}});
        state(Formed_map::stance, MTLPixelFormatRGBA16Float, colored(material_property_facing, material_property_splash));
        const auto sources = carries(weather) ? std::optional{material_property_deposit} : std::nullopt;
        std::ranges::for_each(sources, [&](material_property property) { state(Formed_map::sources, MTLPixelFormatR32Float, lanes(property, 1U)); });
    });
    const auto relief = reads_heights(requests, survey) ? std::optional{material_property_coat_height} : std::nullopt;
    const auto pieces = std::ranges::any_of(survey.fields, &Relief_field::pieces) ? std::optional{material_property_element} : std::nullopt;
    std::ranges::for_each(relief, [&](material_property property) { state(Formed_map::relief, MTLPixelFormatR32Float, lanes(property, 1U)); });
    std::ranges::for_each(pieces, [&](material_property property) { state(Formed_map::pieces, MTLPixelFormatR32Uint, lanes(property, 1U)); });
    std::ranges::for_each(requests.wash, [&](const material_wash& wash) { stated(Formed_map::taken, wash.lane == 0U ? MTLPixelFormatR32Float : MTLPixelFormatRGBA32Float, wash.property); });
    std::ranges::for_each(requests.grouping, [&](const material_grouping& rule) { stated(Formed_map::divided, MTLPixelFormatRGBA32Float, rule.property); });
    return made;
}

auto storm_of(const Domain& domain, const imaging_relief_erosion& process) -> imaging_erosion { return {.domain = domain.relief, .process = process, .continuations = domain.continued()}; }

auto carrying(const imaging_relief_domain& over, const material_wash& wash) -> imaging_relief {
    imaging_relief asked{.domain = over, .downslope = wash.slope, .transport = wash.path};
    asked.transport.channel = wash.lane;
    asked.transport.steps = asked.transport.steps > 0U ? asked.transport.steps : imaging_relief_directions;
    return asked;
}

auto areas_of(const Domain& domain, const material_grouping& rule) -> imaging_region_search {
    return region_search(domain, {.low = rule.low, .high = rule.high, .step = rule.step, .channel = rule.lane, .diagonal = rule.diagonal, .capacity = rule.capacity});
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto convexity_radii(const Program& program) -> std::vector<float> {
    const auto scales = [](float finest) static {
        return std::views::indices(int{material_shape_scales}) | std::views::transform([=](int scale) { return std::ldexp(finest, material_shape_octaves * scale); }) | std::ranges::to<std::vector>();
    };
    auto finest = program.surfaces.nodes
                  | std::views::filter([](const Node& node) static { return node.stage == glz::name_v<material_weathering>; })
                  | std::views::transform([](const Node& node) static { return got<material_weathering>(node.made.record).finest; })
                  | std::views::filter([](float size) static { return size > 0.0F; })
                  | std::ranges::to<std::vector>();
    finest.resize(std::max(finest.size(), 1UZ), usual_finest(program.width()));
    auto radii = program.surfaces.fields
                 | std::views::filter([](const Node& node) static { return node.stage == glz::name_v<material_curvature>; })
                 | std::views::transform([](const Node& node) static { return got<material_curvature>(node.made.record).radius; })
                 | std::ranges::to<std::vector>();
    radii.append_range(finest | std::views::transform(scales) | std::views::join);
    std::ranges::sort(radii);
    radii.erase(std::ranges::unique(radii).begin(), radii.end());
    return radii;
}

// --- [PLANNING]

auto Surveys::plan(const Program& program, const Evaluations& evaluations, std::span<const Forming_plan> formings) -> void {
    const auto& surfaces = program.surfaces;
    const auto weathers = [&](std::size_t index) { return surfaces.nodes[index].stage == glz::name_v<material_weathering>; };
    held.clear();
    span = program.width();
    nodes.assign_range(formings | std::views::transform(&Forming_plan::nodes));
    exposed = std::ranges::any_of(nodes.back(), weathers);
    const auto add_survey = [&](Relief_survey survey) -> std::size_t {
        const auto found =
            std::ranges::find_if(held, [&](const Relief_survey& known) { return Relief_survey{.source = known.source, .external = known.external, .exposure = known.exposure}.answers(survey); });
        const auto added = [&] {
            held.push_back(std::move(survey));
            return held.size() - 1U;
        };
        return found == held.end() ? added() : static_cast<std::size_t>(found - held.begin());
    };
    const auto external = [&](std::size_t at) -> std::optional<std::size_t> { return at == surfaces.graph.formed ? std::optional{add_survey({.source = at, .external = true})} : std::nullopt; };
    const auto measured_on = [&](std::size_t source, std::size_t first, const Relief_field& asked) -> std::optional<Measured_place> {
        const auto formed = std::ranges::find_if(held | std::views::drop(first), [=](const Relief_survey& known) { return known.source == source && !known.external; });
        const auto survey = first + static_cast<std::size_t>(formed - (held | std::views::drop(first)).begin());
        held.insert(held.end(), survey == held.size() ? 1U : 0U, Relief_survey{.source = source});
        auto& fields = held[survey].fields;
        const auto entry = static_cast<std::size_t>(std::ranges::find_if(fields, [&](const Relief_field& known) { return known.answers(asked); }) - fields.begin());
        fields.insert(fields.end(), entry == fields.size() ? 1U : 0U, asked);
        return Measured_place{.survey = survey, .entry = entry};
    };
    const auto measured = [&](const Field_evaluation& evaluation, std::uint32_t number) {
        const auto& field = surfaces.fields[number - 1U];
        const auto stated = got<material_shelter>(field.made.record);
        const bool shelters = field.stage == glz::name_v<material_shelter>;
        const bool finished = environment.finishes(shelters ? material_property_visibility : material_property_convexity);
        const bool once = std::ranges::contains(evaluation.once, number);
        const auto relief = finished ? std::nullopt : measured_on(stated.surface != 0U ? stated.surface : evaluation.before, 0U, {.shelters = shelters, .radius = stated.radius});
        const auto first = relief ? relief->survey : 0UZ;
        const auto pieces = once && !domain.covers_all() ? measured_on(evaluation.before, first, {.shelters = shelters, .radius = stated.radius, .pieces = true, .relief = relief}) : std::nullopt;
        const Field_reading made{.field = number, .relief = relief, .pieces = pieces};
        std::ranges::for_each(made.surveys(), [&](std::size_t survey) { held[survey].entire = held[survey].entire || once; });
        return made;
    };
    sites.assign(surfaces.nodes.size() + 1U, {});
    sites[0].output = external(0U);
    readings.assign(evaluations.plan().evaluations.size(), {});
    std::ranges::for_each(nodes.back(), [&](std::size_t index) {
        auto& site = sites[index + 1U];
        const auto exposure = [&] {
            auto found = got<material_weathering>(evaluations.record(index));
            found.burnish = 0.0F;
            return add_survey({.source = surfaces.nodes[index].before, .exposure = found});
        };
        site.input = weathers(index) && !evaluations.record(index).empty() ? std::optional{exposure()} : std::nullopt;
        std::ranges::for_each(evaluations.needed(index), [&](std::size_t evaluation) {
            const auto& stated = evaluations.plan().evaluations[evaluation];
            auto& reads = readings[evaluation];
            auto found = stated.measured | std::views::take(reads.empty() ? stated.measured.size() : 0UZ) | std::views::transform([&](std::uint32_t field) {
                return measured(stated, field);
            }) | std::ranges::to<std::vector>();
            std::erase_if(found, [](const Field_reading& read) static { return !read.relief && !read.pieces; });
            reads.append_range(found);
            site.fields.append_range(reads | std::views::transform(&Field_reading::surveys) | std::views::join);
        });
        site.output = external(index + 1U);
    });
    std::ranges::for_each(readings, [&](const std::vector<Field_reading>& reads) {
        const auto read = reads | std::views::transform(&Field_reading::surveys) | std::views::join | std::ranges::to<std::vector>();
        const bool apart = std::ranges::any_of(read, [&](std::size_t survey) { return survey != read.front(); });
        std::ranges::for_each(read, [&](std::size_t survey) { held[survey].entire = held[survey].entire || apart; });
    });
}

auto Surveys::behind(std::size_t evaluation) const -> std::optional<const Relief_survey&> {
    const auto read = readings[evaluation] | std::views::take(1) | std::views::transform(&Field_reading::surveys) | std::views::join | std::ranges::to<std::vector>();
    return read.empty() || !held[read.front()].covered ? std::nullopt : std::optional<const Relief_survey&>{held[read.front()]};
}

auto Surveys::map_at(std::optional<Measured_place> place) const -> id<MTLTexture> _Nullable {
    const std::optional<id<MTLTexture>> found = place.and_then([this](const Measured_place& at) { return filled(held[at.survey].fields[at.entry].map); });
    return found.value_or(nil);
}

auto Surveys::maps_of(std::size_t evaluation) const -> std::map<std::uint32_t, Field_maps> {
    return readings[evaluation]
           | std::views::transform([this](const Field_reading& read) { return std::pair{read.field, Field_maps{.relief = map_at(read.relief), .pieces = map_at(read.pieces)}}; })
           | std::ranges::to<std::map<std::uint32_t, Field_maps>>();
}

auto Surveys::ask(Wanted_measures more) -> bool {
    const Wanted_measures joined{.sky = wanted.sky || more.sky, .shape = wanted.shape || more.shape};
    const bool changed = std::exchange(wanted, joined) != joined;
    std::ranges::for_each(held | std::views::filter([=](const Relief_survey& survey) { return changed && survey.external; }), &Relief_survey::forget);
    return changed;
}

auto Surveys::forget() -> void {
    forming.clear();
    std::ranges::for_each(held, &Relief_survey::forget);
}

// --- [REQUESTS]

auto Surveys::search_of(imaging_relief_sky_view stated) const -> imaging_relief_sky_view {
    constexpr auto radius_share = 1.0F / 16.0F;
    return {
        .radius = stated.radius > 0.0F ? stated.radius : radius_share * span,
        .slices = stated.slices > 0U ? stated.slices : imaging_relief_directions,
        .steps = stated.steps > 0U ? std::max(2U, stated.steps) : imaging_relief_directions
    };
}

auto Surveys::search_of(const Relief_requests& requests, const Relief_field& field) const -> imaging_relief_sky_view {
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
        const auto texel = domain.relief.texel_size.x;
        const bool shapes = !environment.finishes(material_property_convexity) && (environment.finest > 0.0F || (wanted.shape && !exposed));
        return Relief_requests{
            .search = environment.exposure.value_or(imaging_relief_sky_view{}),
            .opens = !environment.finishes(material_property_visibility) && (environment.exposure || (wanted.sky && !exposed)),
            .weathering = storms == nullptr ? environment.weathering : std::nullopt,
            .wash = environment.wash,
            .grouping = environment.finishes(material_property_region) ? std::nullopt : environment.grouping,
            .finest = !shapes                     ? 0.0F
                      : environment.finest > 0.0F ? environment.finest
                                                  : std::max(texel, finest())
        };
    };
    return survey.exposure ? process(*survey.exposure) : survey.external ? stated() : Relief_requests{};
}

auto Surveys::forms(const Relief_survey& survey) const -> bool { return !planes_of(requests_of(survey), survey).empty(); }

auto Surveys::finest() const -> float { return environment.finest > 0.0F ? environment.finest : usual_finest(span); }

auto Surveys::pitch() const -> float {
    const auto finest = held | std::views::transform([this](const Relief_survey& survey) {
        const auto requests = requests_of(survey);
        return requests.weathering.transform([&](const imaging_relief_erosion& weather) { return std::min(weather.ground.scale, requests.finest > 0.0F ? requests.finest : weather.ground.scale); });
    });
    const auto least = std::ranges::fold_left(finest | std::views::join, std::numeric_limits<float>::infinity(), std::ranges::min);
    return std::isfinite(least) ? least : 0.0F;
}

// --- [WINDOWS]

auto Surveys::support_of(const Relief_survey& survey) const -> Support {
    const auto texel = domain.relief.texel_size.x;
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
    const auto filled_level = read.level + 2U;
    return domain.covers_all() ? read : Support{.margin = read.margin + static_cast<std::int64_t>(2ULL << filled_level), .level = filled_level};
}

auto Surveys::window_over(const Relief_survey& survey, const Window& need) const -> Window {
    const auto support = support_of(survey);
    const bool entire = whole(survey);
    const auto axis = [&](int at, shading_texture_wrap wrap) {
        const auto length = domain.extent[at];
        const auto block = static_cast<std::int64_t>(1ULL << support.level);
        const auto begins = floor_of(need.first[at] - support.margin, block);
        const auto ends = floor_of(need.end()[at] + support.margin + block - 1, block);
        const bool closes = wrap == shading_texture_wrap_periodic;
        const std::pair inside{closes ? begins : std::max(begins, std::int64_t{0}), closes ? ends : std::min(ends, length)};
        return entire || length % block != 0 || inside.second - inside.first >= length ? std::pair{std::int64_t{0}, length} : std::pair{inside.first, inside.second - inside.first};
    };
    const auto [left, width] = axis(0, domain.relief.across);
    const auto [top, height] = axis(1, domain.relief.down);
    return {.first = {.x = left, .y = top}, .size = {.x = width, .y = height}};
}

auto Surveys::covers(const Relief_survey& survey, const Window& need) const -> bool {
    const auto axis = [&](int at) { return survey.mapped.spans(at, domain.extent) || (survey.covered->first[at] <= need.first[at] && need.end()[at] <= survey.covered->end()[at]); };
    return survey.covered && axis(0) && axis(1);
}

auto Surveys::needs_of(const Window& window, std::optional<std::size_t> reader) const -> std::map<std::size_t, Window> {
    std::map<std::size_t, Window> needs{};
    const auto require = [&](std::optional<std::size_t> reads, const Window& need) {
        const auto surfaces = std::views::concat(std::views::single(0UZ), nodes[surface_of(reads)] | std::views::transform([](std::size_t index) static { return index + 1U; }));
        std::ranges::for_each(surfaces, [&](std::size_t surface) {
            std::ranges::for_each(sites[surface].each() | std::views::filter([&](std::size_t survey) { return reads != survey; }), [&](std::size_t survey) {
                auto& known = needs.try_emplace(survey, need).first->second;
                known = known.joined(need);
            });
        });
    };
    require(reader, window);
    std::ranges::for_each(
        std::views::indices(held.size()) | std::views::reverse | std::views::filter([&](std::size_t survey) { return needs.contains(survey) && !whole(held[survey]) && forms(held[survey]); }),
        [&](std::size_t survey) { require(survey, window_over(held[survey], needs[survey])); });
    return needs;
}

auto Surveys::bytes_over(const Relief_survey& survey, const Window& over) const -> Held_bytes {
    const auto requests = requests_of(survey);
    const auto extent = over.size.grid();
    const auto planes = planes_of(requests, survey);
    const auto bytes = [&](const auto& entry) { return entry.first != Formed_map::relief ? over.texels() * static_cast<double>(texel_bytes(entry.second.format)) : 0.0; };
    const auto relief = [&](const imaging_relief& asked, std::initializer_list<std::uint32_t> later, std::uint32_t role) {
        return Recorder::footprint<imaging_relief_plan>(asked, extent, {}, later, {role});
    };
    const imaging_relief plain{.domain = domain.relief, .complete = domain.covers_all() ? 1U : 0U};
    const auto levels = planes.contains(Formed_map::relief) ? relief(plain, {}, imaging_relief_role_levels) : Held_bytes{};
    const auto open = requests.opens ? relief(plain, {imaging_relief_role_levels}, imaging_relief_role_sky) : Held_bytes{};
    const auto counted = [&] {
        const auto entries = std::pow(static_cast<double>(pieces_side(over.texels())), 2.0);
        return Held_bytes{.kept = 2.0 * static_cast<double>(texel_bytes(MTLPixelFormatRGBA32Float)) * entries, .working = static_cast<double>(sizeof(material_piece_sums)) * entries};
    };
    const auto measured = std::ranges::fold_left(survey.fields, open, [&](Held_bytes sum, const Relief_field& field) {
        return sum.beside(field.pieces ? counted() : relief(plain, {imaging_relief_role_levels}, field.shelters ? imaging_relief_role_sky : imaging_relief_role_curvature));
    });
    const auto weathered = [&](const imaging_relief_erosion& weather) {
        const bool joins = requests.opens && environment.supplied(material_property_visibility) != nil;
        auto worn = Recorder::footprint<imaging_erosion_plan>(storm_of(domain, weather),
            extent,
            domain.mesh(imaging_erosion_role_positions, imaging_erosion_role_charts, imaging_erosion_role_continuations),
            {imaging_erosion_role_facing, carries(weather) ? imaging_erosion_role_sources : imaging_erosion_role_facing},
            {imaging_erosion_role_ground, imaging_erosion_role_runoff, imaging_erosion_role_soil});
        worn.working += joins ? over.texels() * static_cast<double>(texel_bytes(MTLPixelFormatRGBA16Float)) : 0.0;
        return worn;
    };
    const auto carried = [&](const material_wash& wash) {
        const auto moved = relief(carrying(domain.relief, wash), {imaging_relief_role_levels, imaging_relief_role_planes}, imaging_relief_role_carried);
        return Held_bytes{.kept = bytes(*planes.find(Formed_map::taken)), .working = moved.working};
    };
    const auto grouped = [&](const material_grouping& rule) {
        const auto mesh = domain.mesh(imaging_region_role_positions, imaging_region_role_charts, imaging_region_role_continuations);
        return Recorder::footprint<imaging_regions_plan>(areas_of(domain, rule), extent, mesh, {imaging_region_role_values}, {imaging_region_role_entries});
    };
    const bool keeps = requests.finest > 0.0F || requests.weathering;
    const auto planned = Held_bytes{.kept = keeps ? levels.kept : 0.0, .working = levels.working}
                             .beside(measured)
                             .beside(requests.weathering.transform(weathered).value_or(Held_bytes{}))
                             .beside(requests.wash.transform(carried).value_or(Held_bytes{}))
                             .beside(requests.grouping.transform(grouped).value_or(Held_bytes{}));
    return {.kept = planned.kept, .working = std::ranges::fold_left(planes | std::views::transform(bytes), planned.working + (keeps ? 0.0 : levels.kept), std::plus{})};
}

// --- [MEASURING]

auto Surveys::begin(std::size_t index, const Window& over) -> void {
    const auto form = [&](int) {
        auto& survey = held[index];
        auto& made = forming[index];
        survey.forget();
        survey.mapped = over;
        made = {.planes = planes_of(requests_of(survey), survey)};
        const auto levels = static_cast<std::size_t>(std::bit_width(static_cast<std::size_t>(over.size.longest())));
        made.heights = made.planes.contains(Formed_map::relief) ? recorder.storing.image({.format = MTLPixelFormatR32Float, .extent = over.size.grid(), .levels = levels}) : nil;
        std::ranges::for_each(made.planes, [&](auto& entry) {
            auto& [map, plane] = entry;
            plane.texture = map == Formed_map::relief ? levels_of(made.heights, 0U) : recorder.image(plane.format, over.size.grid());
        });
    };
    recorder.wait();
    std::ranges::for_each(std::views::indices(recorder.storing.outcome ? 1 : 0), form);
}

auto Surveys::finish(std::size_t index, const Window& over, const Window& need) -> void {
    auto& survey = held[index];
    const auto requests = requests_of(survey);
    const auto& made = forming[index];
    const auto extent = over.size.grid();
    const auto measured_over = domain.over(over);
    const auto heights = made.heights;
    std::ranges::for_each(filled(heights), [&](id<MTLTexture> levels) {
        recorder.enqueue<imaging_relief_plan>(imaging_relief{.domain = measured_over, .complete = domain.covers_all() ? 1U : 0U}, extent, {}, {{imaging_relief_role_levels, levels}});
    });

    // --- [RELIEF]

    const auto measured = [&](imaging_relief asked, imaging_relief_role role)->id<MTLTexture> _Nullable {
        asked.domain = measured_over;
        asked.region = domain.inside(over, need);
        return heights != nil ? recorder.run<imaging_relief_plan>(asked, extent, {{imaging_relief_role_levels, heights}}, {role}).texture(role) : nil;
    };
    const auto opened = [&](const imaging_relief_sky_view& search) { return measured({.sky_view = search}, imaging_relief_role_sky); };
    const id<MTLTexture> _Nullable sky = requests.opens ? opened(search_of(requests.search)) : nil;
    const auto averaged = [&](const Relief_field& field) {
        const auto side = pieces_side(over.texels());
        const Tile whole{.first = {}, .width = domain.bounds.width, .height = domain.bounds.height};
        const auto measure = scheduling::bytes(
            material_piece_measure{.property = static_cast<std::uint32_t>(field.shelters ? material_property_sky : material_property_convexity), .radius = field.radius, .side = side});
        const id<MTLBuffer> sums = recorder.storing.copy(std::vector<material_piece_sums>(std::size_t{side} * side));
        const id<MTLTexture> means = recorder.image(MTLPixelFormatRGBA32Float, MTLSizeMake(2UZ * side, side, 1U));
        const auto pass = [&](const char* kernel, MTLSize grid, std::vector<id<MTLTexture> _Nullable> textures) {
            auto stated = Recorder::pass({.name = kernel}, whole, std::move(textures), {{3U, sums}}, domain.region(whole, whole.width));
            stated.grid = grid;
            stated.arguments.push_back({.slot = 0U, .value = measure});
            return stated;
        };
        auto counting = pass("material_pieces_counted",
            MTLSizeMake(whole.height, 1U, 1U),
            {made.texture(Formed_map::pieces), map_at(field.relief), id<MTLTexture>{domain.bounds.positions}, id<MTLTexture>{domain.bounds.charts}, id<MTLTexture>{domain.bounds.slots}});
        counting.weight = whole.width;
        recorder.enqueue(environment.supply(std::move(counting), nil));
        recorder.enqueue(pass("material_pieces_averaged", MTLSizeMake(side, side, 1U), {means}));
        return means;
    };
    std::ranges::for_each(survey.fields, [&](Relief_field& field) {
        const auto opening = [&] {
            const auto search = search_of(requests, field);
            return requests.opens && std::is_eq(search.radius <=> search_of(requests.search).radius) ? sky : opened(search);
        };
        field.map = field.pieces ? averaged(field) : field.shelters ? opening() : measured({.curvature = {.radius = field.radius}}, imaging_relief_role_curvature);
    });

    // --- [MATTER]

    const auto grouped = [&](id<MTLTexture> values) {
        recorder.wait();
        auto given = domain.mesh(imaging_region_role_positions, imaging_region_role_charts, imaging_region_role_continuations);
        given.emplace(imaging_region_role_values, values);
        return recorder.run<imaging_regions_plan>(areas_of(domain, *requests.grouping), extent, given, {imaging_region_role_entries}).texture(imaging_region_role_entries);
    };
    const auto weathered = [&](id<MTLTexture> levels) {
        recorder.wait();
        const auto lane = [&](MTLTextureSwizzle channel) {
            return levels_of(made.texture(Formed_map::matter), 0U, 1U, {.red = channel, .green = MTLTextureSwizzleOne, .blue = MTLTextureSwizzleZero, .alpha = MTLTextureSwizzleOne});
        };
        const auto beside = [&](id<MTLTexture> relief) {
            const Tile whole{.first = {}, .width = domain.bounds.width, .height = domain.bounds.height};
            const id<MTLTexture> open = recorder.image(MTLPixelFormatRGBA16Float, extent);
            recorder.enqueue(environment.supply(Recorder::pass({.name = "material_open_sky"}, whole, {open, relief}, {}, domain.region(whole, whole.width)), nil));
            return open;
        };
        const id<MTLTexture> bed = made.texture(Formed_map::bed);
        auto given = domain.mesh(imaging_erosion_role_positions, imaging_erosion_role_charts, imaging_erosion_role_continuations);
        given.insert(
            {{imaging_erosion_role_levels, levels},
                {imaging_erosion_role_sky,
                    sky == nil                                                  ? bed
                    : environment.supplied(material_property_visibility) != nil ? beside(sky)
                                                                                : sky},
                {imaging_erosion_role_supply, made.texture(Formed_map::falls)},
                {imaging_erosion_role_hardness, lane(MTLTextureSwizzleRed)},
                {imaging_erosion_role_pores, lane(MTLTextureSwizzleGreen)},
                {imaging_erosion_role_damp, lane(MTLTextureSwizzleBlue)},
                {imaging_erosion_role_loose, lane(MTLTextureSwizzleAlpha)},
                {imaging_erosion_role_grains, made.texture(Formed_map::grains)},
                {imaging_erosion_role_bed, bed},
                {imaging_erosion_role_sources, made.texture(Formed_map::sources)},
                {imaging_erosion_role_facing, made.texture(Formed_map::stance)}});
        const auto worn =
            recorder.run<imaging_erosion_plan>(storm_of(domain, *requests.weathering), extent, given, {imaging_erosion_role_ground, imaging_erosion_role_runoff, imaging_erosion_role_soil});
        return Exposure_maps{.ground = worn.texture(imaging_erosion_role_ground), .runoff = worn.texture(imaging_erosion_role_runoff), .soil = worn.texture(imaging_erosion_role_soil)};
    };
    const auto carried = [&](id<MTLTexture> matter) {
        recorder.wait();
        const id<MTLTexture> moved = recorder.image(matter.pixelFormat, extent);
        recorder.enqueue<imaging_relief_plan>(
            carrying(measured_over, *requests.wash), extent, {{imaging_relief_role_levels, heights}, {imaging_relief_role_planes, matter}}, {{imaging_relief_role_carried, moved}});
        return moved;
    };
    const auto storm = data::outcomes::borrowed(storms).and_then([&](const Surveys& coarser) { return data::outcomes::borrowed(coarser.held[index].around ? &*coarser.held[index].around : nullptr); });
    const auto worn = filled(requests.weathering ? heights : nil)
                          .transform(weathered)
                          .or_else([&] { return storm.transform([](const Exposure_maps& coarser) static { return coarser; }); })
                          .value_or(Exposure_maps{});
    const Exposure_maps found{
        .sky = sky,
        .ground = worn.ground,
        .runoff = environment.finishes(material_property_runoff) ? nil : worn.runoff,
        .regions = filled(made.texture(Formed_map::divided)).transform(grouped).value_or(nil),
        .heights = requests.finest > 0.0F || (worn.ground != nil && !storm) ? heights : nil,
        .washed = filled(heights != nil ? made.texture(Formed_map::taken) : nil).transform(carried).value_or(nil),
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
