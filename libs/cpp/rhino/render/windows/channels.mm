#include "rhino/render/windows/channels.h"

#include <magic_enum/magic_enum.hpp>

#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <span>
#include <utility>

#include "rhino/render/windows/channels.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/pixels.h"

namespace rhino::render {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto pixel_order(const ON_UUID& channel) -> ComponentOrder {
    return channel == IRhRdkRenderWindow::chanRGBA                                                                                                  ? ComponentOrder::RGBA
           : channel == IRhRdkRenderWindow::chanRGB || channel == IRhRdkRenderWindow::chanAlbedoRGB || channel == IRhRdkRenderWindow::chanNormalXYZ ? ComponentOrder::RGB
                                                                                                                                                    : ComponentOrder::Irrelevant;
}

auto exchange(IRhRdkRenderWindow::IChannelEx& channel, const rasm_rhino_region& region, int stride, std::same_as<std::span<const std::uint8_t>> auto pixels) -> bool {
    return channel.SetValueRect(region.x, region.y, region.width, region.height, stride, pixel_order(channel.Id()), pixels.data());
}

auto exchange(const IRhRdkRenderWindow::IChannelEx& channel, const rasm_rhino_region& region, int stride, std::span<std::uint8_t> pixels) -> bool {
    return channel.GetValueRect(region.x, region.y, region.width, region.height, stride, pixel_order(channel.Id()), pixels.data());
}

auto transfer_pixels(auto& channel, const rasm_rhino_pixels& buffer, auto pixels) -> std::expected<void, values::Rhino_error> {
    return layout(buffer, {channel.Width(), channel.Height()}, channel.PixelSize()).and_then([&](int stride) {
        return values::require(exchange(channel, buffer.region, stride, pixels), values::Rhino_error::declined);
    });
}

auto transfer_pixels(const IRhRdkRenderWindow::IChannel& channel, const rasm_rhino_pixels& buffer, std::span<std::uint8_t> pixels) -> std::expected<void, values::Rhino_error> {
    return values::present(dynamic_cast<const IRhRdkRenderWindow::IChannelEx*>(&channel), values::Rhino_error::mismatched).and_then([&](const IRhRdkRenderWindow::IChannelEx& held) {
        return transfer_pixels(held, buffer, pixels);
    });
}

auto transfer_pixels(IRhRdkRenderWindow& window, const rasm_rhino_pixels& buffer, auto pixels, const ON_UUID& id) -> std::expected<void, values::Rhino_error> {
    return use_channel(window, id, [&](IRhRdkRenderWindow::IChannelEx& held) { return transfer_pixels(held, buffer, pixels); });
}

}

auto layout(const rasm_rhino_pixels& buffer, ON_2iSize extent, unsigned int pixel_size) -> std::expected<int, values::Rhino_error> {
    const auto [left, top, width, height] = buffer.region;
    return values::all(values::require(!buffer.bottom_up, values::Rhino_error::unsupported),
        values::require(buffer.pixel_size == pixel_size && pixel_size != 0U, values::Rhino_error::mismatched),
        values::require(
            left >= 0 && top >= 0 && width > 0 && height > 0 && left <= extent.cx && top <= extent.cy && width <= extent.cx - left && height <= extent.cy - top, values::Rhino_error::out_of_range))
        .and_then([&] {
            const auto row = static_cast<std::size_t>(width) * pixel_size;
            const auto available = buffer.length >= row;
            return values::require(available && std::in_range<int>(buffer.stride) && buffer.stride >= row && static_cast<std::size_t>(height - 1) <= (buffer.length - row) / buffer.stride,
                values::Rhino_error::out_of_range)
                .transform([&] { return static_cast<int>(buffer.stride); });
        });
}

auto transfer_pixels(const IRhRdkPostEffectPipeline::IChannel& channel, const rasm_rhino_pixels& buffer, std::span<std::uint8_t> pixels) -> std::expected<void, values::Rhino_error> {
    return values::present(channel.CPU(), values::Rhino_error::unsupported).and_then([&](const IRhRdkRenderWindow::IChannelEx& cpu) { return transfer_pixels(cpu, buffer, pixels); });
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_channel_read(const rasm_rhino_channel_source* source, const rasm_rhino_pixels* pixels) noexcept {
    return values::boundary(
        [](const rasm_rhino_channel_source& from, const rasm_rhino_pixels& buffer) {
            return values::elements_of(static_cast<std::uint8_t*>(buffer.data), buffer.length).and_then([&](std::span<std::uint8_t> bytes) {
                return values::visit_enumerator(from.kind,
                    values::Overloaded{
                        [&](magic_enum::enum_constant<rasm_rhino_channel_source_kind_window>) {
                            return values::present(static_cast<IRhRdkRenderWindow*>(from.source), values::Rhino_error::invalid).and_then([&](IRhRdkRenderWindow& window) {
                                return transfer_pixels(window, buffer, bytes, std::bit_cast<ON_UUID>(from.channel));
                            });
                        },
                        [&](magic_enum::enum_constant<rasm_rhino_channel_source_kind_channel>) {
                            return values::present(static_cast<const IRhRdkRenderWindow::IChannel*>(from.source), values::Rhino_error::invalid)
                                .and_then([&](const IRhRdkRenderWindow::IChannel& channel) { return transfer_pixels(channel, buffer, bytes); });
                        },
                        [&](magic_enum::enum_constant<rasm_rhino_channel_source_kind_effect>) {
                            return values::present(static_cast<const IRhRdkPostEffectPipeline::IChannel*>(from.source), values::Rhino_error::invalid)
                                .and_then([&](const IRhRdkPostEffectPipeline::IChannel& channel) { return transfer_pixels(channel, buffer, bytes); });
                        }
                    });
            });
        },
        values::borrowed(source),
        values::borrowed(pixels));
}

extern "C" rasm_rhino_status rasm_rhino_channel_write(const rasm_rhino_channel_source* source, const rasm_rhino_pixels* pixels) noexcept {
    return values::boundary(
        [](const rasm_rhino_channel_source& into, const rasm_rhino_pixels& buffer) {
            return values::enumerator_of(into.kind)
                .and_then([](rasm_rhino_channel_source_kind kind) static { return values::require(kind == rasm_rhino_channel_source_kind_window, values::Rhino_error::unsupported); })
                .and_then([&] { return values::present(static_cast<IRhRdkRenderWindow*>(into.source), values::Rhino_error::invalid); })
                .and_then([&](IRhRdkRenderWindow& window) {
                    return values::elements_of(static_cast<const std::uint8_t*>(buffer.data), buffer.length).and_then([&](std::span<const std::uint8_t> bytes) {
                        return transfer_pixels(window, buffer, bytes, std::bit_cast<ON_UUID>(into.channel));
                    });
                });
        },
        values::borrowed(source),
        values::borrowed(pixels));
}

}
