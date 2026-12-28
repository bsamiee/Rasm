#include "place.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <numbers>
#include <ranges>
#include <span>

#include "graphics/shading/climate.h"
#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/primitives.h"

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto stated(const void* setting) -> material_setting {
    std::array<std::byte, sizeof(material_setting)> bytes{};
#pragma clang unsafe_buffer_usage begin
    std::ranges::copy(std::span{static_cast<const std::byte*>(setting), bytes.size()}, bytes.begin());
#pragma clang unsafe_buffer_usage end
    return std::bit_cast<material_setting>(bytes);
}

auto places_of(const material_setting& held) -> std::span<const material_place> {
#pragma clang unsafe_buffer_usage begin
    return {held.places.first, held.places.first != nullptr ? held.places.count : 0U};
#pragma clang unsafe_buffer_usage end
}

auto standing(const material_place& place) -> material_standing { return {.place = place, .year = shading_climate_year_of(&place.climate)}; }

auto upright(float bearing) -> packed_float3 { return {std::cos(bearing), 0.0F, std::sin(bearing)}; }

auto storm_on(const material_standing& stood, float bearing) -> packed_float4 {
    constexpr auto height = 10.0F;
    constexpr auto hours = 8766.0F;
    const auto& climate = stood.place.climate;
    const auto normal = upright(bearing);
    const auto [fallen, way] = shading_climate_rain_on(climate, normal, height);
    const auto lasting = climate.rain_rate > 0.0F ? 1000.0F * climate.rain / climate.rain_rate : 0.0F;
    const auto share = climate.rain_days > 0.0F ? 1.0F / climate.rain_days : 0.0F;
    return {way.x * normal.z - way.z * normal.x, -way.y, share * lasting / hours * shading_climate_drying_on(stood.year, normal), share * fallen * (1.0F - stood.place.shelter)};
}

auto sum_of(const packed_float4& one, const packed_float4& other, float share) -> packed_float4 {
    return {one.x + share * other.x, one.y + share * other.y, one.z + share * other.z, one.w + share * other.w};
}

auto stands(const material_place& place) -> bool { return place.north.x != 0.0F || place.north.y != 0.0F || place.north.z != 0.0F; }

auto brought(const material_standing& stood, material_setting_quantity quantity, float season) -> packed_float4 {
    constexpr auto around = 4U;
    const auto& [place, year] = stood;
    const auto& climate = place.climate;
    const auto on = [&](const packed_float4& sum, std::uint32_t side) { return sum_of(sum, storm_on(stood, static_cast<float>(side) * 0.5F * std::numbers::pi_v<float>), 1.0F / around); };
    switch (quantity) {
    case material_setting_quantity_years:
        return {1.0F, 0.0F, climate.rain_days, 0.0F};
    case material_setting_quantity_light:
        return material_standing_light(stood, upright(place.bearing));
    case material_setting_quantity_drying:
        return material_standing_drying(stood, upright(place.bearing), season);
    case material_setting_quantity_rain:
        return material_standing_rain(stood, upright(place.bearing));
    case material_setting_quantity_storm:
        return stands(place) ? std::ranges::fold_left(std::views::indices(around), packed_float4{}, on) : storm_on(stood, place.bearing);
    case material_setting_quantity_frost:
        return {year.frosts_wet, year.frosts, 0.0F, 0.0F};
    case material_setting_quantity_air:
        return {climate.temperature + season * climate.temperature_season, std::clamp(climate.humidity + season * climate.humidity_season, 0.0F, 1.0F), year.wet, 0.0F};
    case material_setting_quantity_fallout:
        return {climate.sulfur, climate.chloride, climate.dust, climate.sulfide};
    }
    __builtin_verbose_trap("place", "a setting answers a quantity no case names");
}

}

// --- [EXPORTS] -------------------------------------------------------------------------

auto material_setting_made(const void* const setting, void* _Nullable const bytes) noexcept -> field_made {
    const auto held = stated(setting);
    const auto places = places_of(held);
#pragma clang unsafe_buffer_usage begin
    const std::span made{static_cast<std::byte*>(bytes), bytes != nullptr ? places.size() * sizeof(material_standing) : 0U};
#pragma clang unsafe_buffer_usage end
    std::ranges::for_each(std::views::zip(places | std::views::transform(standing), std::views::indices(made.size() / sizeof(material_standing))), [&](const auto& row) {
        const auto& [stood, index] = row;
        std::ranges::copy(std::as_bytes(std::span{&stood, 1UZ}), made.subspan(index * sizeof(material_standing)).begin());
    });
    return {.bytes = places.size() * sizeof(material_standing)};
}

auto material_setting_constant(const void* const setting, packed_float4, packed_float4* const value) noexcept -> std::uint32_t {
    const auto held = stated(setting);
    const auto places = places_of(held);
    const auto years = std::ranges::fold_left(places, 0.0F, [&](float sum, const material_place& place) { return sum + material_place_years(place, held.span); });
    const bool counts = held.quantity == material_setting_quantity_years;
    const auto share = counts ? 1.0F : years > 0.0F ? 1.0F / years : 0.0F;
    const packed_float4 ended{0.0F, counts && !places.empty() && held.span.y != 0.0F ? std::max(places.back().until - held.span.y, 0.0F) : 0.0F, 0.0F, 0.0F};
    const bool faces = held.quantity == material_setting_quantity_drying || held.quantity == material_setting_quantity_rain;
    const bool even = held.quantity != material_setting_quantity_light && !(faces && std::ranges::any_of(places, stands));
    *value = !even ? packed_float4{} : std::ranges::fold_left(places, ended, [&](const packed_float4& sum, const material_place& place) {
        return sum_of(sum, brought(standing(place), held.quantity, held.season), share * material_place_years(place, held.span));
    });
    return even ? 1U : 0U;
}
