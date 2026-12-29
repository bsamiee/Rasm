#include "place.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <numbers>
#include <ranges>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "graphics/materials/catalog.hxx"
#include "graphics/shading/climate.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/weather.h"

namespace {

using data::outcomes::borrowed;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto upright(float bearing) -> packed_float3 { return {.x = std::cos(bearing), .y = 0.0F, .z = std::sin(bearing)}; }

auto sum_of(const packed_float4& one, const packed_float4& other, float share) -> packed_float4 {
    return {one.x + share * other.x, one.y + share * other.y, one.z + share * other.z, one.w + share * other.w};
}

auto weighed(const packed_float4& answer, const packed_float4& weights) -> packed_float4 { return {answer.x * weights.x, answer.y * weights.y, answer.z * weights.z, answer.w * weights.w}; }

auto stands(const material_place& place) -> bool { return place.north.x != 0.0F || place.north.y != 0.0F || place.north.z != 0.0F; }

auto opened(const packed_float4& storm) -> packed_float4 {
    constexpr auto coming = 4.0F * std::numbers::inv_pi_v<float> * std::numbers::inv_pi_v<float>;
    const auto each = storm.w > 0.0F ? 1.0F / storm.w : 0.0F;
    return {each * storm.x, each * storm.y, storm.z, storm.y / coming};
}

auto brought(const material_place& place, material_setting_quantity quantity, float season) -> packed_float4 {
    const auto& climate = place.climate;
    switch (quantity) {
    case material_setting_quantity_years:
        return {1.0F, 0.0F, climate.rain_days, 0.0F};
    case material_setting_quantity_light:
        return material_standing_light(shading_climate_year_of(&climate), climate.filtered, upright(place.bearing));
    case material_setting_quantity_drying:
        return material_standing_drying(shading_climate_year_of(&climate), upright(place.bearing), season);
    case material_setting_quantity_rain:
        return material_standing_rain(climate, place.shelter, upright(place.bearing));
    case material_setting_quantity_storm: {
        const auto year = shading_climate_year_of(&climate);
        const auto lasting = climate.rain_rate > 0.0F ? 1000.0F * climate.rain / climate.rain_rate : 0.0F;
        const auto share = climate.rain_days > 0.0F ? 1.0F / climate.rain_days : 0.0F;
        const bool around = stands(place);
        const auto normal = around ? packed_float3{.x = 1.0F} : upright(place.bearing);
        auto wind = climate;
        wind.rain_constancy = around ? 0.0F : climate.rain_constancy;
        const auto [fallen, way] = shading_climate_rain_on(wind, normal, shading_weather_wind_height);
        const auto depth = share * fallen * (1.0F - place.shelter);
        const auto drying = around ? shading_climate_drying_around(&year) : shading_climate_drying_on(year, normal);
        return {depth * (way.x * normal.z - way.z * normal.x), -depth * way.y, share * lasting / shading_climate_year_hours * drying, depth};
    }
    case material_setting_quantity_frost: {
        const auto year = shading_climate_year_of(&climate);
        return {year.frosts_wet, year.frosts, 0.0F, 0.0F};
    }
    case material_setting_quantity_air: {
        const auto year = shading_climate_year_of(&climate);
        return {climate.temperature + season * climate.temperature_season, std::clamp(climate.humidity + season * climate.humidity_season, 0.0F, 1.0F), year.wet, year.wet_season};
    }
    case material_setting_quantity_fallout:
        return {climate.sulfur, climate.chloride, climate.dust, climate.sulfide};
    }
    __builtin_verbose_trap("place", "a setting answers a quantity no case names");
}

}

// --- [INTERFACE]

auto material_setting_made(const void* const setting, void* _Nullable const bytes) noexcept -> field_made {
    const auto held = graphics::materials::got<material_setting>(borrowed(static_cast<const std::byte*>(setting), sizeof(material_setting)));
    const auto places = borrowed(held.places.first, held.places.count);
    const auto size = places.size() * sizeof(material_standing);
    const auto made = borrowed(static_cast<std::byte*>(bytes), size);
    std::ranges::for_each(std::views::indices(made.size() / sizeof(material_standing)), [&](std::size_t index) {
        const auto& place = places[index];
        graphics::materials::put(made.subspan(index * sizeof(material_standing)), material_standing{.place = place, .year = shading_climate_year_of(&place.climate)});
    });
    return {.bytes = size, .count = held.places.count};
}

auto material_setting_constant(const void* const setting, const packed_float4* _Nullable, const std::size_t, packed_float4* const value) noexcept -> std::uint32_t {
    const auto held = graphics::materials::got<material_setting>(borrowed(static_cast<const std::byte*>(setting), sizeof(material_setting)));
    const auto places = borrowed(held.places.first, held.places.count);
    const bool pours = held.quantity == material_setting_quantity_storm;
    const auto weight = [&](const material_place& place) { return material_place_years(place.since, place.until, held.span) * (pours ? place.climate.rain_days : 1.0F); };
    const bool counts = held.quantity == material_setting_quantity_years;
    const auto whole = counts ? 1.0F : std::ranges::fold_left(places, 0.0F, [&](float sum, const material_place& place) { return sum + weight(place); });
    const auto share = whole > 0.0F ? 1.0F / whole : 0.0F;
    const packed_float4 ended{0.0F, counts && !places.empty() && held.span.y != 0.0F ? std::max(places.back().until - held.span.y, 0.0F) : 0.0F, 0.0F, 0.0F};
    const bool faces = held.quantity == material_setting_quantity_drying || held.quantity == material_setting_quantity_rain;
    const bool even = held.quantity != material_setting_quantity_light && !(faces && std::ranges::any_of(places, stands));
    const auto summed = [&](const packed_float4& sum, const material_place& place) {
        const auto amount = share * weight(place);
        const auto added = [&] {
            const auto answer = brought(place, held.quantity, held.season);
            return sum_of(sum, weighed(answer, material_setting_weights(held.quantity, answer)), amount);
        };
        return amount > 0.0F ? added() : sum;
    };
    const auto answered = [&](const packed_float4& mean) { return pours ? opened(mean) : material_setting_mean(held.quantity, mean); };
    *value = even ? answered(std::ranges::fold_left(places, ended, summed)) : packed_float4{};
    return even ? 1U : 0U;
}
