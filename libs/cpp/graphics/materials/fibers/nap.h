#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#include "strands.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_tuft_strands = 1024, material_tuft_window = 32, material_tuft_visits = 4096, material_tuft_layers = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) material_whorl {
    packed_float2 center PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Its middle from the origin, on an animal along the body and across it from the spine");
    float reach PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance from its middle over which it turns the fibers") USUAL(0.01F, 0.1F);
    float winding PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Angle the fibers leave its middle at, 0 straight out, 1.57 around it and 3.14 straight in");
} material_whorl;

ROWS(material_whorl);

typedef struct SUBJECT(pattern) material_swaths {
    float width PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Width of the bands a cleaner, a brush, shears or a hand laid the fibers in, 0 for none") USUAL(0.02F, 0.4F);
    float lean PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Slope each band adds along its run, turned about in the next") USUAL(0.1F, 1.0F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the bands run in");
#ifdef __METAL_VERSION__
    auto active() const -> bool { return width * lean > 0.0F; }

    auto laid(const float2 point, const float pixel) const -> struct Nap_lie;
#endif
} material_swaths;

typedef struct SUBJECT(pattern) material_nap_parting {
    material_guide line PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Distance from the lines a fold, a comb or a seam parts the fibers along. None where it follows no field");
    float reach PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance from a line over which they turn back into the lie around it, about their own length where a fold pressed them")
        USUAL(0.0005F, 0.05F);
    float lean PARAMETER(parameter_unit_radian, 0.0F, 1.5F, "Angle from upright they lean away from it at, to both sides") USUAL(0.5F, 1.4F);
#ifdef __METAL_VERSION__
    auto active() const -> bool { return line.stated() && reach > 0.0F; }
#endif
} material_nap_parting;

typedef struct ROLE(finish, 0.1F) SUBJECT(relief) material_nap {
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the fibers lean toward, on an animal from the way to its tail");
    float lean PARAMETER(parameter_unit_radian, 0.0F, 1.5F, "Angle of the fibers from upright") USUAL(0.1F, 1.4F);
    material_guide turn PARAMETER(
        parameter_unit_radian, -6.2832F, 6.2832F, "Turn out of that direction a hand or a comb gave the fibers, half a turn where they were stroked against their lie. None where it follows no field");
    float flow PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of a place the fibers run alike in") USUAL(0.03F, 0.5F);
    float sway PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Standard deviation of their direction between such places") USUAL(0.0F, 0.6F);
    float turning PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Largest turn of one tuft or lock away from the lie around it") USUAL(0.0F, 0.6F);
    float disorder PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of one tuft's lean, as a slope") USUAL(0.05F, 0.6F);
    float strokes PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Lean that hands and feet left over the surface, as a slope") USUAL(0.0F, 0.8F);
    float stroke_length PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length of one stroke") USUAL(0.02F, 0.4F);
    float stroke_width PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Width of one stroke") USUAL(0.01F, 0.1F);
    material_swaths swaths;
    material_nap_parting parting;
    material_whorl_rows whorls MEANING("Places the fibers turn about, as at the crown, the shoulder and the flank of an animal");
    float length PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length of the raised fibers") USUAL(0.0002F, 0.1F);
    float clump PARAMETER(parameter_unit_meter, 0.00001F, 0.1F, "Width of a tuft of fibers that lean together") USUAL(0.0001F, 0.003F);
    float hollow PARAMETER(parameter_unit_one,
        0.0F,
        1.0F,
        "Share of the light they meet that fibers keep from the foot of the nap, from whichever side it comes, 1 where dark or coarse and less where fine and pale ones pass it on") USUAL(0.2F, 1.0F);
    float cover PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the surface under raised fibers");
    uint32_t seed SEED("Draw of the strokes and tufts");
#ifdef __METAL_VERSION__
    static constexpr constant float flattest = 1.45F;

    MEANING("Fit a pair of bands to the tile in the coordinates of the body") [[gnu::always_inline]] auto closing(const metal::float2x2 sides, const float stretch) const -> material_nap {
        return by_reference([&]() __attribute__((always_inline)) -> material_nap {
            const auto fitted = [&]() -> material_swaths {
                const float2 across = bearing(swaths.direction + M_PI_2_F);
                const metal::float2x2 axes = tile_axes(sides);
                const float2 normal = across * axes;
                const Pattern_period period{float2(metal::length(sides[0]), metal::length(sides[1])), stretch};
                const Repeating_lattice tile = repeating(metal::float2x2(float2(2.0F * swaths.width / metal::length(normal), 0.0F), float2(0.0F)), period, metal::precise::atan2(normal.y, normal.x));
                const float2 wave = metal::transpose(tile.stated)[0] * inverted(axes) * metal::length(normal);
                return with<&material_swaths::width, &material_swaths::direction>(swaths, swaths.width / metal::length(wave), metal::precise::atan2(wave.y, wave.x) - M_PI_2_F);
            };
            return with<&material_nap::swaths>(*this, swaths.active() && (metal::any(sides[0] != 0.0F) || metal::any(sides[1] != 0.0F)) ? fitted() : swaths);
        });
    }

    [[gnu::always_inline]] auto closing(const Pattern_period period) const -> material_nap {
        return closing(metal::float2x2(float2(period.length.x, 0.0F), float2(0.0F, period.length.y)), period.stretch);
    }

    [[gnu::always_inline]] auto wetted(const float wet) const -> material_nap {
        constexpr float sodden = 1.4F;
        return with<&material_nap::lean>(*this, metal::mix(lean, metal::max(lean, sodden), wet));
    }

    MEANING("Share of the open sky a fiber loses to those it lies under, by how many a level ray crosses above it") auto lost(const float crossed) const -> float {
        constexpr float bend = 0.79666F;
        constexpr float middle = 0.92402F;
        const float depth = metal::max(crossed, 0.0F);
        const float sky = metal::fma(bend, depth, 1.0F) / (1.0F + depth * (bend + M_PI_2_F + depth * (middle + 0.5F * bend * depth)));
        return hollow * (1.0F - sky);
    }

    MEANING("The drawn line or the fold of the sheet the fibers part along, whichever lies nearer") [[gnu::always_inline]] auto parted(const struct Nap_ground& ground) const -> Surface_fold;

    [[gnu::always_inline]] auto lying(const struct Nap_ground& ground) const -> struct Nap_lie;

    [[gnu::always_inline]] auto raised(const Surface_state held, const struct Nap_tuft tuft) const -> Surface_state;

    [[gnu::always_inline]] auto tufted(const struct Nap_ground& ground) const -> struct Nap_tuft;

    [[gnu::always_inline]] auto rooted(const struct Nap_ground& ground, const uint4 key, const float grown, const float looped) const -> struct Tuft_growth;

    [[gnu::always_inline]] auto averaged(const struct Nap_lie lie, const float told, const float grown, const float looped) const -> struct Tuft_growth;

    template <typename Lying>
    [[gnu::always_inline]] auto farthest(const struct Nap_lie lie, const struct Nap_ground& ground, const float grown, const float looped, const Lying lying_at) const -> struct Tuft_growth;
#endif
    STAGE
} material_nap;

typedef struct SUBJECT(form) material_tufts {
    simd_float2 pitch PARAMETER(parameter_unit_meter, 0.00002F, 0.1F, "Distance between tufts across and along the rows") USUAL(0.0004F, 0.02F);
    simd_float2 spread PARAMETER(
        parameter_unit_one, 0.0F, 4.0F, "Ground the strands of a tuft open over across and along the rows, in its share of it: bare between tufts below 1, crossing their neighbors above 1")
        USUAL(0.5F, 1.5F);
    float stagger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift of every second row, in tufts");
    float scatter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Farthest a tuft strays from its place, in tufts") USUAL(0.0F, 0.6F);
    uint32_t strands PARAMETER(parameter_unit_one, 1, material_tuft_strands, "Locks of fiber each end of a tuft opens into, 1 for a yarn that stays closed") USUAL(1, 200);
    float gathering PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far the strands of a tuft draw together at the foot, standing side by side at 0 and from one hole at 1");
    float bunched PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far the tips of a tuft draw together into points, as wet or dirty pile does") USUAL(0.0F, 0.6F);
    float disorder PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of one strand's lean about its tuft's, as a slope") USUAL(0.02F, 0.5F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the length of a tuft over the mean") USUAL(0.0F, 0.2F);
    float height_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the length of a strand over its tuft's") USUAL(0.02F, 0.3F);
    float level PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far shears brought the cut tips to one height, every strand ending at its own length at 0");
    float droop PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far a cut strand bends over at its tip, straight at 0 and lying at 1");
    float trodden PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its length a strand keeps where feet have pressed it down") USUAL(0.2F, 0.7F);
    float looped PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of closed loops among the cut tufts");
    float reach PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Distance between the feet of a loop, in tufts along the row. At 1 one yarn runs on from loop to loop") USUAL(0.3F, 1.5F);
    float turn PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Farthest a loop turns out of its row") USUAL(0.0F, 1.2F);
    uint32_t nested PARAMETER(parameter_unit_one, 0, 64, "Neighbors along a row that lie in each other and share one turn, each for itself below 2") USUAL(0, 8);
    float winding PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Most turns the legs of a loop wind about each other, as yarn that wants to untwist draws it into a closed drop") USUAL(0.0F, 5.0F);
    float unwound PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of those turns the loosest loop lacks, 0 for loops wound alike") USUAL(0.3F, 1.0F);
    float crimp PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Standard deviation of a strand's stray from its course, in its own widths") USUAL(0.0F, 2.0F);
    float crimp_length PARAMETER(parameter_unit_meter, 0.00001F, 0.1F, "Length of a strand between one bend and the next") USUAL(0.0003F, 0.01F);
    float bow PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Farthest a strand curls to one side between foot and tip, in its own widths") USUAL(0.0F, 2.0F);
    float splay PARAMETER(parameter_unit_one, -0.95F, 4.0F, "Width a cut strand gains toward its tip, below 0 for hair that runs to a point") USUAL(-0.8F, 1.0F);
    float curl PARAMETER(parameter_unit_one, 0.0F, 4.0F, "How far a cut tuft swings to either side as one, reached at its tip, in tufts, as the locks of a lamb do") USUAL(0.0F, 0.8F);
    float curls PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Turns it winds through from foot to tip") USUAL(0.5F, 5.0F);
    float compression PARAMETER(parameter_unit_one, 0.0F, 0.99F, "Thickness a strand loses to its width under feet and press") USUAL(0.0F, 0.6F);
#ifdef __METAL_VERSION__
    static constexpr constant float widest MEANING("Farthest two of them stray together") = 3.4641F;
    static constexpr constant float farthest MEANING("Farthest a strand strays from its course, in standard deviations") = 1.9568F;

    template <typename T>
    auto carried(const T slope, const T least, const float tall, const float upright) const -> T {
        return tall * slope * metal::mix(metal::rsqrt(1.0F + slope * slope + least * least), T(upright), level);
    }

    MEANING("As clippers leave them with that share of their length: level, without the tips that draw into points and droop") auto shorn(const float left) const -> material_tufts {
        const float kept = metal::min(left, 1.0F);
        const float uneven = metal::max(metal::length(float2(unevenness, height_spread)), 0x1p-6F);
        const float uncut = normal_survival(metal::clamp((1.0F - left) / uneven, -8.0F, 8.0F));
        return with<&material_tufts::bunched, &material_tufts::unevenness, &material_tufts::height_spread, &material_tufts::level, &material_tufts::droop>(
            *this, bunched * kept, unevenness * uncut, height_spread * uncut, metal::mix(1.0F, level, uncut), droop * kept / (1.0F + droop * (1.0F - kept)));
    }

    MEANING("Drawn into points, straightened and pressed flat by water that fills that share of the space between the strands") auto wetted(const float wet) const -> material_tufts {
        constexpr float clinging = 0.3F;
        constexpr float pressed = 0.6F;
        const float held = metal::mix(1.0F, clinging, wet);
        return with<&material_tufts::bunched, &material_tufts::disorder, &material_tufts::crimp, &material_tufts::compression>(
            *this, metal::mix(bunched, 1.0F, wet), disorder * held, crimp * held, metal::mix(compression, metal::max(compression, pressed), wet));
    }

    auto width(const float thickness) const -> float { return thickness * metal::rsqrt(float(strands) * (1.0F - compression)); }

    auto swing(const float2 ground) const -> float { return curl * metal::min(ground.x, ground.y); }

    auto wound(const float thickness, const float turns) const -> float { return 0.5F * thickness * metal::rsqrt(1.0F - compression) * metal::min(turns, 1.0F); }

    auto covering(const float2 share) const -> float {
        const float across = metal::min(share.x, 1.0F);
        const float shift = metal::min(stagger, 1.0F - stagger);
        const float both = metal::max(across - shift, 0.0F) + metal::max(across + shift - 1.0F, 0.0F);
        return both * metal::min(share.y, 1.0F) + (across - both) * metal::min(share.y, 2.0F);
    }

    auto crowding(const float thickness, const float2 ground) const -> float { return float(strands) * width(thickness) / (ground.x * ground.y * covering(metal::max(spread, 0x1p-4F))); }

    auto middle(const float2 place) const -> float2 { return place + float2(0.5F + stagger * (place.y - 2.0F * metal::floor(0.5F * place.y)), 0.5F); }

    auto rooted(float2 place, Lattice_repeat grid, uint seed) const -> struct Tuft;

    auto over(float2 point, Lattice_repeat grid, uint seed) const -> struct Tuft;

    [[gnu::always_inline]] auto around(float2 point, Lattice_repeat grid, struct Tuft_growth longest, struct Tuft_yarn yarn, float pixel, uint seed) const -> struct Tuft_search;

    [[gnu::always_inline]] auto canopy(float2 point, metal::float2x2 footprint, Lattice_repeat grid, struct Tuft_growth growth, Dual<2> standing, struct Tuft_yarn yarn) const -> struct Tuft_canopy;
#endif
} material_tufts;

#ifdef __METAL_VERSION__

struct Nap_lie {
    float2 lean MEANING("Slope the fibers lean by, toward their tips");
    metal::float2x2 change MEANING("Change of that slope over a meter to the right and down") = metal::float2x2(0.0F);

    auto upright() const -> Dual<2> {
        const float stand = metal::rsqrt(1.0F + metal::length_squared(lean));
        return {stand, -stand * stand * stand * (lean * change)};
    }

    auto leaning() const -> float2 { return lean * upright().value; }

    auto course(const metal::float2x2 axes) const -> Strand_heading {
        const float2 toward = lean * axes;
        const float2 normal(-lean.y, lean.x);
        const float2 turning = (normal * change) * axes * safe_div(1.0F, metal::length_squared(lean));
        return {metal::any(toward != 0.0F) ? metal::precise::atan2(toward.y, toward.x) : 0.0F, turning, true};
    }

    auto turned(const Dual<2> angle) const -> Nap_lie {
        const metal::float2x2 turn = rotation(angle.value);
        const float2 swung = turn * lean;
        return {swung, turn * change + Dual<2>::outer(float2(-swung.y, swung.x), angle.slope)};
    }

    auto about(const material_whorl whorl, const float2 place, const float width) const -> Nap_lie {
        const metal::float2x2 even(1.0F);
        const float steep = metal::length(lean);
        const float2 offset = place - float2(whorl.center);
        const float distance = metal::length(offset);
        const auto swirled = [&]() -> Nap_lie {
            const float2 out = safe_div(offset, float2(distance));
            const metal::float2x2 wound = rotation(whorl.winding) * steep;
            const float2 round = wound * out;
            const Dual<2> kept = smoothstep(0.5F * whorl.reach, whorl.reach, Dual<2>(distance, out));
            const float2 met = metal::mix(round, lean, kept.value);
            const float2 way = safe_normalize(met);
            const metal::float2x2 rate =
                wound * (even - Dual<2>::outer(out, out)) * ((1.0F - kept.value) / metal::max3(distance, width, FLT_MIN)) + change * kept.value + Dual<2>::outer(lean - round, kept.slope);
            return {way * steep, (even - Dual<2>::outer(way, way)) * rate * safe_div(steep, metal::length(met))};
        };
        return distance < whorl.reach ? swirled() : *this;
    }

    MEANING("Leaning away from a ridge or a line to both sides, and together over a valley") auto parted(const Surface_fold crease) const -> Nap_lie {
        const Dual<2> away = crease.away.field();
        const float2 aside = away.slope * (metal::tan(crease.tilt) * metal::copysign(1.0F, away.value));
        constexpr float slight = 0.1F;
        const float sharp = crease.tilt * crease.tilt / (crease.tilt * crease.tilt + slight * slight);
        const Dual<2> kept = 1.0F - exp(squared(away * (1.0F / crease.reach)) * -0.5F) * sharp;
        return {metal::mix(aside, lean, kept.value), change * kept.value + Dual<2>::outer(lean - aside, kept.slope)};
    }

    [[gnu::always_inline]] auto combed(const shading_surface_properties surface, const Surface_location at) const -> shading_surface_properties {
        return with<&shading_surface_properties::fuzz_lean>(surface, leaning() * raster_plane(at));
    }

    friend auto operator+(const Nap_lie a, const Nap_lie b) -> Nap_lie { return {a.lean + b.lean, a.change + b.change}; }
};

struct Nap_ground {
    Surface_location at;
    float2 place MEANING("Meters along and across what the fibers stand on, by which their lie is counted") = at.point.xy;
    metal::float2x2 sides MEANING("Sides of the tile the lie closes on, counted the same way, 0 for open ones") = at.tile();
    metal::float2x2 axes MEANING("Directions of those two ways in the plane of the surface") = metal::float2x2(1.0F);
    float turn MEANING("Radians the form of the body turns the lie by there") = 0.0F;
    Surface_fold fold MEANING("Nearest fold of the sheet, its distance changing over a meter to the right and down"){};

    MEANING("A place on a sheet, beside the one its state was formed at") [[gnu::always_inline]] static auto over(const Surface_state held, const Surface_location there) -> Nap_ground {
        const float2 rate = held.fold.away.field().pulled_back(inverted(metal::float2x2(held.stock.dx.xy, held.stock.dy.xy))).slope;
        const float away = held.fold.away.value + metal::dot(rate, there.point.xy - held.stock.point.xy);
        return {.at = there, .fold = with<&Surface_fold::away>(held.fold, Dual<2>(away, rate))};
    }

    auto followed(const material_guide guide) const -> Dual<2> { return guide(at).pulled_back(inverted(metal::float2x2(at.dx.xy, at.dy.xy)) * axes); }

    auto mapped(const Nap_lie lie) const -> Nap_lie {
        const float2 laid = axes * lie.lean;
        return {laid * safe_div(metal::length(lie.lean), metal::length(laid), 1.0F), axes * lie.change * metal::transpose(axes)};
    }
};

struct Nap_tuft {
    Nap_lie lie;
    Dual<2> rise;
};

struct Tuft_yarn {
    float thickness MEANING("Meters across the yarn of a tuft, round and unpressed");
    float looseness MEANING("Share of a strand's radius that is loose fiber");
    float finest MEANING("Meters across the finest fiber that frays the outline");
};

struct Tuft_growth {
    float2 lean MEANING("Slope the tuft leans by, toward its tips");
    float disorder MEANING("Standard deviation of one tuft's lean about it, 3 of which bound it");
    float length MEANING("Meters from foot to tip, or half the yarn of a loop");
    float looped MEANING("Chance that the tuft closes into a loop");
    float standing MEANING("Share of the strands that stand, the rest lying trodden");
    float cut MEANING("Meters along its strands at which shears or feet took their tips, each keeping its course") = INFINITY;
    uint draw MEANING("Draw by which many of them stray from their mean") = 0U;
};

struct Tuft {
    uint count = 0U;
    uint index;
    uint4 key;
    uint yarn MEANING("Name of the yarn, shared by the loops it runs through");
    float2 place;
    float2 center;
    float2 way MEANING("Direction a loop crosses from foot to foot");
    Tuft_growth growth;
    bool looped;
};

template <typename T>
struct Strand_course {
    T along MEANING("Meters of yarn from its start");
    T beyond MEANING("Meters past the tip or the foot the way the yarn runs, 0 beside the strand");
    T across MEANING("Meters to the side");
    T lift MEANING("Height of its middle line");
    T place MEANING("0 at the foot, 1 at the tip or the top of a loop");
    T held MEANING("How freely it moves there, 0 at the foot");
    T radius MEANING("Meters from the middle of the round, unpressed strand to its side");
    float2 heading MEANING("Direction the yarn runs in the plane");
    float2 lay MEANING("Cosine and sine of its climb that way");
    float reached MEANING("Meters from the tip toward the foot");
};

struct Tuft_strand {
    float2 crest MEANING("Tip of a cut strand, or top of a loop");
    metal::float2x2 runs MEANING("Way from there to the foot, and to the second foot of a loop");
    float2 heading;
    float stand;
    float length;
    float start;
    float rounding MEANING("How flat it lies at the tip, straight at 0");
    float bow;
    float swing MEANING("Meters its tuft swings to either side at the tip, or the legs of a loop stand off the line they wind about");
    float2 wound MEANING("Half turns it swings through from foot to tip, below 0 from tip to foot, and where they start");
    float stray;
    float wave;
    float radius;
    float splay;
    float flatness;
    float share MEANING("Cover it still has as the farther view lets it go");
    uint key;
    bool looped;

    auto planted(const Tuft tuft) const -> float2 { return looped ? tuft.center : crest - stand * tuft.growth.lean; }

    auto shortened(const float kept) const -> Tuft_strand {
        const float2 down = (1.0F - kept) * (looped ? 0.5F * (runs[0] + runs[1]) : runs[0]);
        return with<&Tuft_strand::crest, &Tuft_strand::runs, &Tuft_strand::stand, &Tuft_strand::length, &Tuft_strand::swing, &Tuft_strand::wound>(
            *this, crest + down, runs - metal::float2x2(down, down), stand * kept, length * kept, swing * kept, float2(wound.x * kept, wound.y));
    }

    template <typename T>
    [[gnu::always_inline]] auto course(const uint leg, const T x, const T y) const -> Strand_course<T> {
        return by_reference([&]() __attribute__((always_inline)) -> Strand_course<T> {
            using metal::cospi;
            using metal::saturate;
            const float side = leg == 0U ? -1.0F : 1.0F;
            const float2 run = runs[int(leg)];
            const float span = metal::length(run);
            const float2 way = span > 0.0F ? run * (side / span) : heading;
            const T dx = x - crest.x;
            const T dy = y - crest.y;
            const T travel = (dx * way.x + dy * way.y) * side;
            const T down = span > 0.0F ? T(saturate(travel / metal::max(span, FLT_MIN))) : T(0.0F);
            const T held = 1.0F - down * down;
            const T along = start + (1.0F + down * side) * length;
            const T phase = along / wave;
            const Strand_sway sway = Strand_sway::drawn(key, level_of(phase), 0, 7U);
            const T bent = (down * (1.0F - down)) * (4.0F * bow);
            const T left = 1.0F - down;
            const T risen = left * left;
            const T opened = looped ? 1.0F - risen * risen : left;
            const T swept = opened * swing;
            const T turned = left * wound.x + wound.y;
            const T crosswise = cospi(turned - 0.5F);
            const T upward = cospi(turned);
            const T lift = (1.0F - down * (1.0F - rounding + down * rounding)) * stand + (held * sway.at(phase, 1U)) * (0.5F * stray) + swept * (looped ? upward * side : upward * 0.5F + 0.5F);
            const float reached = level_of(down) * span;
            const float climb = stand * (1.0F - rounding + 2.0F * rounding * level_of(down));
            const float opening = looped ? 4.0F * level_of(risen) * level_of(left) : -1.0F;
            const float swerve = side * swing * (opening * level_of(crosswise) - M_PI_F * wound.x * level_of(opened) * level_of(upward));
            return {
                along,
                (travel - down * span) * side,
                dy * way.x - dx * way.y - (held * sway.at(phase, 0U)) * stray - bent - swept * crosswise,
                lift,
                1.0F - down,
                held,
                (held * splay + 1.0F) * radius,
                span > 0.0F ? metal::normalize(way * span + swerve * float2(-way.y, way.x)) : way,
                safe_normalize(float2(span, -side * climb)),
                reached
            };
        });
    }

private:
    static auto level_of(const float held) -> float { return held; }

    static auto level_of(const Dual<2> held) -> float { return held.value; }
};

template <uint Kept = material_tuft_layers>
struct Tuft_layers {
    static constexpr constant uint groups = Ranking<Kept>::groups;
    Ranking<Kept> order MEANING("Strands over the point from the highest down, each by its height below 0");
    metal::array<float4, groups> clears = collected<groups>([](const uint) { return float4(1.0F); });
    float passed MEANING("Share of the light left after every strand below those kept") = 1.0F;
    float beneath MEANING("Height of the highest of them") = -INFINITY;

    auto height(const uint rank) const -> float { return -order.order(rank); }

    auto clear(const uint rank) const -> float { return clears[rank / 4U][rank % 4U]; }

    auto closed() const -> float {
        return -fold(Steps<groups>(), INFINITY, [&](const uint group, const float held) {
            const float4 solid = metal::select(float4(INFINITY), order.orders[group], clears[group] <= 0.0F);
            return metal::min3(held, metal::min(solid.x, solid.y), metal::min(solid.z, solid.w));
        });
    }

    auto met(const float level, const float open, const uint strand) const -> Tuft_layers {
        const float lowest = height(Kept - 1U);
        const bool below = lowest >= level;
        return {order.met(-level, strand), order.entered(clears, -level, open), passed * (below ? open : clear(Kept - 1U)), metal::max(beneath, below ? level : lowest)};
    }
};

struct Found_strand {
    Tuft tuft;
    Tuft_strand strand;
    Strand_course<Dual<2>> course;
    float2 foot MEANING("Point the strand is rooted in");
    float height MEANING("Height of its surface as the search met it");
    float above MEANING("Share of the light the strands over it let through");
    float cover MEANING("Share of the light reaching it that it stops");
};

struct Tuft_search {
    struct Whole {
        auto operator()(const Tuft, const Tuft_strand& strand) const -> Tuft_strand { return strand; }
    };

    material_tufts tufts;
    Tuft_yarn yarn;
    Lattice_repeat grid;
    Cell_window<2> window;
    float2 low;
    float2 high;
    float breadth MEANING("Tufts that can reach the point over those the search holds");
    float2 girth MEANING("Meters the strands of a tuft lie to either side of the line it grows along, across and along the rows");
    float pixel;
    float drawn MEANING("Strands drawn of each tuft, fewer and wider from farther away");
    uint seed;

    auto share() const -> float { return drawn / float(tufts.strands); }

    auto fringe(const float broad) const -> float { return metal::max(yarn.looseness * broad, metal::max(pixel, 0.5F * yarn.finest)); }

    auto reaches(const Tuft own, const float2 point) const -> bool {
        const float steep = metal::length(own.growth.lean);
        const float fan = material_tufts::widest * tufts.disorder;
        const float tall = own.growth.length * (1.0F + triangular_reach * tufts.height_spread);
        const float upright = metal::rsqrt(1.0F + steep * steep);
        const float forward = tufts.carried(steep + fan, 0.0F, tall, upright);
        const float2 offset = point - own.center;
        const float2 way = steep > 0.0F ? own.growth.lean / steep : float2(1.0F, 0.0F);
        const float2 side(-way.y, way.x);
        const float2 passed(metal::dot(offset, way), metal::dot(offset, side));
        const float2 beside(metal::dot(metal::abs(way), girth), metal::dot(metal::abs(side), girth));
        const float ahead = metal::clamp(passed.x + beside.x, 0.0F, forward);
        const float aside = tufts.carried(fan, metal::max(steep - fan, 0.0F), tall, upright);
        const float strayed = steep > fan ? metal::min(aside, ahead * fan / (steep - fan)) : aside;
        return passed.x > -beside.x - strayed && passed.x < forward + beside.x + strayed && metal::abs(passed.y) < beside.y + strayed;
    }

    template <typename Grown>
    [[gnu::always_inline]] auto tuft(const uint index, const Grown grown) const -> Tuft {
        return by_reference([&]() __attribute__((always_inline)) -> Tuft {
            const float2 place = float2(window[index]);
            const Tuft root = tufts.rooted(place, grid, seed);
            const uint4 key = root.key;
            const float2 center = root.center;
            const auto rooted = [&]() -> Tuft {
                const Tuft_growth growth = grown(center, key);
                const uint4 more = pcg(key);
                const float2 chance = unit_draws(more.xy);
                const bool looped = chance.x < growth.looped;
                const auto nesting = [&] {
                    constexpr float apart = 0.15F;
                    const float2 wrapped = grid.wrapped(place);
                    const float group = metal::floor((wrapped.y + float(tufts.nested) * unit_draws(grid.key(float2(place.x, 0.0F), seed, 10U)).x) / float(tufts.nested));
                    return metal::mix(unit_draws(grid.key(float2(place.x, group), seed, 11U)).x, chance.y, apart);
                };
                const float turned = tufts.nested > 1U ? nesting() : chance.y;
                const uint yarn_seed = looped ? grid.key(float2(place.x, 0.0F), seed, 6U).x : key.x;
                const float length = growth.length * metal::max(1.0F + tufts.unevenness * triangular_draw(unit_draws(key).z), 0.0F);
                const Tuft_growth own = with<&Tuft_growth::length>(growth, length);
                return {
                    metal::min(length, growth.cut) > 0.0F ? uint(metal::ceil(drawn)) : 0U, index, key, yarn_seed, place, center, bearing(M_PI_2_F + tufts.turn * (2.0F * turned - 1.0F)), own, looped
                };
            };
            return metal::all(center >= low && center <= high) ? rooted() : Tuft{};
        });
    }

    auto strand(const Tuft tuft, const uint item) const -> Tuft_strand {
        constexpr float2 golden(0.7548776662F, 0.5698402910F);
        const float many = float(tufts.strands);
        const uint4 words = pcg(uint4(tuft.key.xy, item, 4U));
        const float4 draw = unit_draws(words);
        const float4 more = unit_draws(pcg(words));
        const auto sown = [&](const uint index) { return metal::fract(0.5F + float(index) * golden) - 0.5F; };
        const float2 place = sown(item) + metal::sqrt(many - 1.0F) / many * (draw.xy - 0.5F);
        const float2 ground = tufts.spread * grid.pitch;
        const Tuft_growth growth = tuft.growth;
        const float kept = metal::mix(tufts.trodden, 1.0F, float(more.x < growth.standing)) * metal::max(1.0F + tufts.height_spread * triangular_draw(draw.z), 0.0F);
        const float length = growth.length * kept;
        const float2 leaning = growth.lean + tufts.disorder * triangular_draw(float2(draw.w, more.y));

        struct Lay {
            float2 crest;
            metal::float2x2 runs;
            float stand;
            float swing;
            float2 wound;
        };

        const auto cut = [&]() -> Lay {
            const uint points = metal::max(uint(0.5F * metal::sqrt(many) + 0.5F), 1U);
            const float2 tip = metal::mix(place, sown(item % points), 0.9F * tufts.bunched) * ground;
            const float2 foot = (1.0F - tufts.gathering) * metal::min(tufts.spread, 1.0F) * grid.pitch * place;
            const float2 slope = leaning + safe_div(tip - foot, float2(length));
            const float stand = length * metal::mix(metal::rsqrt(1.0F + metal::length_squared(slope)), metal::rsqrt(1.0F + metal::length_squared(growth.lean)), tufts.level);
            return {tuft.center + foot + stand * slope, metal::float2x2(-stand * slope, float2(0.0F)), stand, tufts.swing(grid.pitch), float2(2.0F * tufts.curls, 2.0F * unit_draws(tuft.key.z, 8U).x)};
        };
        const auto closed = [&]() -> Lay {
            const float2 aside(-tuft.way.y, tuft.way.x);
            const float width = metal::dot(metal::abs(aside), ground);
            const float2 offset = aside * (place.x * width);
            const float rise = length * metal::rsqrt(1.0F + metal::length_squared(leaning));
            const float2 crest = tuft.center + offset + rise * leaning;
            const float2 foot = tuft.center + (1.0F - tufts.gathering) * offset;
            const float turns = tufts.winding * (1.0F - tufts.unwound * unit_draws(tuft.key.w, 9U).x);
            const float2 course = 0.5F * tufts.reach * grid.pitch.y * (1.0F - metal::min(turns, 1.0F)) * tuft.way;
            const float2 down = foot - crest;
            const float facing = turns > 0.0F ? M_1_PI_F * metal::precise::atan2(wedge(down, tuft.way), metal::dot(down, tuft.way)) : 0.0F;
            return {
                crest,
                metal::float2x2(down - course, down + course),
                metal::max(rise + place.y * safe_div(yarn.thickness * yarn.thickness, width), 0.0F),
                tufts.wound(yarn.thickness, turns),
                float2(-2.0F * turns, 2.0F * turns + facing)
            };
        };
        const Lay laid = tuft.looped ? closed() : cut();
        const float seen = share();
        const float across = yarn.thickness * metal::rsqrt(many);
        return {
            .crest = laid.crest,
            .runs = laid.runs,
            .heading = bearing(math_tau * more.z),
            .stand = laid.stand,
            .length = length,
            .start = tuft.looped ? 2.0F * growth.length * grid.wrapped(tuft.place).y : 0.0F,
            .rounding = tuft.looped ? 1.0F : tufts.droop,
            .bow = tufts.bow * across * (2.0F * more.w - 1.0F),
            .swing = laid.swing,
            .wound = laid.wound,
            .stray = tufts.crimp * across,
            .wave = tufts.crimp_length,
            .radius = 0.5F * across * metal::rsqrt(seen),
            .splay = tuft.looped ? 0.0F : tufts.splay,
            .flatness = (1.0F - tufts.compression) * seen,
            .share = metal::min(drawn - float(item), 1.0F),
            .key = tuft.looped ? pcg(uint3(tuft.yarn, item, 5U)).x : words.x,
            .looped = tuft.looped
        };
    }

    template <uint Kept = material_tuft_layers, typename Grown, typename Shaped = Whole>
    [[gnu::always_inline]] auto highest(const float2 point, const Grown grown, const Shaped shaped = {}) const -> Tuft_layers<Kept> {
        return by_reference([&]() __attribute__((always_inline)) -> Tuft_layers<Kept> {
            const auto opened = [&](const uint index) {
                const Tuft own = tuft(index, grown);
                return own.count > 0U && reaches(own, point) ? own : Tuft{};
            };
            const auto offered = [&](const Tuft& own, const uint item, const Tuft_layers<Kept>& held) -> Tuft_layers<Kept> {
                const Tuft_strand whole = strand(own, item);
                const float broadest = whole.radius * (1.0F + metal::max(whole.splay, 0.0F)) * metal::rsqrt(whole.flatness);
                const float clearance = broadest + 0.5F * fringe(broadest) + metal::abs(whole.bow) + whole.swing + material_tufts::farthest * whole.stray;
                const auto passing = [&](const float2 away, const float2 run) { return metal::length_squared(segment_offset(away, float2(0.0F), run)) < clearance * clearance; };
                const bool met = whole.looped || passing(point - whole.crest, whole.runs[0]);
                const Tuft_strand laid = met ? shaped(own, whole) : whole;
                const float2 offset = point - laid.crest;
                const auto reached = [&](const uint leg, const Tuft_layers<Kept>& layers) -> Tuft_layers<Kept> {
                    const auto traced = [&]() -> Tuft_layers<Kept> {
                        const Strand_course<float> at = laid.course(leg, point.x, point.y);
                        const float broad = at.radius * metal::rsqrt(laid.flatness);
                        const float away = metal::length(float2(at.beyond, at.across));
                        const float cover = laid.share * metal::smoothstep(-0.5F, 0.5F, (broad - away) / fringe(broad));
                        const float dome = at.radius * metal::sqrt(laid.flatness * metal::saturate(1.0F - away * away / (broad * broad)));
                        return cover > 0.0F ? layers.met(at.lift + dome, 1.0F - cover, (own.index << 11U) | (item << 1U) | leg) : layers;
                    };
                    const float2 ahead(metal::dot(offset, laid.runs[0]), metal::dot(offset, laid.runs[1]));
                    const bool faced = !laid.looped || (leg == 0U ? ahead.x >= 0.0F || ahead.y < 0.0F : ahead.y >= 0.0F);
                    const bool near = met && passing(offset, laid.runs[int(leg)]);
                    return faced && near && laid.stand + laid.swing + material_tufts::farthest * 0.5F * laid.stray + broadest > layers.closed() ? traced() : layers;
                };
                const Tuft_layers<Kept> first = reached(0U, held);
                return laid.looped ? reached(1U, first) : first;
            };
            return fold_groups(Steps<material_tuft_visits>(), window.count(), Tuft_layers<Kept>{}, opened, offered);
        });
    }

    template <uint Kept, typename Grown, typename State, typename Step, typename Shaped = Whole>
    [[gnu::always_inline]] auto descended(const float2 point, const Grown grown, const Tuft_layers<Kept> layers, const State start, const Step step, const Shaped shaped = {}) const -> State {
        return by_reference([&]() __attribute__((always_inline)) -> State {
            struct Descent {
                State state;
                float above;
            };

            return fold(
                Steps<Kept>(),
                Descent{start, 1.0F},
                [&](const uint rank, const Descent held) __attribute__((always_inline)) -> Descent {
                    const uint code = layers.order.visit(rank);
                    const Tuft own = tuft(code >> 11U, grown);
                    const Tuft_strand laid = shaped(own, strand(own, (code >> 1U) & 0x3FFU));
                    const uint leg = code & 1U;
                    const auto course = laid.course(leg, Dual<2>::variable(point.x, 0), Dual<2>::variable(point.y, 1));
                    return {
                        step(held.state, Found_strand{own, laid, course, laid.crest + laid.runs[int(leg)], layers.height(rank), held.above, 1.0F - layers.clear(rank)}), held.above * layers.clear(rank)
                    };
                },
                [&](const Descent& held) { return held.above > 0.0F; })
                .state;
        });
    }
};

struct Tuft_canopy {
    Dual<2> ground MEANING("Share of the place that lies within reach of a tuft");
    Dual<2> stand MEANING("Height of the canopy in meters");
    float2 lean MEANING("Slope its tufts lean by, which strays from pixel to pixel until one holds many");
    float mingled MEANING("Share of the stray from tuft to tuft that a pixel averages. That lean shows the rest");
    float layers MEANING("Strands over a point there");
    float clumping MEANING("Variance of that number over its mean squared, below 0 for tufts laid evenly side by side");
    float gathering MEANING("What it gains toward the tips, where strands draw together into points and loops lie in one bundle");
    float rounding;
    float splay MEANING("Width its strands gain toward the tip, below 0 where they run to a point");
    float3 tall MEANING("Heights that stand for those of all strands, over their mean");
    float3 weights MEANING("Share of the crossings that falls to each");
    float2 lay MEANING("Cosine and sine of the climb of what shows");
    float2 hidden MEANING("Variance of the slopes of ridges and valleys finer than a pixel, across and along the rows");

    template <typename T>
    auto below(const T drop) const -> T {
        const float straight = 1.0F - rounding;
        return metal::saturate(safe_div(2.0F * drop, straight + metal::sqrt(straight * straight + 4.0F * rounding * drop)));
    }

    auto above(const float level) const -> float {
        const float3 reached = below(metal::saturate(1.0F - level / tall));
        const float3 passed = reached * (1.0F + splay * (1.0F - reached * reached / 3.0F)) / (1.0F + 2.0F / 3.0F * splay);
        return layers * metal::dot(weights, passed);
    }

    auto covered(const float crossed, const float level = 0.0F) const -> float {
        const float met = clumping + gathering * metal::min(level, 1.5F);
        const float open = metal::abs(met) > 0x1p-10F ? metal::powr(metal::max(1.0F + crossed * met, FLT_MIN), -1.0F / met) : metal::exp(-crossed);
        return metal::saturate(1.0F - open);
    }

    auto covered() const -> float { return covered(layers); }

    template <typename State, typename Step>
    [[gnu::always_inline]] auto descended(const State start, const Step step) const -> State {
        constexpr uint levels = 8U;

        struct Descent {
            State state;
            float seen;
        };

        const float slice = tall.z / float(levels);
        return fold(Steps<levels>(), Descent{start, 0.0F}, [&](const uint index, const Descent held) __attribute__((always_inline)) -> Descent {
            const float level = slice * float(levels - 1U - index);
            const float seen = covered(above(level), level);
            return {step(held.state, seen - held.seen, level + 0.5F * slice), seen};
        }).state;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LIE]

inline auto material_swaths::laid(const float2 point, const float pixel) const -> Nap_lie {
    constexpr float border = 0.15F;
    const float2 way = bearing(direction);
    const float2 side(-way.y, way.x);
    const float phase = metal::dot(point, side) / width;
    const float swing = metal::sinpi(phase);
    const float size = metal::rsqrt(swing * swing + border * border);
    const float strength = lean * frequency_clamp(pixel / width) * metal::sqrt(1.0F + border * border);
    const float turning = strength * M_PI_F * metal::cospi(phase) * border * border * size * size * size / width;
    return {way * (strength * swing * size), Dual<2>::outer(way * turning, side)};
}

inline auto material_nap::parted(const Nap_ground& ground) const -> Surface_fold {
    const Surface_fold pressed = with<&Surface_fold::away>(ground.fold, ground.fold.away.field().pulled_back(ground.axes));
    const Surface_fold nearest = parting.active() ? pressed.nearer({ground.followed(parting.line), parting.lean, parting.reach}) : pressed;
    return with<&Surface_fold::tilt>(nearest, metal::clamp(nearest.tilt, -flattest, flattest));
}

inline auto material_nap::lying(const Nap_ground& ground) const -> Nap_lie {
    constexpr float steepest = 3.0F;
    constexpr float fan = 0.9F;
    const Surface_location at = ground.at;
    const float width = at.footprint();
    const float steep = metal::tan(metal::min(lean, flattest));
    const auto swayed = [&]() -> Dual<2> { return sway * gradient_noise(branch(seed, 3U)).repeating(ground.sides, float2(flow))(ground.place, width); };
    const Dual<2> angle = (flow * sway > 0.0F ? swayed() : Dual<2>()) + (turn.stated() ? ground.followed(turn) : Dual<2>());
    const Nap_lie whorled = fold(Steps<field_rows_limit>(whorls.count), Nap_lie{bearing(direction + ground.turn) * steep}.turned(angle), [&](const uint index, const Nap_lie held) {
        return held.about(whorls.first[index], ground.place, width);
    });
    const auto stroked = [&](const uint layer) -> Nap_lie {
        const auto axes = rotation(direction + fan * (float(layer) - 0.5F));
        const Dual<2> mark = perlin_noise(branch(seed, layer)).repeating(metal::transpose(axes) * ground.sides, float2(stroke_length, stroke_width))(ground.place * axes, width);
        const float2 part = smooth_step(-0.3F, 0.3F).shape.integral(mark.value).zw;
        const float2 along = axes[0] * strokes;
        return {along * (part.x - 0.5F), Dual<2>::outer(along * part.y, axes * mark.slope)};
    };
    const Nap_lie marked = strokes * stroke_length * stroke_width > 0.0F ? whorled + stroked(0U) + stroked(1U) : whorled;
    const Nap_lie brushed = swaths.active() ? marked + swaths.laid(ground.place, width) : marked;
    const Surface_fold crease = parted(ground);
    const Nap_lie laid = crease.stated() && crease.reach > 0.0F ? brushed.parted(crease) : brushed;
    const float magnitude = metal::length(laid.lean);
    const float most = metal::max(steepest, steep);
    const auto pressed = [&]() -> Nap_lie {
        const float2 axis = laid.lean / magnitude;
        return {axis * most, (metal::float2x2(1.0F) - Dual<2>::outer(axis, axis)) * laid.change * (most / magnitude)};
    };
    return ground.mapped(magnitude > most ? pressed() : laid);
}

inline auto material_nap::tufted(const Nap_ground& ground) const -> Nap_tuft {
    const Nap_lie swept = lying(ground);
    const auto gathered = [&]() -> Nap_tuft {
        const Dual<2> tuft = perlin_noise(branch(seed, 2U)).repeating(ground.sides, float2(clump))(ground.place, ground.at.footprint());
        const float strayed = disorder * clump;
        return {swept + ground.mapped({strayed * tuft.slope, strayed * tuft.curvature}), tuft.pulled_back(metal::transpose(ground.axes))};
    };
    return clump > 0.0F ? gathered() : Nap_tuft{swept, 0.0F};
}

MEANING("One tuft as it grows from its root, with its own turn") inline auto material_nap::rooted(const Nap_ground& ground, const uint4 key, const float grown, const float looped) const
    -> Tuft_growth {
    const float drawn = turning > 0.0F ? turning * (2.0F * unit_draws(pcg(key + 1U)).x - 1.0F) : 0.0F;
    return {rotation(drawn) * (disorder * clump > 0.0F ? tufted(ground).lie : lying(ground)).lean, 0.0F, grown, looped, cover};
}

MEANING("The tufts over a place as one, told being the share of their own leans a pixel still tells apart") inline auto material_nap::averaged(
    const Nap_lie lie, const float told, const float grown, const float looped) const -> Tuft_growth {
    constexpr float uniform = 0.40824829F;
    const float astray = metal::length(float2(disorder * metal::sqrt(1.0F - told * told), uniform * turning * metal::length(lie.lean)));
    return {lie.lean * safe_div(metal::sin(turning), turning, 1.0F), astray, grown, looped, cover, INFINITY, branch(seed, 5U)};
}

MEANING("The tufts whose fibers reach a place, by the lie there and the most one of them leans away from it. The lie is asked a step in meters away") template <typename Lying>
inline auto material_nap::farthest(const Nap_lie lie, const Nap_ground& ground, const float grown, const float looped, const Lying lying_at) const -> Tuft_growth {
    const float2 step = grown * lie.leaning();
    const float steep = metal::length(lie.lean);
    const float beside = metal::max(metal::distance(lie.lean, lying_at(-step).lean), metal::distance(lie.lean, lying_at(step).lean));
    const float near = metal::length(step);
    const bool swirled = fold(Steps<field_rows_limit>(whorls.count), false, [&](const uint index, const bool held) {
        const material_whorl own = whorls.first[index];
        return held || metal::distance(ground.place, float2(own.center)) < own.reach + near;
    });
    const Surface_fold crease = parted(ground);
    const float opened = metal::abs(crease.away.value) < 3.0F * crease.reach + grown ? steep + metal::tan(metal::abs(crease.tilt)) : 0.0F;
    const float astray = metal::min((swirled ? 2.0F * steep : beside) + turning * steep, 2.0F * (steep + strokes + swaths.lean)) + opened;
    return {lie.lean, disorder + astray / 3.0F, grown, looped, cover};
}

// --- [TUFTS]

MEANING("The tuft of one cell, by where it stands and the key its other draws come from") inline auto material_tufts::rooted(const float2 place, const Lattice_repeat grid, const uint seed) const
    -> Tuft {
    const uint4 key = grid.key(place, seed, 1U);
    return {.key = key, .place = place, .center = (middle(place) + scatter * (unit_draws(key).xy - 0.5F)) * grid.pitch};
}

MEANING("The tuft whose cell holds a point") inline auto material_tufts::over(const float2 point, const Lattice_repeat grid, const uint seed) const -> Tuft {
    const float row = metal::floor(point.y / grid.pitch.y);
    return rooted(float2(metal::floor(point.x / grid.pitch.x - middle(float2(0.0F, row)).x + 0.5F), row), grid, seed);
}

[[gnu::always_inline]] inline auto material_tufts::around(const float2 point, const Lattice_repeat grid, const Tuft_growth longest, const Tuft_yarn yarn, const float pixel, const uint seed) const
    -> Tuft_search {
    return by_reference([&]() __attribute__((always_inline)) -> Tuft_search {
        const float many = float(strands);
        const float strand_width = width(yarn.thickness);
        const float seen = strand_width / metal::max(pixel, strand_width);
        const float loosened = triangular_reach * disorder + 3.0F * longest.disorder;
        const float upright = metal::rsqrt(1.0F + metal::length_squared(longest.lean));
        const float tallest = longest.length * (1.0F + triangular_reach * unevenness) * (1.0F + triangular_reach * height_spread);
        const float2 least = metal::max(metal::abs(longest.lean) - loosened, 0.0F).yx;
        const float jitter = metal::sqrt(many - 1.0F) / many;
        const float2 course = float(longest.looped > 0.0F) * 0.5F * reach * grid.pitch.y * float2(metal::sin(metal::min(turn, M_PI_2_F)), 1.0F);
        const float margin = strand_width * (0.5F * (1.0F + metal::max(splay, 0.0F)) / seen + bow + farthest * crimp) + metal::max(pixel, yarn.finest) + swing(grid.pitch)
                             + float(longest.looped > 0.0F) * wound(yarn.thickness, winding);
        const float2 opened = 0.5F * grid.pitch * (1.0F + jitter) * metal::max(spread, 1.0F) + course + margin;
        const float2 half_extent = opened + 0.5F * grid.pitch * scatter;
        const float2 low = point - metal::max(carried(longest.lean + loosened, least, tallest, upright), 0.0F) - half_extent;
        const float2 high = point - metal::min(carried(longest.lean - loosened, least, tallest, upright), 0.0F) + half_extent;
        const int2 first = int2(metal::ceil(low / grid.pitch - 0.5F - float2(stagger, 0.0F)));
        const int2 last = int2(metal::floor(high / grid.pitch - 0.5F));
        const Cell_window<2> window = Cell_window<2>::between(first, last, uint(material_tuft_window));
        const float2 cells = (high - low) / grid.pitch + float2(stagger, 0.0F);
        const float steep = metal::length(longest.lean);
        const float2 way = steep > 0.0F ? longest.lean / steep : float2(1.0F, 0.0F);
        const float2 beside(metal::dot(metal::abs(way), opened), metal::dot(metal::abs(way.yx), opened));
        const float fan = widest * disorder;
        const float run = carried(steep + fan, 0.0F, tallest, upright);
        const float sideways = carried(fan, metal::max(steep - fan, 0.0F), tallest, upright);
        const float reaching = (run + 2.0F * beside.x) * (2.0F * beside.y + sideways) / (grid.pitch.x * grid.pitch.y);
        const float opening = float(window.count());
        const float room = metal::max((float(material_tuft_visits) - opening) / metal::clamp(reaching, 1.0F, metal::max(opening, 1.0F)), 1.0F);
        return {*this, yarn, grid, window, low, high, metal::max(cells.x, cells.y) / float(material_tuft_window), opened, pixel, metal::clamp(many * seen, 1.0F, metal::min(many, room)), seed};
    });
}

[[gnu::always_inline]] inline auto material_tufts::canopy(
    const float2 point, const metal::float2x2 footprint, const Lattice_repeat grid, const Tuft_growth growth, const Dual<2> standing, const Tuft_yarn yarn) const -> Tuft_canopy {
    return by_reference([&]() __attribute__((always_inline)) -> Tuft_canopy {
        constexpr float uniform = 0.28867513F;
        const float2 spacing = grid.pitch;
        const float told = frequency_clamp(footprint_width(footprint) / metal::min(spacing.x, spacing.y));
        const metal::float2x2 sides(float2(grid.count.x * spacing.x, 0.0F), float2(0.0F, grid.count.y * spacing.y));
        const Shot_noise number = shot_noise(point, footprint, sides, spacing, 1.0F, growth.draw, safe_div(1.0F + told, 1.0F - told));
        const float2 lean = growth.lean + growth.disorder * number.aside;
        const float many = float(strands);
        const float strand_width = width(yarn.thickness);
        const float2 opened = safe_div(uniform * (spread - (1.0F - gathering) * metal::min(spread, 1.0F)) * spacing, float2(growth.length)) * (1.0F - growth.looped);
        const float cut = 1.0F - growth.looped;
        const float mingled = metal::saturate(1.0F - number.variance);
        const float2 loose = disorder * disorder + opened * opened + growth.disorder * growth.disorder * mingled;
        const float straight = metal::length_squared(lean);
        const float slant = metal::sqrt(straight + loose.x + loose.y);
        const float secant = 1.0F + slant * slant;
        const float straying = (4.0F * metal::dot(lean * lean, loose) + 1.5F * metal::dot(loose, loose)) / (secant * secant);
        const float free = 1.0F - level * cut;
        const float kept = metal::mix(trodden, 1.0F, growth.standing);
        const Dual<2> stand = standing * kept * metal::mix(1.0F, metal::sqrt((1.0F + straight) / secant) * metal::powr(1.0F + straying, 0.375F), free) * (1.0F + unevenness * (number.share - 1.0F));
        const float shortened = metal::mix(1.0F, safe_div(stand.value, growth.length), cut);
        const float carried = stand.value * slant;
        const float halfway = metal::length(float2(0.5F * reach * spacing.y, carried));
        const float run = metal::mix(carried, 2.0F * halfway, growth.looped);
        const float broad = strand_width * (1.0F + 2.0F / 3.0F * splay * cut);
        const float turned = turn > 0.0F ? metal::sin(2.0F * turn) / (2.0F * turn) : 1.0F;
        const float2 course = growth.looped * reach * spacing.y * metal::sqrt(0.5F * metal::max(float2(1.0F - turned, 1.0F + turned), 0.0F));
        const float2 rooted = (1.0F - gathering) * metal::min(spread, 1.0F) * spacing * (1.0F - shortened);
        const float2 extent = spread * spacing * shortened + rooted + (metal::abs(lean) + 0.9F * disorder) * stand.value + strand_width + course + 2.0F * cut * swing(spacing);
        const float2 share = extent / spacing;
        const float2 even = metal::min(share, 1.0F);
        const float random = 1.0F - metal::exp(-share.x * share.y);
        const float mixing = metal::saturate(scatter + growth.disorder * stand.value / metal::min(spacing.x, spacing.y));
        const auto band = [&](const int axis) {
            return periodic_coverage(Dual<2>::variable(point[axis] - 0.5F * (spacing[axis] + lean[axis] * stand.value), axis), spacing[axis], extent[axis], footprint);
        };
        const Dual<2> across = mix(Dual<2>(even.x), band(0), 1.0F - 2.0F * metal::min(stagger, 1.0F - stagger));
        const float laid = covering(share);
        const Dual<2> ground = mix(min(across * band(1) * (laid / (even.x * even.y)), 1.0F), random, mixing);
        const float filled = metal::max(metal::mix(laid, random, mixing), FLT_MIN);
        const float layers = many * broad * (run + M_PI_4_F * broad) / (spacing.x * spacing.y * filled);
        const float depth = safe_div(growth.looped * float(strands > 1U) * yarn.thickness * yarn.thickness, spread.x * spacing.x * stand.value);
        const float rounding = metal::mix(droop, 1.0F, growth.looped);
        const float clear = metal::exp(-layers);
        const float overlapping = 1.0F + cut * metal::length(lean) * stand.value / metal::min(spacing.x, spacing.y);
        const float evenly = 4.1F * (1.0F - mixing) / metal::max(many * share.x * share.y, 1.0F);
        const float apart = 0.49F * extent.x * extent.y;
        const float regular = cut * safe_div(apart, (disorder * disorder + growth.disorder * growth.disorder) * stand.value * stand.value * many + apart);
        const float pressed = safe_div(1.0F - trodden, kept) * metal::sqrt(growth.standing * (1.0F - growth.standing));
        const float leaning = free * free * (metal::powr(1.0F + straying, 0.25F) - 1.0F);
        const float longer = metal::length_squared(float3(height_spread, unevenness, pressed));
        const float crimped = safe_div(crimp * yarn.thickness * metal::rsqrt(many), stand.value);
        const float middle = safe_div(1.0F - (1.0F + layers) * clear, layers * (1.0F - clear), 0.5F);
        const float uneven = longer + leaning + metal::length_squared(float2(uniform * depth, 0.43F * crimped));
        const float bent = metal::log(1.0F + uneven);
        const float3 tall = metal::exp(metal::sqrt(3.0F * bent) * float3(-1.0F, 0.0F, 1.0F) - 0.5F * bent);
        const float running = metal::clamp(safe_div(longer - safe_div(leaning, metal::max(slant * slant, 0.05F)), uneven), -1.0F, 1.0F);
        const float3 crossings = float3(1.0F / 6.0F, 2.0F / 3.0F, 1.0F / 6.0F) * metal::powr(tall, running);
        const float2 seen = 1.0F - metal::smoothstep(0.5F, 1.0F, (metal::abs(footprint[0]) + metal::abs(footprint[1])) / spacing);
        const float2 closed = metal::min(laid / even.yx, 1.0F);
        const float2 steepness = 2.0F * stand.value / (closed * spacing);
        const float2 valleys = metal::saturate(4.0F * (1.0F - closed)) * closed * (1.0F - mixing);
        return {
            .ground = ground,
            .stand = stand + 0.5F * cut * swing(spacing),
            .lean = lean,
            .mingled = mingled,
            .layers = layers,
            .clumping = metal::max((0.45F * (1.0F - 1.0F / many) * (1.0F - regular) - 0.9F * regular) / overlapping - evenly, -0.9F / metal::max(layers, 1.0F)),
            .gathering = 2.0F * bunched * cut / overlapping + growth.looped * float(strands > 1U),
            .rounding = rounding,
            .splay = splay * cut,
            .tall = tall,
            .weights = crossings / (crossings.x + crossings.y + crossings.z),
            .lay = safe_normalize(float2(metal::mix(carried, halfway, growth.looped), stand.value * (1.0F - rounding + 2.0F * rounding * middle))),
            .hidden = valleys * steepness * steepness * (1.0F - seen * seen) / 3.0F
        };
    });
}

// --- [SHADE]

[[gnu::always_inline]] inline auto material_nap::raised(const Surface_state held, const Nap_tuft tuft) const -> Surface_state {
    const auto laid = [&]() __attribute__((always_inline)) {
        const Surface_location at = held.stock;
        const Dual<2> stand = tuft.lie.upright();
        const float bare = metal::max(1.0F - cover, FLT_EPSILON);
        const float shaded = 1.0F - bare * lost(-metal::log(bare) / metal::max(metal::tan(lean), FLT_EPSILON));
        const auto matted = [&](const float smooth) { return metal::mix(smooth, 1.0F, cover); };
        const auto beneath = held.surface;
        const auto surface =
            with<&shading_surface_properties::roughness, &shading_surface_properties::diffuse_roughness, &shading_surface_properties::fuzz, &shading_surface_properties::fuzz_roughness>(
                beneath, matted(beneath.roughness), matted(beneath.diffuse_roughness), float4(metal::sqrt(beneath.base.rgb), cover), metal::mix(0.8F, 0.25F, stand.value));
        const Dual<2> rise = (cover * length * stand * (1.0F + tuft.rise * 0.5F)).pulled_back(metal::float2x2(at.dx.xy, at.dy.xy));
        return held.raised(rise).with<&Surface_state::surface, &Surface_state::local_visibility>(tuft.lie.combed(surface, at), held.local_visibility * shaded);
    };
    return cover > 0.0F ? laid() : held;
}

[[gnu::always_inline]] inline auto material_nap::operator()(const Surface_state held) const -> Surface_state {
    return cover > 0.0F ? raised(held, closing(held.stock.tile(), held.period.stretch).tufted(Nap_ground::over(held, held.stock))) : held;
}

#endif
