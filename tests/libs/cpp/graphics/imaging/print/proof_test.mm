#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <span>
#include <utility>
#include <vector>

#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include "data/outcomes/borrowed.hxx"
#include "graphics/imaging/presets.h"
#include "graphics/imaging/print/copying.h"
#include "graphics/imaging/print/proof.h"
#include "metal/operation.hxx"
#include "metal/refusals.hxx"

namespace imaging {

namespace {

using test::metal::Operation_stage;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint32_t side = 8U;
constexpr float pitch = 1.0e-3F;

// --- [FIXTURES] ------------------------------------------------------------------------

auto proof_of(std::span<const imaging_print_plate> plates) -> imaging_print_proof {
    auto proof = imaging_print_proof_offset;
    proof.process.texel_size = pitch;
    proof.process.size = {side * pitch, side * pitch};
    proof.process.separation = {.ink_limit = 4.0F, .absolute = 1.0F, .economy = 1.0e-5F};
    proof.process.stock.grade.formation = 0.0F;
    proof.process.stock.tooth.height = 0.0F;
    proof.plates = {.first = plates.data(), .count = static_cast<std::uint32_t>(plates.size())};
    proof.columns = side;
    proof.rows = side;
    proof.sheet.paper.size = proof.process.size;
    return proof;
}

}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [PLATES]

TEST_CASE("A curl needs a bend line and a print head needs both axes", "[print]") {
    const auto& plate = *imaging_print_proof_dry_brush.plates.first;
    auto proof = proof_of(std::span{&plate, 1UZ});
    SECTION("The endpoints coincide") {
        const imaging_paper_curl curl{.radius = {pitch, pitch}, .turn = 1.0F};
        proof.sheet.curls = {.first = &curl, .count = 1U};
        test::metal::refuses(imaging_print_plan, proof, "sheet.curls.to");
    }
    SECTION("The print head has no row pitch") {
        proof.head.marks.resolution = {300.0F, 0.0F};
        test::metal::refuses(imaging_print_plan, proof, "head.marks.resolution.y");
    }
}

TEST_CASE("A plate image holds the first dot of a row in the highest bit", "[gpu][print]") {
    test::metal::with_stage(side, side, [](const Operation_stage& stage) static {
        const std::array plates{imaging_print_plate{.ink = imaging_print_proof_dry_brush.plates.first->ink, .press = {.film = 2.0e-5F}, .neutral = 1.0F}};
        const imaging_plate_setter setter{.resolution = 25.4F};
        auto proof = proof_of(plates);
        proof.setter = &setter;
        const auto picture = stage.plane([](std::uint32_t x, std::uint32_t) static { return x < 3U || x == 7U ? std::array{0.0F, 0.0F, 0.0F, 1.0F} : std::array{1.0F, 1.0F, 1.0F, 1.0F}; });
        MTLTextureDescriptor* const exposed = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:1U height:side mipmapped:NO];
        exposed.textureType = MTLTextureType2DArray;
        exposed.storageMode = MTLStorageModeShared;
        exposed.usage = MTLTextureUsageShaderWrite;
        const id<MTLTexture> plate = [stage.device newTextureWithDescriptor:exposed];
        stage.run(imaging_print_plan, proof, {.role = imaging_print_role_bits, .object = plate}, {{.role = imaging_print_role_picture, .object = picture}});
        std::vector<std::byte> bytes(side);
        [plate getBytes:bytes.data() bytesPerRow:1U bytesPerImage:side fromRegion:MTLRegionMake2D(0U, 0U, 1U, side) mipmapLevel:0U slice:0U];
        CHECK(bytes == std::vector(side, std::byte{0b1110'0001}));
    });
}

// --- [SCREENS]

TEST_CASE("A view one millimeter across takes no picture wider than itself, whatever rain, folds and lamp bring into it", "[print]") {
    const imaging_paper_marks drops{.scattered = {.shape = imaging_mark_shape_spot, .spacing = 0.03F, .size = 4.0e-3F}, .carrying = 0.012F};
    const imaging_paper_curl curl{.from = {0.075F, -0.15F}, .to = {0.106F, -0.112F}, .radius = {1.0e-3F, 1.0e-3F}, .turn = 2.7F};
    auto proof = imaging_print_proof_offset;
    proof.process.texel_size = 2.5e-7F;
    proof.columns = side;
    proof.rows = side;
    proof.sheet.paper.duplex = 1.0F;
    proof.light = {.toward = {.x = -1.0F, .y = 0.0F, .z = 0.1F}, .spread = 0.05F};
    proof.sheet.marks = {.first = &drops, .count = 1U};
    proof.sheet.curls = {.first = &curl, .count = 1U};
    const scheduling_request request{.width = 4096U, .height = 4096U, .held = std::uint64_t{1} << std::to_underlying(imaging_print_role_picture)};
    std::vector<std::max_align_t> storage(imaging_print_plan(&proof, &request, nullptr, 0U, nullptr) / sizeof(std::max_align_t) + 1U);
    REQUIRE(imaging_print_plan(&proof, &request, storage.data(), storage.size() * sizeof(std::max_align_t), nullptr) > 0U);
    const auto& plan = *static_cast<const scheduling_plan*>(__builtin_assume_aligned(storage.data(), alignof(scheduling_plan)));
    CHECK(std::ranges::all_of(
        data::outcomes::borrowed(plan.resources, plan.resource_count), [](const scheduling_resource& resource) static { return std::max(resource.extent[0], resource.extent[1]) <= 4096U; }));
}

// --- [COPIES]

TEST_CASE("A photocopier spreads a dot evenly in every direction", "[gpu][print]") {
    constexpr std::uint32_t width = 64U;
    test::metal::with_stage(width, width, [](const Operation_stage& stage) static {
        constexpr float texel = 5.0e-5F;
        const imaging_photocopier copier{.blur = 4.0F * texel, .exposure = 0.5F, .contrast = 1.0F, .drum_length = 0.1F, .supply = 1.0F};
        const imaging_scanned_picture scanned{
            .scan = {.texel_size = texel, .enlargement = 1.0F, .gutter_reach = 0.03F, .lamp = 0.012F, .drag_length = 0.05F, .streak_width = 4.0e-3F, .white = 1.0F},
            .copies = 1U,
            .copier = &copier,
            .columns = width,
            .rows = width
        };
        const auto dot = stage.plane([](std::uint32_t column, std::uint32_t row) static {
            const float light = std::hypot(static_cast<float>(column) - 31.5F, static_cast<float>(row) - 31.5F) > 4.0F ? 1.0F : 0.0F;
            return std::array{light, light, light, 1.0F};
        });
        const auto copy = stage.picture(imaging_scan_plan, scanned, imaging_scan_role_picture, {{.role = imaging_scan_role_reflectance, .object = dot}});
        const auto at = [&](std::size_t across, std::size_t down) { return double{copy[(width * (32U + down)) + 32U + across][0]}; };
        CHECK(at(0U, 0U) < at(4U, 3U));
        CHECK(at(4U, 3U) < at(12U, 12U));
        CHECK_THAT(at(5U, 1U), Catch::Matchers::WithinAbs(at(4U, 3U), 0.02));
        CHECK_THAT(at(3U, 4U), Catch::Matchers::WithinAbs(at(4U, 3U), 0.02));
    });
}

}
