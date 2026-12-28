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

#include "data/outcomes/borrowed.hpp"
#include "graphics/shading/climate.h"
#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/primitives.h"

namespace {

using data::outcomes::borrowed;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto stated(std::span<const std::byte> bytes) -> material_setting {
    std::array<std::byte, sizeof(material_setting)> held{};
    std::ranges::copy(bytes.first(held.size()), held.begin());
    return std::bit_cast<material_setting>(held);
}

auto places_of(const material_setting& held) -> std::span<const material_place> { return borrowed(held.places.first, held.places.count); }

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
    const auto drawn = [](packed_float4 storm) static {
        storm.w *= storm.y;
        return storm;
    };
    const auto open = [&](packed_float4 storm) {
        const auto fallen = climate.rain_days > 0.0F ? climate.rain * (1.0F - place.shelter) / climate.rain_days : 0.0F;
        storm.y = storm.w > 0.0F ? fallen / storm.w : storm.y;
        storm.w = fallen;
        return storm;
    };
    switch (quantity) {
    case material_setting_quantity_years:
        return {1.0F, 0.0F, climate.rain_days, 0.0F};
    case material_setting_quantity_light:
        return material_standing_light(year.light, climate.filtered, upright(place.bearing));
    case material_setting_quantity_drying:
        return material_standing_drying(year, upright(place.bearing), season);
    case material_setting_quantity_rain:
        return material_standing_rain(climate, place.shelter, upright(place.bearing));
    case material_setting_quantity_storm:
        return stands(place) ? open(std::ranges::fold_left(std::views::indices(around), packed_float4{}, on)) : drawn(storm_on(stood, place.bearing));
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

// --- [INTERFACE]

auto material_setting_made(const void* const setting, void* _Nullable const bytes) noexcept -> field_made {
    const auto held = stated(borrowed(static_cast<const std::byte*>(setting), sizeof(material_setting)));
    const auto places = places_of(held);
    const auto made = borrowed(static_cast<std::byte*>(bytes), places.size() * sizeof(material_standing));
    std::ranges::for_each(std::views::zip(places | std::views::transform(standing), std::views::indices(made.size() / sizeof(material_standing))), [&](const auto& row) {
        const auto& [stood, index] = row;
        std::ranges::copy(std::as_bytes(std::span{&stood, 1UZ}), made.subspan(index * sizeof(material_standing)).begin());
    });
    return {.bytes = places.size() * sizeof(material_standing)};
}

auto material_setting_constant(const void* const setting, const packed_float4* _Nullable, const std::size_t, packed_float4* const value) noexcept -> std::uint32_t {
    const auto held = stated(borrowed(static_cast<const std::byte*>(setting), sizeof(material_setting)));
    const auto places = places_of(held);
    const auto years = std::ranges::fold_left(places, 0.0F, [&](float sum, const material_place& place) { return sum + material_place_years(place.since, place.until, held.span); });
    const bool counts = held.quantity == material_setting_quantity_years;
    const auto share = counts ? 1.0F : years > 0.0F ? 1.0F / years : 0.0F;
    const packed_float4 ended{0.0F, counts && !places.empty() && held.span.y != 0.0F ? std::max(places.back().until - held.span.y, 0.0F) : 0.0F, 0.0F, 0.0F};
    const bool faces = held.quantity == material_setting_quantity_drying || held.quantity == material_setting_quantity_rain;
    const bool even = held.quantity != material_setting_quantity_light && !(faces && std::ranges::any_of(places, stands));
    *value = !even ? packed_float4{} : std::ranges::fold_left(places, ended, [&](const packed_float4& sum, const material_place& place) {
        return sum_of(sum, brought(standing(place), held.quantity, held.season), share * material_place_years(place.since, place.until, held.span));
    });
    return even ? 1U : 0U;
}
