#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h>

#if __has_include(<ptrcheck.h>)
#include <ptrcheck.h>
#endif

#ifdef __cplusplus
#include <cmath> // IWYU pragma: export
#elif __STDC_HOSTED__ && __has_include(<math.h>)
#include <math.h> // IWYU pragma: export
#else
#include <float.h> // IWYU pragma: export
#endif
#endif

// --- [VALUES] --------------------------------------------------------------------------

#if !defined(__METAL_VERSION__) && __has_include(<ptrcheck.h>)
#define COUNTED_BY(count) __counted_by(count)
#define SIZED_BY(size) __sized_by(size)
#else
#define COUNTED_BY(count)
#define SIZED_BY(size)
#endif

#ifdef __METAL_VERSION__
#define DESCRIBED(meaning, ...)
#define EQUATABLE
#define MEMBER(record, name)
#define PROPERTY(record, name)
#define PARAMETER_CONSTANT constant
#define METAL_INLINE [[gnu::always_inline]] static inline
#define PARAMETER_HALF half
#else
#define DESCRIBED(meaning, ...) [[clang::annotate(meaning, __VA_ARGS__)]]
#define EQUATABLE __attribute__((swift_attr("conforms_to:Swift.Equatable")))
#define MEMBER(record, name) __attribute__((swift_name(#record "." #name)))
#define PROPERTY(record, name) __attribute__((swift_name("getter:" #record "." #name "(self:)")))
#define REFERENCE __attribute__((swift_attr("import_reference"), swift_attr("retain:immortal"), swift_attr("release:immortal"), swift_attr("unsafe")))
#define SENDABLE __attribute__((swift_attr("@Sendable")))
#define PARAMETER_CONSTANT static const
#define METAL_INLINE static inline
#define PARAMETER_HALF _Float16
#endif

#if defined(__cplusplus) || defined(__METAL_VERSION__)
#define STATIC_CAST(type, value) static_cast<type>(value)
#else
#define STATIC_CAST(type, value) ((type)(value))
#endif

#define PRESET(record, look) \
    PARAMETER_CONSTANT MEMBER(record, look) \
    record record##_##look
#define PRESETS(record, look) PRESET(record, look)[]

#define ANNOTATED(name, ...) DESCRIBED("", name, __VA_ARGS__)
#define PARAMETER(unit, least, most, meaning) DESCRIBED(meaning, "parameter", unit, least, most, meaning)
#define USUAL(least, most) ANNOTATED("usual", least, most)
#define FOLLOWS(unit, least, most) ANNOTATED("follows", unit, least, most)
#define COLOR(meaning) DESCRIBED(meaning, "color", parameter_unit_one, 0.0F, 1.0F, meaning)
#define REFLECTANCE(meaning) DESCRIBED(meaning, "color", parameter_unit_one, 0.0F, 1.1F, meaning)
#define TINT(meaning) DESCRIBED(meaning, "color", parameter_unit_one, 0.0F, 16.0F, meaning)
#define MEANING(text) DESCRIBED(text, "meaning", text)
#define SOURCE(text) ANNOTATED("source", text)
#define TITLED(text) ANNOTATED("title", text)
#define LOOK(name) ANNOTATED("look", #name)
#define LANES(...) ANNOTATED("lanes", __VA_ARGS__)
#define SUBJECT(subject) ANNOTATED("subject", parameter_subject_##subject)
#define PER_PIECE ANNOTATED("per_piece", 1)
#define PER_SURFACE ANNOTATED("per_surface", 1)
#define OWN_NAME ANNOTATED("own_name", 1)
#define COLOR_SPREAD ANNOTATED("color_spread", 1)
#define SHARE(meaning) DESCRIBED(meaning, "share", meaning)
#define SEED(meaning) DESCRIBED(meaning, "seed", meaning)
#define ENTRY(list, meaning) DESCRIBED(meaning, "entry", list, meaning)
#define FIELD(meaning) DESCRIBED(meaning, "field", meaning)
#define SURFACE(meaning) DESCRIBED(meaning, "surface", meaning)
#define WORD(meaning) DESCRIBED(meaning, "word", meaning)
#define COUNTS(list) ANNOTATED("counts", list)
#define ACTIVE_WHEN(tag, choice) ANNOTATED("when", #tag, choice)
#define UNUSED_WHEN_ZERO ANNOTATED("unused", 1)
#define RECORD(type) ANNOTATED("record", #type)
#define STATED_BY(record, member) ANNOTATED("stated_by", #record, #member)
#define SUPPLIED(meaning) DESCRIBED(meaning, "supplied", meaning)
#define SLOT(kind) ANNOTATED("slot", #kind)

#define PARAMETER_SCALARS(APPLY) \
    APPLY(float32, float) \
    APPLY(uint32, uint32_t) \
    APPLY(int32, int32_t) \
    APPLY(uint16, uint16_t) \
    APPLY(uint8, uint8_t) \
    APPLY(float16, PARAMETER_HALF)

// --- [TYPES] ---------------------------------------------------------------------------

#define PARAMETER_SPELLED(type) #type
#define PARAMETER_SCALAR(name, type) parameter_scalar_##name ANNOTATED("scalar", PARAMETER_SPELLED(type)),
#define PARAMETER_SIZE(name, type) parameter_size_##name = sizeof(type),

typedef enum __attribute__((enum_extensibility(closed))) parameter_scalar : uint32_t { PARAMETER_SCALARS(PARAMETER_SCALAR) } parameter_scalar;

enum : uint32_t { PARAMETER_SCALARS(PARAMETER_SIZE) };

#undef PARAMETER_SPELLED
#undef PARAMETER_SCALAR
#undef PARAMETER_SIZE

typedef enum __attribute__((enum_extensibility(closed))) parameter_subject : uint32_t {
    parameter_subject_form MEANING("Size and shape of the thing itself"),
    parameter_subject_pattern MEANING("How pieces, threads or marks are laid out"),
    parameter_subject_joints MEANING("What stands between the pieces"),
    parameter_subject_variation MEANING("How one piece differs from the next"),
    parameter_subject_color MEANING("Color, pigment, dye and ink"),
    parameter_subject_tone MEANING("Exposure, contrast and how light turns to dark"),
    parameter_subject_relief MEANING("Height, depth and texture under the hand"),
    parameter_subject_light MEANING("Shine, clearness, scattering and given light"),
    parameter_subject_age MEANING("Wear, weather, damage and years"),
    parameter_subject_motion MEANING("Speed, travel and change in time"),
    parameter_subject_quality MEANING("Steps and samples, which change the cost and leave the look")
} parameter_subject;

#define UCUM(code) ANNOTATED("ucum", code)

typedef enum __attribute__((enum_extensibility(closed))) parameter_unit : uint32_t {
    parameter_unit_one UCUM("1"),
    parameter_unit_meter UCUM("m"),
    parameter_unit_micrometer UCUM("um"),
    parameter_unit_per_meter UCUM("m-1"),
    parameter_unit_per_square_meter UCUM("m-2"),
    parameter_unit_radian UCUM("rad"),
    parameter_unit_second UCUM("s"),
    parameter_unit_year UCUM("a"),
    parameter_unit_hertz UCUM("Hz"),
    parameter_unit_per_second UCUM("s-1"),
    parameter_unit_meter_per_second UCUM("m.s-1"),
    parameter_unit_millimeter_per_hour UCUM("mm.h-1"),
    parameter_unit_meter_per_second_squared UCUM("m.s-2"),
    parameter_unit_square_meter_per_second UCUM("m2.s-1"),
    parameter_unit_radian_per_second UCUM("rad.s-1"),
    parameter_unit_kilogram_per_meter UCUM("kg.m-1"),
    parameter_unit_kilogram_per_square_meter UCUM("kg.m-2"),
    parameter_unit_kilogram_per_cubic_meter UCUM("kg.m-3"),
    parameter_unit_kilogram_per_cubic_meter_second UCUM("kg.m-3.s-1"),
    parameter_unit_kilogram_per_meter_to_the_fourth UCUM("kg.m-4"),
    parameter_unit_square_meter_per_kilogram UCUM("m2.kg-1"),
    parameter_unit_milligram_per_square_meter_day UCUM("mg.m-2.d-1"),
    parameter_unit_newton_per_meter UCUM("N.m-1"),
    parameter_unit_newton_per_cubic_meter UCUM("N.m-3"),
    parameter_unit_pascal UCUM("Pa"),
    parameter_unit_pascal_second UCUM("Pa.s"),
    parameter_unit_kelvin UCUM("K"),
    parameter_unit_kelvin_difference UCUM("K{difference}") MEANING("Warmer or colder by so much, apart from any temperature"),
    parameter_unit_per_kelvin UCUM("K-1"),
    parameter_unit_joule UCUM("J"),
    parameter_unit_joule_per_square_meter UCUM("J.m-2"),
    parameter_unit_joule_per_kilogram UCUM("J.kg-1"),
    parameter_unit_joule_per_kilogram_kelvin UCUM("J.kg-1.K-1"),
    parameter_unit_watt_per_square_meter UCUM("W.m-2"),
    parameter_unit_watt_per_cubic_meter UCUM("W.m-3"),
    parameter_unit_watt_per_steradian UCUM("W.sr-1"),
    parameter_unit_watt_per_square_meter_steradian UCUM("W.m-2.sr-1"),
    parameter_unit_watt_per_cubic_meter_steradian UCUM("W.m-3.sr-1"),
    parameter_unit_candela_per_square_meter UCUM("cd.m-2"),
    parameter_unit_lux UCUM("lx"),
    parameter_unit_stop UCUM("{stop}") MEANING("Doublings of light"),
    parameter_unit_short_side UCUM("{short_side}") MEANING("Share of the whole picture's shorter side"),
    parameter_unit_drawing UCUM("{drawing}") MEANING("Length in the units of the page or the points supplied, until a host places them"),
    parameter_unit_pixel UCUM("{pixel}") MEANING("Pixels of the picture written")
} parameter_unit;

#undef UCUM

typedef struct parameter_step {
    uint32_t stride;
    uint32_t reserved[3];
} parameter_step;

static_assert(sizeof(parameter_step) == 16U && alignof(parameter_step) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

PROPERTY(parameter_scalar, size) static inline uint32_t parameter_scalar_size(const parameter_scalar scalar) {
#define PARAMETER_MATCH(name, type) scalar == parameter_scalar_##name ? parameter_size_##name:
    return PARAMETER_SCALARS(PARAMETER_MATCH) 0U;
#undef PARAMETER_MATCH
}

#ifdef __METAL_VERSION__

template <typename Parameters>
[[gnu::always_inline]] static inline auto parameters_of(const device uchar* const record) -> Parameters {
    return *reinterpret_cast<const device Parameters*>(record + sizeof(parameter_step));
}

template <typename T, typename Size, typename Missing, typename Found>
[[gnu::always_inline]] static inline auto load_record(const device void* const record, const Size size, const Missing& missing, const Found& found) {
    const auto copied = [record]() __attribute__((always_inline)) {
        T value{};
        __builtin_memcpy(&value, record, sizeof(T));
        return value;
    };
    return record != nullptr && size > 0 && size_t(size) >= sizeof(T) ? found(copied()) : missing();
}

static inline auto next_record(const device uchar* const record) -> const device uchar* { return record + reinterpret_cast<const device parameter_step*>(record)->stride; }

template <typename Parameters>
static inline auto step_after(const device void* const buffer, const uint count = 1U) -> const device uchar* {
    return static_cast<const device uchar*>(buffer) + (count * sizeof(Parameters) + sizeof(parameter_step) - 1U) / sizeof(parameter_step) * sizeof(parameter_step);
}

template <typename Parameters>
static inline auto step_after(const device Parameters& parameters) -> metal::enable_if_t<metal::is_class_v<Parameters>, const device uchar*> {
    return step_after<Parameters>(&parameters);
}

template <typename Parameters>
static inline auto payload_after(const device uchar* const record) -> const device uchar* {
    return step_after<Parameters>(record + sizeof(parameter_step));
}

#endif
