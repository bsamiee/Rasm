#if !__has_feature(objc_arc)
#error "Objective-C++ tests compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <memory>
#include <ranges>

#include "rhino/render/windows.h"
#include "rhino/values/errors.h"
#include "rhino/values/records.h"

namespace {

using Catch::Matchers::RangeEquals;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr int width = 4;
constexpr int height = 2;
constexpr std::uint32_t pixel_size = 4U;
constexpr std::size_t byte_count = static_cast<std::size_t>(width * height) * pixel_size;

// --- [MODELS] --------------------------------------------------------------------------

struct Close_channel {
    auto operator()(IRhRdkRenderWindow::IChannel* opened) const noexcept -> void { opened->Close(); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto pixels_of(std::array<std::uint8_t, byte_count>& block) -> rasm_rhino_pixels {
    return {
        .data = block.data(),
        .length = block.size(),
        .stride = width * pixel_size,
        .region = {.x = 0, .y = 0, .width = width, .height = height},
        .format = 0U,
        .pixel_size = pixel_size,
        .bottom_up = false,
        .reserved = {}
    };
}

}

// --- [CASES] ---------------------------------------------------------------------------

TEST_CASE("An opened channel source takes the writes the SDK accepts and reads them back", "[render][channels]") {
    const auto window = std::unique_ptr<IRhRdkRenderWindow>{IRhRdkRenderWindow::New()};
    REQUIRE(window != nullptr);
    REQUIRE(window->SetSize(ON_2iSize{width, height}));
    const ON_UUID id = ON_CreateId();
    REQUIRE(window->AddChannel(id, pixel_size));
    const auto opened = std::unique_ptr<IRhRdkRenderWindow::IChannel, Close_channel>{window->OpenChannel(id)};
    REQUIRE(opened != nullptr);
    std::array<std::uint8_t, byte_count> written{};
    std::ranges::copy(std::views::iota(std::uint8_t{1}, static_cast<std::uint8_t>(written.size() + 1U)), written.begin());
    std::array<std::uint8_t, byte_count> read{};
    const auto writes = pixels_of(written);
    const auto reads = pixels_of(read);
    const rasm_rhino_channel_source source{.source = opened.get(), .channel = std::bit_cast<rasm_rhino_uuid>(id), .kind = rasm_rhino_channel_source_kind_channel, .reserved = 0U};
    CHECK(rasm_rhino_channel_write(&source, &writes) == rasm_rhino_status_done);
    CHECK(rasm_rhino_channel_read(&source, &reads) == rasm_rhino_status_done);
    CHECK_THAT(read, RangeEquals(written));
}
