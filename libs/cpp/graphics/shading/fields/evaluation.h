#pragma once

#include "data/parameters/parameter.h"
#include "graphics/shading/primitives.h"

#if defined(__cplusplus) || defined(__METAL_VERSION__)
#include "graphics/shading/fields/pictures.h"

#include "control.h"
#include "field.h"
#endif

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/ornament.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/fields/shapes.h"

#include "noise.h"
#include "scatter.h"
#include "section.h"
#include "values.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

#define FIELD_KINDS(APPLY) \
    APPLY(value) \
    APPLY(time) \
    APPLY(ramp) \
    APPLY(combination) \
    APPLY(picture) \
    APPLY(touches) \
    APPLY(pressing) \
    APPLY(shape) \
    APPLY(stroke) \
    APPLY(noise) \
    APPLY(scatter) \
    APPLY(ornament)

#define FIELD_KIND(name) field_kind_##name RECORD(field_##name),
#define FIELD_TYPE_AFTER(name) , field_##name

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) field_kind : uint32_t {
    field_kind_none,
    FIELD_KINDS(FIELD_KIND) field_kind_added MEANING("Number of the first type a library adds after these")
} field_kind;

typedef struct field_follower {
    uint32_t knots MEANING("Points of its answer, 0 to pass the field through");
    uint32_t first MEANING("Bytes from this row to the first of them");
    uint32_t offset MEANING("Place of the control in its record");
    uint16_t place MEANING("Live place it reads, counted from 1, for a control of a field's own record");
    uint8_t lanes;
    uint8_t reach MEANING("Its field_reach, for a caller that reads some controls once a piece or at each element");
    uint8_t lane MEANING("The field_lane to read");
    uint8_t scalar MEANING("The parameter_scalar to write");
    uint16_t blend;
    uint32_t mask MEANING("Allowed bits of the combined choice, 0 for an ordinary number");
    float least;
    float most;
#ifdef __METAL_VERSION__
    auto control(uint start = 0U) const device -> field_control;
#endif
} field_follower;

static_assert(sizeof(field_follower) == 32U && alignof(field_follower) == 4U && __builtin_offsetof(field_follower, lane) == 16U && __builtin_offsetof(field_follower, mask) == 20U);

#if defined(__cplusplus) || defined(__METAL_VERSION__)

static inline bool field_step_fits(const field_step step, const uint32_t remaining) {
    const uint32_t controls = step.own + step.followers;
    return step.type != 0U && step.place <= field_places && step.own <= field_controls_limit && step.followers <= field_controls_limit && step.stride <= remaining
           && step.stride % field_alignment == 0U && step.stride > sizeof(field_step) + controls * sizeof(field_follower);
}

static inline bool field_follower_fits(const field_follower row, const uint32_t remaining) {
    return row.place <= field_places && row.lanes > 0U && row.lanes <= 4U && parameter_scalar_size(STATIC_CAST(parameter_scalar, row.scalar)) > 0U
           && (row.knots == 0U || (row.first % alignof(field_knot) == 0U && row.first <= remaining && row.knots <= (remaining - row.first) / sizeof(field_knot)));
}

template <typename ReadStep, typename ReadFollower>
static inline bool field_chain_fits(const field_chain_header header, const ReadStep step_at, const ReadFollower follower_at) {
    const bool mask = header.form == field_chain_form_mask;
    uint32_t offset = sizeof(header);
    for (uint32_t index = 0U; index < header.steps && index < field_steps_limit; ++index) {
        if (offset > header.bytes || sizeof(field_step) > header.bytes - offset) {
            return false;
        }
        const field_step step = step_at(offset);
        const uint32_t rows = step.own + step.followers;
        const bool picture = step.type == field_kind_picture && step.own == 0U && step.stride >= sizeof(step) + rows * sizeof(field_follower) + sizeof(field_picture);
        if (!field_step_fits(step, header.bytes - offset) || (mask && !picture)) {
            return false;
        }
        for (uint32_t row = 0U; row < rows; ++row) {
            const uint32_t start = sizeof(step) + row * sizeof(field_follower);
            if (!field_follower_fits(follower_at(offset + start), step.stride - start)) {
                return false;
            }
        }
        offset += step.stride;
    }
    return header.steps <= field_steps_limit && (!mask || header.steps == 1U) && offset == header.bytes;
}

#endif

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

constant uint fields_form [[function_constant(field_form_constant)]];
constant uint fields_kinds [[function_constant(field_kinds_constant)]];
constant uint fields_noise [[function_constant(field_noise_constant)]];

// --- [TYPES] ---------------------------------------------------------------------------

template <typename... Type>
struct Field_types {
    uint form MEANING("The field_chain_form a kernel is built for, or any") = field_chain_form_any;
};

struct Field_textures {
    const device Texture_picture* pictures;
    float2 size;
    float2 corner MEANING("Place of the first corner of the whole its fields are laid on") = 0.0F;
    float2 along MEANING("Way the width of that whole runs") = float2(1.0F, 0.0F);

    static auto behind(const device void* const chain, const float2 extent, const float2 corner = 0.0F, const float2 along = float2(1.0F, 0.0F)) -> Field_textures {
        const auto table = [&] { return reinterpret_cast<const device Texture_picture*>(static_cast<const device uchar*>(chain) + static_cast<const device field_chain_header*>(chain)->bytes); };
        return {chain != nullptr ? table() : nullptr, extent, corner, along};
    }

    auto extent() const -> float2 { return size; }

    auto sides() const -> metal::float2x2 { return metal::float2x2(size.x * along, size.y * float2(-along.y, along.x)); }

    MEANING("The middle of that whole, by steps as wide as its sides") [[gnu::always_inline]] auto whole(const Field_site at) const -> Field_site {
        const metal::float2x2 step = sides();
        return with<&Field_site::point, &Field_site::dx, &Field_site::dy>(at, float3(corner + 0.5F * (step[0] + step[1]), 0.0F), float3(step[0], 0.0F), float3(step[1], 0.0F));
    }

    template <typename Texture>
    auto bound(const uint slot) const -> Texture {
        struct Entry {
            Texture texture;
        };

        const auto found = [&]() -> Texture { return reinterpret_cast<const device Entry*>(pictures)[slot - 1U].texture; };
        return slot != 0U && pictures != nullptr ? found() : Texture{};
    }

    auto picture(const uint slot) const -> Texture_picture { return {bound<metal::texture2d<float>>(slot)}; }

    [[gnu::always_inline]] auto placed(const Field_site at, const field_basis basis) const -> Field_site {
        const float2 whole = metal::max(size, FLT_MIN);
        const auto shown = [&](const float2 origin, const float3 share) __attribute__((always_inline)) {
            const Surface_location from = with<&Field_site::point>(at, at.point - float3(origin, 0.0F)).location();
            const auto straight = [&] { return metal::float3x3(float3(along.x, -along.y, 0.0F), float3(along.y, along.x, 0.0F), float3(0.0F, 0.0F, 1.0F)) * from; };
            return Field_site((along.y != 0.0F || along.x < 0.0F ? straight() : from) * share, at.time, at.shutter);
        };
        switch (basis) {
        case field_basis_site:
        case field_basis_stock:
        case field_basis_piece:
            return at;
        case field_basis_frame:
            return shown(corner, float3(1.0F / whole, 1.0F));
        case field_basis_side:
            return shown(corner + 0.5F * (sides()[0] + sides()[1]), float3(1.0F / metal::min(whole.x, whole.y)));
        }
    }
};

static inline auto textures_of(const thread Field_textures& host) -> Field_textures { return host; }

template <typename Host>
static inline auto textures_of(const thread Host& host) -> Field_textures {
    return host.textures;
}

template <typename Host>
struct Sited_host {
    Host host;
    Field_site at;
};

template <typename Host>
struct Field_reading {
    const thread metal::array<Field_sample, field_places + 1>& held;
    const device uchar* record;
    const thread Host& host;
    uint pictures;

    auto step() const -> const device field_step& { return *reinterpret_cast<const device field_step*>(record); }

    auto followers() const -> const device field_follower* { return reinterpret_cast<const device field_follower*>(record + sizeof(field_step)); }

    // --- [RESULTS]

    auto linked() const -> bool { return step().linked != 0U; }

    auto before(const uint place) const -> Field_sample { return place - 1U < field_places ? held[place - 1U] : Field_sample(); }

    [[gnu::always_inline]] auto timed(const Field_site at, const uint clock) const -> Field_site {
        const float4 now = clock - 1U < field_places ? held[clock - 1U].value : float4(at.time, 0.0F, at.shutter, 0.0F);
        return with<&Field_site::time, &Field_site::shutter>(at, now.x, now.z);
    }

    // --- [INPUTS]

    template <typename Rows>
    auto rows(const Rows listed) const -> decltype(listed.first) {
        return listed.first != nullptr ? listed.first : reinterpret_cast<decltype(listed.first)>(record + listed.offset);
    }

    auto picture(const field_picture_slot bound, const float layer) const {
        const bool layered = bound.form == field_picture_form_layers;
        const uint slot = bound.slot <= pictures ? bound.slot : 0U;
        const auto stack = textures_of(host).template bound<metal::texture2d_array<float>>(layered ? slot : 0U);
        const uint count = metal::is_null_texture(stack) ? 0U : stack.get_array_size();
        return Bound_picture<decltype(host.picture(slot))>{host.picture(slot), stack, uint(metal::clamp(layer, 0.0F, float(metal::subsat(count, 1U)))), layered};
    }

    auto volume(const uint slot) const -> shading_texture_volume { return textures_of(host).template bound<shading_texture_volume>(slot <= pictures ? slot : 0U); }

    auto extent() const -> float2 { return host.extent(); }

    [[gnu::always_inline]] auto placed(const Field_site& at, const field_basis basis) const -> Field_site { return host.placed(at, basis); }

    [[gnu::always_inline]] auto surface(const uint number) const { return host.surface(number); }

    template <typename Map, typename... Of>
    auto measured(const Map map, const Of... of) const -> Field_sample {
        return host.measured(map, of...);
    }

    // --- [EVALUATION]

    [[gnu::noinline]] auto apply(const device field_follower& row, thread uchar* const bytes) const -> void {
        const field_control control = row.control();
        const Field_sample followed = before(row.place);
        control.store(control(control.reach == field_reach_texel ? followed : Field_sample(followed.value)), bytes);
    }

    template <typename Type>
    [[gnu::noinline]] auto sampled(const Field_site& at) const -> Field_sample {
        const device field_follower* const own = followers();
        const uint count = step().own;
        const uint offset = uint(sizeof(field_step)) + (count + step().followers) * uint(sizeof(field_follower));
        const auto found = [&] {
            Type taken = *reinterpret_cast<const device Type*>(record + offset);
            each(Steps<field_controls_limit>(count), [&](const uint index) {
                const device field_follower& row = own[index];
                const uint width = row.lanes * parameter_scalar_size(parameter_scalar(row.scalar));
                row.offset < sizeof(Type) && width <= sizeof(Type) - row.offset ? apply(row, reinterpret_cast<thread uchar*>(&taken)) : void();
            });
            if constexpr (metal::is_same_v<Type, field_noise>) {
                return taken(at, *this, is_function_constant_defined(fields_noise) ? fields_noise : ~0U);
            } else {
                return taken(at, *this);
            }
        };
        return offset <= step().stride && sizeof(Type) <= step().stride - offset ? found() : Field_sample();
    }

    template <uint Number, typename First, typename... Rest>
    [[gnu::always_inline]] auto chosen_from(const Field_site& at, const uint kinds) const -> Field_sample {
        const bool used = (field_kind_bit(Number) & ~kinds) == 0U;
        if constexpr (sizeof...(Rest) == 0U) {
            return used && step().type == Number ? sampled<First>(at) : Field_sample();
        } else {
            return used && step().type == Number ? sampled<First>(at) : chosen_from<Number + 1U, Rest...>(at, kinds);
        }
    }
};

struct Field_answer {
    float4 level;
    uint offset;
    uint16_t lanes;
    parameter_scalar scalar;
};

template <uint Most>
struct Field_answers {
    metal::array<Field_answer, Most> rows = {};
    uint count = 0U;

    template <typename Record>
    [[gnu::always_inline]] auto stated(const Record plain, const uint place = 0U) const -> Record {
        Record driven = plain;
        each(Steps<Most>(count), [&](const uint index) {
            const Field_answer row = rows[index];
            const uint at = row.offset - place;
            const auto stored = [&] { field_control{.lanes = row.lanes, .offset = at, .scalar = row.scalar}.store(row.level, reinterpret_cast<thread uchar*>(&driven)); };
            at < sizeof(Record) && row.lanes* parameter_scalar_size(row.scalar) <= sizeof(Record) - at ? stored() : void();
        });
        return driven;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CONTROLS]

inline auto field_follower::control(const uint start) const device -> field_control {
    const device field_knot* const points = reinterpret_cast<const device field_knot*>(reinterpret_cast<const device uchar*>(this) + first);
    return {
        .response = {.knots = {.first = points, .count = knots}, .blend = field_blend(blend)},
        .lane = field_lane(lane),
        .reach = field_reach(reach),
        .lanes = lanes,
        .offset = offset - start,
        .mask = mask,
        .scalar = parameter_scalar(scalar),
        .least = least,
        .most = most
    };
}

// --- [CHAINS]

static inline auto shared_fields(const uint form = field_chain_form_any) -> Field_types<void FIELD_KINDS(FIELD_TYPE_AFTER)> { return {form}; }

MEANING("Where a field read once is read, and by whom. A host with pieces states its own") template <typename Host>
[[gnu::always_inline]] static inline auto sited_once(const thread Host& host, const Field_site at, const field_reach) -> Sited_host<Host> {
    return {host, textures_of(host).whole(at)};
}

template <typename State, typename Host, typename Take, typename... Type>
[[gnu::always_inline]] static inline auto fields_read(const device void* const chain, const Field_types<void, Type...> types, const Field_site at, const Host host, const State start, const Take take)
    -> State {
    const uint steps = types.form != field_chain_form_none && chain != nullptr ? static_cast<const device field_chain_header*>(chain)->steps : 0U;
    const auto sampled = [&]() __attribute__((always_inline)) {
        metal::array<Field_sample, field_places + 1> held{};
        const device uchar* const first = static_cast<const device uchar*>(chain);
        const uint kinds = is_function_constant_defined(fields_kinds) ? fields_kinds : ~0U;
        return fold_chain<field_steps_limit>(first + sizeof(field_chain_header), steps, start, [&](const device uchar* const record, const State state) __attribute__((always_inline)) {
            const field_reach reach = field_reach(reinterpret_cast<const device field_step*>(record)->reach);
            const Sited_host<Host> own = reach != field_reach_texel ? sited_once(host, at, reach) : Sited_host<Host>{host, at};
            const Field_reading<Host> read{held, record, own.host, static_cast<const device field_chain_header*>(chain)->pictures};
            const Field_sample found = read.template chosen_from<1U, Type...>(own.at, kinds);
            const State next = take(state, read, found);
            read.step().place <= field_places ? void(held[read.step().place] = found) : void();
            return next;
        });
    };
    return steps > 0U ? sampled() : start;
}

template <typename Record, typename Host, typename... Type>
[[gnu::always_inline]] static inline auto fields_followed(const device void* const chain,
    const Field_types<void, Type...> types,
    const Field_site at,
    const Host host,
    const Record plain,
    const field_reach reach = field_reach_texel,
    const uint first = 0U) -> Record {
    Record driven = plain;
    thread uchar* const bytes = reinterpret_cast<thread uchar*>(&driven);
    const auto followed = [&](const device field_follower* const following, const uint count, const auto answer) __attribute__((always_inline)) {
        each(Steps<field_controls_limit>(count), [&](const uint index) {
            const device field_follower& row = following[index];
            const auto stored = [&] {
                const field_control control = row.control(first);
                control.store(answer(control), bytes);
            };
            const uint offset = row.offset - first;
            field_reach(row.reach) == reach&& offset < sizeof(Record) && row.lanes* parameter_scalar_size(parameter_scalar(row.scalar)) <= sizeof(Record) - offset ? stored() : void();
        });
    };
    const device field_chain_header* const head = static_cast<const device field_chain_header*>(chain);
    const auto walked = [&]() {
        fields_read(chain, types, at, host, 0U, [&](const uint count, const auto read, const Field_sample found) __attribute__((always_inline)) {
            followed(read.followers() + read.step().own, read.step().followers, [&](const field_control& control) { return control(found); });
            return count + 1U;
        });
    };
    const auto masked = [&]() {
        const device field_step* const step = reinterpret_cast<const device field_step*>(head + 1);
        const device field_follower* const following = reinterpret_cast<const device field_follower*>(step + 1);
        const field_picture mask = *reinterpret_cast<const device field_picture*>(following + step->followers);
        const float4 level = mask.picture.slot <= head->pictures ? mask.level(at, host) : float4(0.0F);
        followed(following, step->followers, [&](const field_control& control) {
            const float4 value = Field_sample(level).routed(control.lane).value;
            const auto knots = control.response.knots;
            const auto straight = [&] {
                const field_knot from = knots.first[0U];
                const field_knot to = knots.first[knots.count - 1U];
                return metal::mix(float4(from.value), float4(to.value), metal::saturate(safe_div(value - from.at, float4(to.at - from.at))));
            };
            return control.bounded(knots.count == 0U ? value : straight());
        });
    };
    const uint form = types.form == field_chain_form_any && head != nullptr ? uint(head->form) : types.form;
    head != nullptr&& form == field_chain_form_mask ? masked() : walked();
    return driven;
}

template <uint Most, typename Host, typename... Type>
[[gnu::always_inline]] static inline auto fields_answered(
    const device void* const chain, const Field_types<void, Type...> types, const Field_site at, const Host host, const uint first = 0U, const uint size = ~0U) -> Field_answers<Most> {
    return fields_read(chain, types, at, host, Field_answers<Most>{}, [&](const Field_answers<Most> held, const auto read, const Field_sample found) __attribute__((always_inline)) {
        const device field_follower* const following = read.followers() + read.step().own;
        const auto collect = [&](const uint index, Field_answers<Most> taken) __attribute__((always_inline)) {
            const device field_follower& row = following[index];
            const auto kept = [&] {
                const field_control control = row.control(first);
                taken.rows[taken.count] = {control(found), control.offset, control.lanes, control.scalar};
                taken.count += 1U;
            };
            row.offset >= first&& row.offset - first < size&& field_reach(row.reach) == field_reach_texel ? kept() : void();
            return taken;
        };
        return fold(Steps<field_controls_limit>(uint(read.step().followers)), held, collect, [](const Field_answers<Most>& taken) { return taken.count < Most; });
    });
}

template <uint Count, typename Host, typename... Type>
[[gnu::always_inline]] static inline auto fields_sampled(const device void* const chain, const Field_types<void, Type...> types, const Field_site at, const Host host)
    -> metal::array<Field_sample, Count> {
    return fields_read(
        chain, types, at, host, metal::array<Field_sample, Count>{}, [](metal::array<Field_sample, Count> found, const auto read, const Field_sample next) __attribute__((always_inline)) {
            const uint index = read.step().result - 1U;
            index < Count ? void(found[index] = next) : void();
            return found;
        });
}

// --- [ELEMENTS]

template <typename Types, typename Host>
struct Scatter_fields {
    const device void* chain;
    Types types;
    Host host;
    Field_site middle MEANING("Origin of the scatter, with the steps of a pixel");
    metal::float2x3 axes MEANING("Way one length of the scatter goes in the place its fields are laid in");
    uint first MEANING("Where the scatter lies in the record its controls were lowered for") = 0U;

    [[gnu::always_inline]] auto at(const float2 place) const -> Field_site { return with<&Field_site::point>(middle, middle.point + axes * place); }

    auto operator()(const shading_scatter_settings& scatter, const float2 place) const -> Scatter_numbers {
        static_assert(__builtin_offsetof(shading_scatter_settings, attractor) == 3U * sizeof(float));
        const float4 plain(scatter.density, scatter.size, scatter.gain, scatter.attractor);
        const float4 found = fields_followed(chain, types, at(place), host, plain, field_reach_element, first);
        const float3 most = metal::min(found.xyz, plain.xyz);
        return {most.x, most.y, most.z, found.w};
    }

    auto operator()(const shading_texture_table stream, const float2 place) const -> float2 {
        return bilinear(stream, metal::saturate(host.placed(at(place), field_basis_frame).point.xy) * float2(texture_extent(stream))).xy;
    }
};

template <typename Types, typename Host>
Scatter_fields(const device void*, Types, Host, Field_site, metal::float2x3, uint) -> Scatter_fields<Types, Host>;

#endif
