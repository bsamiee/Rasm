#include "following.hxx"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <iterator>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <type_traits>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/vectors.h"
#include "graphics/materials/fields/place.h"
#include "graphics/materials/fields/reading.h"
#include "graphics/materials/fields/surface_readings.h"
#include "graphics/materials/weathering/growth.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/shading/climate.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/fields/members.hxx"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/fields/preparation.h"
#include "graphics/shading/weather.h"

#include "catalog.hxx"
#include "forming.h"
#include "library.h"
#include "records.hxx"
#include "slots.h"
#include "texel.h"

#pragma clang assume_nonnull begin

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::fold;
using graphics::scheduling::Cause;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;

namespace graphics::materials {
namespace {

// --- [VALUES] --------------------------------------------------------------------------

template <typename Record>
constexpr std::array<field_member, 0U> surface_field_members{};

template <typename Record>
    requires requires { &Record::surface; }
constexpr std::array surface_field_members<Record>{field_member{.kind = field_member_kind_surface, .offset = __builtin_offsetof(Record, surface), .size = 0U}};

template <>
constexpr std::array surface_field_members<material_setting>{
    field_member{.kind = field_member_kind_authored, .offset = __builtin_offsetof(material_setting, places), .size = sizeof(material_place)},
    field_member{.kind = field_member_kind_made, .offset = __builtin_offsetof(material_setting, standings), .size = sizeof(material_standing)},
    field_member{.kind = field_member_kind_surface, .offset = __builtin_offsetof(material_setting, surface), .size = 0U}
};

template <>
constexpr std::array surface_field_members<material_vine_reading>{
    field_member{.kind = field_member_kind_made, .offset = __builtin_offsetof(material_vine_reading, paths.path.waypoints), .size = sizeof(field_waypoint)}
};

// --- [TYPES] ---------------------------------------------------------------------------

#define SURFACE_FIELD_KIND(type) type##_index,
enum class Surface_field : std::uint8_t { SURFACE_FIELDS(SURFACE_FIELD_KIND) };
#undef SURFACE_FIELD_KIND

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CLIMATE]

auto upright(float bearing) -> packed_float3 { return {.x = std::cos(bearing), .y = 0.0F, .z = std::sin(bearing)}; }

constexpr auto stands(const material_place& place) -> bool { return place.north.x != 0.0F || place.north.y != 0.0F || place.north.z != 0.0F; }

auto opened(const packed_float4& storm) -> packed_float4 {
    constexpr auto coming = 4.0F * std::numbers::inv_pi_v<float> * std::numbers::inv_pi_v<float>;
    const auto each = storm.w > 0.0F ? 1.0F / storm.w : 0.0F;
    return {each * storm.x, each * storm.y, storm.z, storm.y / coming};
}

auto brought(const material_place& place, const material_setting& setting) -> packed_float4 {
    const auto& climate = place.climate;
    const auto annual = [&] { return shading_climate_year_of(&climate); };
    switch (setting.quantity) {
    case material_setting_quantity_years:
        return {1.0F, 0.0F, climate.rain_days, 0.0F};
    case material_setting_quantity_light:
    case material_setting_quantity_drying:
    case material_setting_quantity_rain:
        return setting.on(place, upright(place.bearing), annual);
    case material_setting_quantity_storm: {
        const auto lasting = climate.rain_rate > 0.0F ? 1000.0F * climate.rain / climate.rain_rate : 0.0F;
        const auto share = climate.rain_days > 0.0F ? 1.0F / climate.rain_days : 0.0F;
        const bool around = stands(place);
        const auto normal = around ? packed_float3{.x = 1.0F} : upright(place.bearing);
        auto wind = climate;
        wind.rain_constancy = around ? 0.0F : climate.rain_constancy;
        const auto [fallen, way] = shading_climate_rain_on(wind, normal, shading_weather_wind_height);
        const auto depth = share * fallen * (1.0F - place.shelter);
        const auto dried = [&] {
            const auto year = annual();
            return share * lasting / shading_climate_year_hours * (around ? shading_climate_drying_around(&year) : shading_climate_drying_on(year, normal));
        };
        return {depth * (way.x * normal.z - way.z * normal.x), -depth * way.y, lasting > 0.0F ? dried() : 0.0F, depth};
    }
    case material_setting_quantity_frost: {
        const auto year = annual();
        return {year.frosts_wet, year.frosts, 0.0F, 0.0F};
    }
    case material_setting_quantity_air: {
        const auto year = annual();
        return {climate.temperature + setting.season * climate.temperature_season, std::clamp(climate.humidity + setting.season * climate.humidity_season, 0.0F, 1.0F), year.wet, year.wet_season};
    }
    case material_setting_quantity_fallout:
        return {climate.sulfur, climate.chloride, climate.dust, climate.sulfide};
    }
    __builtin_verbose_trap("place", "a setting answers a quantity no case names");
}

// --- [FIELDS]

constexpr decltype(field_type::made) standings = [](const void* setting, void* _Nullable bytes) static noexcept -> field_made {
    const auto held = got<material_setting>(borrowed(static_cast<const std::byte*>(setting), sizeof(material_setting)));
    const auto places = borrowed(held.places);
    const auto size = places.size() * sizeof(material_standing);
    const auto made = borrowed(static_cast<std::byte*>(bytes), size);
    std::ranges::for_each(std::views::indices(made.size() / sizeof(material_standing)), [&](std::size_t index) {
        const auto& place = places[index];
        put(made.subspan(index * sizeof(material_standing)), material_standing{.place = place, .year = shading_climate_year_of(&place.climate)});
    });
    return {.bytes = size, .count = static_cast<std::uint32_t>(places.size())};
};

constexpr decltype(field_type::constant) climate_value = [](const void* setting, const packed_float4*, std::size_t, packed_float4* value) static noexcept -> std::uint32_t {
    const auto held = got<material_setting>(borrowed(static_cast<const std::byte*>(setting), sizeof(material_setting)));
    const auto places = borrowed(held.places);
    const bool faces = held.quantity == material_setting_quantity_drying || held.quantity == material_setting_quantity_rain;
    const bool even = held.quantity != material_setting_quantity_light && !(faces && std::ranges::any_of(places, stands));
    const auto settled = [&] {
        struct Total {
            packed_float4 values{};
            float weight{};
        };

        const bool pours = held.quantity == material_setting_quantity_storm;
        const bool counts = held.quantity == material_setting_quantity_years;
        const packed_float4 ended{0.0F, counts && !places.empty() && held.span.y != 0.0F ? std::max(places.back().until - held.span.y, 0.0F) : 0.0F, 0.0F, 0.0F};
        const auto total = std::ranges::fold_left(places, Total{.values = ended}, [&](const Total& sum, const material_place& place) {
            const auto amount = material_place_years(place.since, place.until, held.span) * (pours ? place.climate.rain_days : 1.0F);
            const auto added = [&] {
                const auto answer = brought(place, held);
                return Total{.values = sum.values + amount * (answer * material_setting_weights(held.quantity, answer)), .weight = sum.weight + amount};
            };
            return amount > 0.0F ? added() : sum;
        });
        const auto mean = counts ? total.values : total.weight > 0.0F ? total.values / total.weight : packed_float4{};
        return pours ? opened(mean) : material_setting_mean(held.quantity, mean);
    };
    *value = even ? settled() : packed_float4{};
    return even ? 1U : 0U;
};

// --- [SURFACES]

constexpr decltype(field_type::made) vine_tree = [](const void* record, void* _Nullable bytes) static {
    const auto stroke = graphics::shading::field_layout(field_kind_stroke, {});
    return stroke && stroke->made != nullptr ? stroke->made(record, bytes) : field_made{.reason = field_refusal_type};
};

#define SURFACE_FIELD_TYPE(type) \
    field_type{ \
        .name = #type, \
        .size = static_cast<std::uint32_t>(sizeof(type)), \
        .members = surface_field_members<type>.data(), \
        .member_count = surface_field_members<type>.size(), \
        .constant = std::is_same_v<type, material_setting> ? climate_value : nullptr, \
        .made = std::is_same_v<type, material_setting>        ? standings \
                : std::is_same_v<type, material_vine_reading> ? vine_tree \
                                                              : nullptr \
    },
constexpr std::array surface_field_types{SURFACE_FIELDS(SURFACE_FIELD_TYPE)};
#undef SURFACE_FIELD_TYPE

// --- [LISTS]

auto shared_types() {
    return std::views::iota(field_kind_none + 1U, std::uint32_t{field_kind_added})
           | std::views::transform([](std::uint32_t kind) static -> const field_type& { return *field_kind_type(static_cast<field_kind>(kind)); });
}

auto making(std::string_view name) -> std::optional<const field_type&> {
    const auto kinds = shared_types();
    const auto found = std::ranges::find_if(kinds, [&](const field_type& type) { return type.made != nullptr && type.name == name; });
    return found != kinds.end() ? std::optional<const field_type&>{*found} : std::nullopt;
}

auto grown(Record_bytes record, const field_type& type, const field_member& member, const Part& part) -> std::expected<Record_bytes, Failure> {
    const auto* const stated = record.at(part.at).data();
    const auto rows = type.made(stated, nullptr);
    std::vector<std::byte> tree(rows.reason == 0U ? rows.bytes : 0UZ);
    const auto written = tree.empty() ? rows : type.made(stated, tree.data());
    const auto add = [&] {
        const Address list{.list = part.at.list, .offset = part.at.offset + member.offset};
        const auto authored = record.list_at(list);
        const auto target = authored != 0U ? authored : record.list(list);
        record.lists[target - 1U] = std::move(tree);
        put(record.at(list).subspan(sizeof(void*)), rows.count);
        record.linked();
        return std::move(record);
    };
    return written.reason != 0U ? failure(Cause::invalid, std::format("{} cannot be laid out for a shader. Entry {} is refused for reason {}", part.place, written.entry, written.reason))
           : written.bytes != rows.bytes || written.count != rows.count
               ? failure(Cause::invalid, std::format("{} makes {} rows in {} bytes, and measured {} in {}", part.place, written.count, written.bytes, rows.count, rows.bytes))
               : std::expected<Record_bytes, Failure>{add()};
}

// --- [RECORDS]

auto type_of(std::uint32_t type) -> const field_type& { return type < field_kind_added ? *field_kind_type(static_cast<field_kind>(type)) : surface_field_types[type - field_kind_added]; }

auto controls_of(const field_node& node) -> std::span<const field_control> { return borrowed(node.controls, node.control_count); }

// --- [READING]

auto varies_inside_a_piece(Surface_field kind, std::span<const std::byte> record) -> bool {
    const auto varying = [&] {
        const auto property = got<material_reading>(record).property;
        constexpr std::array given{material_property_heat, material_property_age, material_property_projection};
        return !material_property_is_identity(property) && !std::ranges::contains(given, property);
    };
    return kind == Surface_field::material_facing_index || kind == Surface_field::material_edge_index || (kind == Surface_field::material_reading_index && varying())
           || (kind == Surface_field::material_setting_index && got<material_setting>(record).quantity == material_setting_quantity_light);
}

auto holds_on_a_bare_surface(Surface_field kind) -> bool {
    return kind == Surface_field::material_setting_index || kind == Surface_field::material_lift_joints_index || kind == Surface_field::material_wheel_paths_index;
}

auto united(const std::vector<std::uint32_t>& held, const std::vector<std::uint32_t>& more) -> std::vector<std::uint32_t> {
    std::vector<std::uint32_t> both{};
    std::ranges::set_union(held, more, std::back_inserter(both));
    return both;
}

auto merged(const Surface_reads& one, const Surface_reads& other, bool once = false) -> Surface_reads {
    return {
        .reader = one.reader != 0U ? one.reader : other.reader,
        .formed = one.formed != 0U ? one.formed : other.formed,
        .uneven = one.uneven != 0U ? one.uneven : other.uneven,
        .following = one.following || other.following || (once && other.reader != 0U),
        .named = united(one.named, other.named),
        .measured = united(one.measured, other.measured),
        .once = united(one.once, once ? other.measured : other.once),
    };
}

auto reads_of(std::span<const Surface_reads> earlier, const field_node& node) -> Surface_reads {
    const auto& type = type_of(node.type);
    const auto record = borrowed(static_cast<const std::byte*>(node.record), type.size);
    const auto number = static_cast<std::uint32_t>(earlier.size()) + 1U;
    const auto kind = node.type >= field_kind_added ? std::optional{static_cast<Surface_field>(node.type - field_kind_added)} : std::nullopt;
    const bool measures = kind == Surface_field::material_shelter_index || kind == Surface_field::material_curvature_index;
    const auto member = [&](const Surface_reads& held, const field_member& read) -> Surface_reads {
        const auto stated = got<std::uint32_t>(record.subspan(read.offset));
        const bool in_piece = stated == field_basis_stock || stated == field_basis_piece;
        switch (read.kind) {
        case field_member_kind_field:
            return stated != 0U ? merged(held, earlier[stated - 1U]) : held;
        case field_member_kind_basis:
            return merged(held, {.reader = in_piece ? number : 0U, .formed = in_piece ? number : 0U, .following = in_piece});
        case field_member_kind_surface:
            return merged(held,
                {.reader = number,
                    .formed = stated == 0U && kind && holds_on_a_bare_surface(*kind) ? 0U : number,
                    .following = stated == 0U,
                    .named = std::vector<std::uint32_t>(stated != 0U ? 1U : 0U, stated)});
        case field_member_kind_picture:
        case field_member_kind_rows:
        case field_member_kind_authored:
        case field_member_kind_made:
        case field_member_kind_laid:
            return held;
        }
        __builtin_verbose_trap("fields", "a member of a field is of a kind no case names");
    };
    const Surface_reads itself{.uneven = kind && varies_inside_a_piece(*kind, record) ? number : 0U, .measured = std::vector<std::uint32_t>(measures ? 1U : 0U, number)};
    const auto own = std::ranges::fold_left(borrowed(type.members, type.member_count), itself, member);
    const auto followed = [&](const Surface_reads& held, const field_control& control) {
        const auto lays = [&](const field_member& laid) { return laid.kind == field_member_kind_laid && control.rows == 0U && control.offset - laid.offset < laid.size; };
        const bool once = control.reach != field_reach_texel || std::ranges::any_of(borrowed(type.members, type.member_count), lays);
        return merged(held, earlier[control.field - 1U], once);
    };
    return std::ranges::fold_left(controls_of(node), own, followed);
}

auto reads_of(std::span<const field_node> fields) -> std::vector<Surface_reads> {
    std::vector<Surface_reads> reads{};
    reads.reserve(fields.size());
    std::ranges::for_each(fields, [&](const field_node& node) { reads.push_back(node.type != field_kind_none ? reads_of(reads, node) : Surface_reads{}); });
    return reads;
}

auto shares_of(std::span<const field_node> fields, std::span<const Node> stages) -> std::vector<Field_share> {
    const auto controls = [](const Node& node [[clang::lifetimebound]]) static { return node.made.executing(); };
    auto shares = std::views::concat(fields | std::views::transform(controls_of), stages | std::views::transform(controls))
                  | std::views::join
                  | std::views::filter([](const field_control& control) static { return control.response.measure != field_measure_value; })
                  | std::views::transform([](const field_control& control) static { return Field_share{.field = control.field, .measure = control.response.measure}; })
                  | std::ranges::to<std::vector>();
    std::ranges::sort(shares);
    shares.erase(std::ranges::unique(shares).begin(), shares.end());
    return shares;
}

auto unmeasured(std::span<const Field_share> shares) -> std::vector<field_measurement> {
    static constexpr field_distribution nothing{};
    return shares
           | std::views::transform([](const Field_share& share) static { return field_measurement{.field = share.field, .measure = share.measure, .distribution = &nothing}; })
           | std::ranges::to<std::vector>();
}

// --- [LOWERING]

auto accepted(const field_lowered& answer) -> std::expected<field_lowered, field_lowered> {
    return answer.refusal == field_refusal_none ? std::expected<field_lowered, field_lowered>{answer} : std::unexpected{answer};
}

auto reason_of(const field_lowered& answer) -> std::string {
    switch (answer.refusal) {
    case field_refusal_none:
        return "is accepted";
    case field_refusal_type:
        return "is of a type no shader evaluates";
    case field_refusal_order:
        return "reads a field or a row that does not stand before it";
    case field_refusal_steps:
        return std::format("needs more than the {} steps one chain holds. Give a field before it as a picture", std::to_underlying(field_steps_limit));
    case field_refusal_places:
        return std::format("needs more than {} earlier results at once. Give one of them as a picture", std::to_underlying(field_places));
    case field_refusal_record:
        return std::format("cannot be laid out for a shader. Entry {} is refused for reason {}", answer.entry, answer.reason);
    case field_refusal_list:
        return std::format("varies, and a control in row {} of a list follows it. A list serves the whole surface, so its controls follow a field_value", answer.part);
    case field_refusal_distribution:
        return "has a knot at a share of the surface and was not measured";
    case field_refusal_picture:
        return "reads one of its figures from a picture, and has none or a volume";
    case field_refusal_visits:
        return "asks a point to visit more places than a scatter does, and elements past that would go missing. A wider spacing, smaller elements or fewer layers pass";
    case field_refusal_capacity:
        return std::format("needs more room than a shader has, which takes up to {} varying controls in one stage", std::to_underlying(field_controls_limit));
    case field_refusal_memory:
        return "ran out of memory";
    }
    __builtin_verbose_trap("fields", "a refusal is of a kind no case names");
}

// --- [PLANNING]

struct Planner {
    field_graph fields;
    std::vector<Surface_reads> reads;
    Field_plan plan{};

    static auto include(auto& values, const auto& value) -> std::size_t {
        const auto index = static_cast<std::size_t>(std::ranges::find(values, value) - values.begin());
        values.insert(values.end(), index == values.size() ? 1U : 0U, value);
        return index + 1U;
    }

    auto evaluated(const field_control& control, std::uint32_t before) -> Followed_result {
        const auto& read = reads[control.field - 1U];
        const auto surface = read.following || control.reach == field_reach_piece ? before : 0U;
        auto candidates = plan.evaluations | std::views::filter([&](const Field_evaluation& held) { return held.before == surface && held.reach == control.reach && held.surfaces == read.named; });
        const auto present = std::ranges::find_if(candidates, [&](const Field_evaluation& row) { return std::ranges::contains(row.results, control.field); });
        const auto takes = [&](const Field_evaluation& held) {
            const auto all = std::views::concat(held.results, std::views::single(control.field)) | std::ranges::to<std::vector>();
            return lowered(fields, {}, all).refusal == field_refusal_none;
        };
        const auto open = present != candidates.end() ? present : std::ranges::find_if(candidates, takes);
        const auto place = static_cast<std::size_t>(open.base() - plan.evaluations.begin());
        auto& selected = open != candidates.end() ? *open : plan.evaluations.emplace_back(Field_evaluation{.before = surface, .reach = control.reach, .surfaces = read.named});
        selected.measured = united(selected.measured, read.measured);
        selected.once = united(selected.once, control.reach != field_reach_texel ? read.measured : read.once);
        return {.evaluation = place, .result = include(selected.results, control.field), .field = control.field, .lane = control.lane};
    }

    auto add(const Node& node) -> std::expected<void, field_lowered> {
        auto& stage = plan.stages.emplace_back();
        return each(node.made.executing(), [&](const field_control& control) {
            const auto follow = [&] {
                const auto place = include(stage.followed, evaluated(control, node.before));
                stage.controls.emplace_back(control).field = static_cast<std::uint32_t>(place);
            };
            return accepted(lowered(fields, std::span{&control, 1UZ}, {})).and_then([&](const field_lowered& alone) {
                const bool varying = alone.steps != 0U;
                const bool full = varying && stage.controls.size() == field_controls_limit;
                return data::outcomes::require(!full, field_lowered{.refusal = field_refusal_capacity, .field = control.field}).transform([&] {
                    varying ? follow() : stage.settled.push_back(control);
                });
            });
        });
    }
};

}

// --- [EXPORTED]

auto field_nodes(std::span<const Node> fields) -> std::vector<field_node> {
    const auto types = std::views::concat(shared_types(), surface_field_types);
    return fields | std::views::transform([&](const Node& node) {
        const auto found = std::ranges::find(types, node.stage().name, &field_type::name);
        return field_node{
            .type = found != types.end() ? 1U + static_cast<std::uint32_t>(found - types.begin()) : std::uint32_t{field_kind_none},
            .control_count = static_cast<std::uint32_t>(node.made.executing().size()),
            .record = node.made.record.data(),
            .controls = node.made.executing().data()
        };
    }) | std::ranges::to<std::vector>();
}

auto reads_picture(std::string_view stage, std::span<const std::byte> record) -> bool {
    return std::ranges::none_of(shared_types(), [&](const field_type& type) { return type.name == stage && type.pictured != nullptr && type.pictured(record.data()) == 0U; });
}

auto reads_of(std::span<const Node> fields, std::uint32_t number) -> Surface_reads { return number != 0U ? reads_of(field_nodes(fields.first(number))).back() : Surface_reads{}; }

auto varies(std::span<const Node> fields, std::uint32_t number) -> bool { return number == 0U || varies(field_nodes(fields.first(number)), field_control{.field = number, .lanes = 1U}); }

auto graph_of(std::span<const field_node> fields, std::span<const field_measurement> measurements) -> field_graph {
    return {
        .fields = fields.data(),
        .field_count = fields.size(),
        .added = surface_field_types.data(),
        .added_count = surface_field_types.size(),
        .measurements = measurements.data(),
        .measurement_count = measurements.size(),
    };
}

auto lowered(field_graph asked, std::span<const field_control> controls, std::span<const std::uint32_t> results, std::optional<const field_storage&> storage) -> field_lowered {
    asked.controls = controls.data();
    asked.control_count = controls.size();
    asked.results = results.data();
    asked.result_count = results.size();
    return field_graph_lower(&asked, storage ? &*storage : nullptr);
}

auto varies(std::span<const field_node> fields, const field_control& control) -> bool { return lowered(graph_of(fields), std::span{&control, 1UZ}, {}).steps != 0U; }

auto plan_fields(std::span<const field_node> fields, std::span<const Node> stages) -> std::expected<Field_plan, field_lowered> {
    auto shares = shares_of(fields, stages);
    const auto measurements = unmeasured(shares);
    const auto asked = graph_of(fields, measurements);
    return accepted(lowered(asked, {}, {})).and_then([&](const field_lowered&) {
        Planner planner{.fields = asked, .reads = reads_of(fields), .plan = {.shares = std::move(shares)}};
        return each(stages, [&](const Node& node) { return planner.add(node); }).transform([&] { return std::move(planner.plan); });
    });
}

auto guides_in(const Definition& definition, const Record_bytes& record) -> std::vector<Address> {
    const auto guides = [](const Part& part) static {
        return part.definition->parameters | std::views::filter([](const material_parameter& held) static {
            return held.kind == material_parameter_kind_guide;
        }) | std::views::transform([at = part.at](const material_parameter& held) {
            return std::views::indices(std::max(held.count, 1U))
                   | std::views::transform([at, offset = held.offset](std::size_t entry) { return Address{.list = at.list, .offset = at.offset + offset + entry * sizeof(material_guide)}; });
        }) | std::views::join;
    };
    return parts_of(definition, record) | std::views::transform(guides) | std::views::join | std::views::filter([&](const Address& at) {
        return got<material_guide>(record.at(at)).field != 0U;
    }) | std::ranges::to<std::vector>();
}

auto field_failure(std::span<const Node> fields, const field_lowered& answer) -> Failure {
    const auto place = answer.field != 0U && answer.field <= fields.size() ? fields[answer.field - 1U].place : std::string{"a field"};
    return answer.refusal == field_refusal_memory ? Failure{.cause = Cause::out_of_memory, .message = std::format("{} {}", place, reason_of(answer)), .place = place}
                                                  : Failure{refused(material_refusal_unfit, place, reason_of(answer)).error()};
}

auto lowerable(std::span<const Node> stages, std::span<const Node> fields) -> std::expected<void, Failure> {
    const auto nodes = field_nodes(fields);
    return plan_fields(nodes, stages)
        .and_then([&](const Field_plan& plan) {
            const auto measurements = unmeasured(plan.shares);
            const auto asked = graph_of(nodes, measurements);
            const auto fits = [&](std::span<const std::uint32_t> results) -> std::expected<void, field_lowered> {
                const field_storage nothing{};
                const auto answer = lowered(asked, {}, results, nothing);
                return answer.refusal == field_refusal_picture ? std::expected<void, field_lowered>{} : accepted(answer).transform([](const field_lowered&) static {});
            };
            const auto guided = [&](const Node& node) {
                return each(guides_in(node.stage(), node.made), [&](const Address& at) {
                    const auto field = got<material_guide>(node.made.at(at)).field;
                    return fits(std::span{&field, 1UZ});
                });
            };
            return each(plan.evaluations, [&](const Field_evaluation& held) { return fits(held.results); }).and_then([&] { return each(stages, guided); });
        })
        .transform_error([&](const field_lowered& answer) { return field_failure(fields, answer); });
}

auto settled(std::span<const Node> fields, const field_control& control, std::span<std::byte> row) -> std::expected<void, Failure> {
    const auto nodes = field_nodes(fields.first(control.field));
    const field_storage storage{.record = row.data()};
    return accepted(lowered(graph_of(nodes), std::span{&control, 1UZ}, {}, storage)).transform([](const field_lowered&) static {}).transform_error([&](const field_lowered& answer) {
        return field_failure(fields, answer);
    });
}

auto settled(std::span<const field_node> fields, std::span<const field_control> controls, Record_bytes record) -> std::expected<Record_bytes, Failure> {
    const auto lists = record.links | std::views::filter([](const List_link& link) static { return link.at.list == 0U; }) | std::views::transform([&](const List_link& link) {
        auto& rows = record.lists[link.target - 1U];
        const auto count = got<std::uint32_t>(record.at(link.at).subspan(sizeof(void*)));
        return field_list{
            .rows = rows.data(), .place = static_cast<std::uint32_t>(link.at.offset) + 1U, .count = count, .size = static_cast<std::uint32_t>(rows.size() / std::max(count, 1U)), .reserved = 0U
        };
    }) | std::ranges::to<std::vector>();
    const field_storage storage{.record = record.record.data(), .lists = lists.data(), .list_count = lists.size()};
    return accepted(lowered(graph_of(fields), controls, {}, storage)).transform([&](const field_lowered&) { return std::move(record); }).transform_error([](const field_lowered& answer) static {
        return field_failure({}, answer);
    });
}

auto with_made_lists(const Definition& definition, Record_bytes record, const std::string& place) -> std::expected<Record_bytes, Failure> {
    const auto parts = parts_of(definition, record, {}, place);
    return fold(parts | std::views::reverse, std::move(record), [](Record_bytes made, const Part& part) static {
        const auto type = making(part.definition->name);
        const auto members = type ? borrowed(type->members, type->member_count) : std::span<const field_member>{};
        const auto built = [](const field_member& member) static { return member.kind == field_member_kind_made; };
        return fold(members | std::views::filter(built), std::move(made), [&](Record_bytes held, const field_member& member) { return grown(std::move(held), *type, member, part); });
    });
}

auto followed_record(const Followed_stage& stage, std::span<const Field_samples> samples, std::span<const field_measurement> measurements) -> Record_bytes {
    const auto placed = [&](const field_control& control) {
        const auto held = std::ranges::find_if(
            measurements, [&](const field_measurement& measured) { return measured.field == stage.followed[control.field - 1U].field && measured.measure == control.response.measure; });
        return borrowed(control.response.knots) | std::views::transform([&](field_knot knot) {
            knot.at = held != measurements.end() ? field_distribution_value(held->distribution, knot.at) : knot.at;
            return knot;
        }) | std::ranges::to<std::vector>();
    };
    auto controls = stage.controls;
    std::ranges::for_each(controls, [](field_control& control) static { control.response.measure = field_measure_value; });
    const auto followed = stage.followed | std::views::transform([&](const Followed_result& entry) {
        const auto& held = samples[entry.evaluation];
        return material_followed{.samples = held.address + (entry.result - 1U) * held.stride, .lane = entry.lane, .each = held.each};
    }) | std::ranges::to<std::vector>();
    const std::array whole{material_following{
        .controls = {.first = nullptr, .count = static_cast<std::uint32_t>(stage.controls.size()), .offset = 0U},
        .followed = {.first = nullptr, .count = static_cast<std::uint32_t>(followed.size()), .offset = 0U},
    }};
    Record_bytes made{};
    made.record.assign_range(std::as_bytes(std::span{whole}));
    const auto keep = [&](Address at, const auto& rows) { made.lists[made.list(at) - 1U].assign_range(std::as_bytes(std::span{rows})); };
    keep({.offset = offsetof(material_following, controls)}, controls);
    const auto list = made.lists.size();
    keep({.offset = offsetof(material_following, followed)}, followed);
    const auto has_knots = [&](std::size_t index) { return stage.controls[index].response.knots.count != 0U; };
    std::ranges::for_each(std::views::indices(stage.controls.size()) | std::views::filter(has_knots),
        [&](std::size_t index) { keep({.list = list, .offset = index * sizeof(field_control) + offsetof(field_control, response.knots.first)}, placed(stage.controls[index])); });
    return made;
}

}

#pragma clang assume_nonnull end
