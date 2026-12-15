#pragma once

#include <cstdint>
#include <expected>
#include <memory>
#include <span>
#include <utility>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/pixels.h"

namespace rhino::render {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto layout(const rasm_rhino_pixels& buffer, ON_2iSize extent, unsigned int pixel_size) -> std::expected<int, values::Rhino_error>;

auto transfer_pixels(const IRhRdkPostEffectPipeline::IChannel& channel, const rasm_rhino_pixels& buffer, std::span<std::uint8_t> pixels) -> std::expected<void, values::Rhino_error>;

auto use_channel(IRhRdkRenderWindow& window, const ON_UUID& id, auto operate) -> std::expected<void, values::Rhino_error> {
    const auto held = std::unique_ptr<IRhRdkRenderWindow::IChannel, decltype([](IRhRdkRenderWindow::IChannel* opened) static { opened->Close(); })>{window.OpenChannel(id)};
    return values::present(dynamic_cast<IRhRdkRenderWindow::IChannelEx*>(held.get()), values::Rhino_error::missing).and_then(std::move(operate));
}

}
