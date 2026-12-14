#include "graphics/denoising/denoiser.h"

#import <Metal/MTLBuffer.h>
#import <Metal/MTLCommandQueue.h>
#include <OpenImageDenoise/oidn.hpp>
#include <os/log.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <span>
#include <utility>

#include "graphics/denoising/errors.hpp"

namespace {

using graphics::denoising::Failure;

// --- [MODELS] --------------------------------------------------------------------------

template <typename Key, typename Value>
struct Row {
    Key key;
    Value value;
};

struct Pixel_layout {
    oidn::Format format;
    std::size_t stride;
};

struct Filter_option {
    const char* _Nonnull name;
    rasm_metal_denoise_flags flag;
    bool when;
};

struct Filter_kind {
    const char* _Nonnull type;
    const char* _Nonnull primary;
    std::span<const Filter_option> options;
    bool scaled;
    bool guided;
};

struct Filter_shape {
    std::uint32_t width;
    std::uint32_t height;
    rasm_metal_pixel_format format;
    rasm_metal_denoise_quality quality;
    rasm_metal_denoise_flags flags;
    bool albedo;
    bool normal;

    auto operator==(const Filter_shape&) const -> bool = default;
};

struct Denoise_job {
    std::array<id<MTLBuffer> _Nullable, 4> images;
    Filter_shape shape;
    Filter_kind kind;
    std::size_t lane;
    Pixel_layout layout;
    oidn::Quality quality;
    float input_scale;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array statuses{
    Row{.key = oidn::Error::None, .value = rasm_metal_status_done},
    Row{.key = oidn::Error::OutOfMemory, .value = rasm_metal_status_out_of_memory},
    Row{.key = oidn::Error::InvalidArgument, .value = rasm_metal_status_invalid},
    Row{.key = oidn::Error::InvalidOperation, .value = rasm_metal_status_invalid},
    Row{.key = oidn::Error::UnsupportedHardware, .value = rasm_metal_status_unsupported},
};

constexpr std::array qualities{
    Row{.key = rasm_metal_denoise_quality_fast, .value = oidn::Quality::Fast},
    Row{.key = rasm_metal_denoise_quality_balanced, .value = oidn::Quality::Balanced},
    Row{.key = rasm_metal_denoise_quality_high, .value = oidn::Quality::High},
};

constexpr std::array pixel_layouts{
    Row{.key = rasm_metal_pixel_format_float4, .value = Pixel_layout{.format = oidn::Format::Float3, .stride = 4U * sizeof(float)}},
    Row{.key = rasm_metal_pixel_format_half4, .value = Pixel_layout{.format = oidn::Format::Half3, .stride = 4U * sizeof(std::uint16_t)}},
};

constexpr std::array beauty_options{
    Filter_option{.name = "hdr", .flag = rasm_metal_denoise_flags_ldr_srgb, .when = false},
    Filter_option{.name = "srgb", .flag = rasm_metal_denoise_flags_ldr_srgb, .when = true},
    Filter_option{.name = "cleanAux", .flag = rasm_metal_denoise_flags_clean_aux, .when = true},
};

constexpr std::array lightmap_options{Filter_option{.name = "directional", .flag = rasm_metal_denoise_flags_directional, .when = true}};

constexpr std::array kinds{
    Row{.key = rasm_metal_denoise_kind_beauty, .value = Filter_kind{.type = "RT", .primary = "color", .options = beauty_options, .scaled = true, .guided = true}},
    Row{.key = rasm_metal_denoise_kind_lightmap, .value = Filter_kind{.type = "RTLightmap", .primary = "color", .options = lightmap_options, .scaled = true, .guided = false}},
    Row{.key = rasm_metal_denoise_kind_albedo, .value = Filter_kind{.type = "RT", .primary = "albedo", .options = {}, .scaled = false, .guided = false}},
    Row{.key = rasm_metal_denoise_kind_normal, .value = Filter_kind{.type = "RT", .primary = "normal", .options = {}, .scaled = false, .guided = false}},
};

static_assert(std::ranges::equal(kinds, std::views::indices(kinds.size()), {}, [](const auto& row) static { return std::to_underlying(row.key); }));

}

// --- [SERVICES] ------------------------------------------------------------------------

struct rasm_metal_denoiser {
    struct Lane {
        std::optional<oidn::FilterRef> filter;
        std::optional<Filter_shape> committed{};
        bool used{};
    };

    oidn::DeviceRef device;
    std::mutex mutex{};
    std::array<Lane, kinds.size()> lanes{};
    bool pending{};
    std::optional<Failure> deferred_failure{};

    explicit rasm_metal_denoiser(oidn::DeviceRef device_in)
        : device(std::move(device_in)) {}
};

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Key, typename Value, std::size_t Count>
constexpr auto value_of(const std::array<Row<Key, Value>, Count>& rows, Key key) noexcept -> std::optional<Value> {
    const auto found = std::ranges::find(rows, key, &Row<Key, Value>::key);
    return found != rows.end() ? std::optional{found->value} : std::nullopt;
}

constexpr auto has_flag(std::uint32_t flags, rasm_metal_denoise_flags bit) noexcept -> bool { return (flags & bit) != 0U; }

constexpr auto accepts(const Filter_kind& kind, const rasm_metal_denoise_request& request) noexcept -> bool {
    const auto options = std::ranges::fold_left(kind.options, 0U, [](std::uint32_t held, const Filter_option& option) static { return held | option.flag; });
    const bool guided = request.albedo_buffer != nullptr || request.normal_buffer != nullptr || has_flag(request.flags, rasm_metal_denoise_flags_clean_aux);
    return (request.flags & ~options) == 0U && (kind.scaled || request.input_scale == 0.0F) && (!guided || (kind.guided && request.albedo_buffer != nullptr));
}

auto check_device(oidn::DeviceRef& device) -> std::expected<void, Failure> {
    const char* message = nullptr;
    const auto error = device.getError(message);
    return error == oidn::Error::None ? std::expected<void, Failure>{}
                                      : std::unexpected{graphics::denoising::described_failure(value_of(statuses, error).value_or(rasm_metal_status_failed), message != nullptr ? message : "")};
}

auto decode_request(const rasm_metal_denoise_request& request) -> std::expected<Denoise_job, Failure> {
    const auto layout = value_of(pixel_layouts, request.format);
    const auto quality = value_of(qualities, request.quality);
    const auto kind = value_of(kinds, request.kind);
    const auto image = (__bridge id<MTLBuffer>)request.image_buffer;
    const std::array<id<MTLBuffer> _Nullable, 4> images{
        image,
        request.output_buffer != nullptr ? (__bridge id<MTLBuffer>)request.output_buffer : image,
        (__bridge id<MTLBuffer>)request.albedo_buffer,
        (__bridge id<MTLBuffer>)request.normal_buffer,
    };
    const auto holds_extent = [&](id<MTLBuffer> _Nullable buffer) { return buffer == nil || buffer.length / layout->stride / request.height >= request.width; };
    const bool valid = image != nil && layout && quality && kind && request.reserved == 0U && request.width != 0U && request.height != 0U && std::isfinite(request.input_scale)
                       && request.input_scale >= 0.0F && accepts(*kind, request) && std::ranges::all_of(images, holds_extent);
    return valid ? std::expected<Denoise_job, Failure>{Denoise_job{
                       .images = images,
                       .shape =
                           {
                               .width = request.width,
                               .height = request.height,
                               .format = request.format,
                               .quality = request.quality,
                               .flags = request.flags,
                               .albedo = images[2] != nil,
                               .normal = images[3] != nil,
                           },
                       .kind = *kind,
                       .lane = std::to_underlying(request.kind),
                       .layout = *layout,
                       .quality = *quality,
                       .input_scale = request.input_scale > 0.0F ? request.input_scale : std::numeric_limits<float>::quiet_NaN(),
                   }}
                 : std::unexpected{Failure{.status = rasm_metal_status_invalid}};
}

auto wait_for_filters(rasm_metal_denoiser& denoiser) -> std::expected<void, Failure> {
    denoiser.device.sync();
    denoiser.pending = false;
    return check_device(denoiser.device);
}

auto settle(rasm_metal_denoiser& denoiser, bool reshaped) -> void {
    auto previous = reshaped && denoiser.pending ? wait_for_filters(denoiser) : std::expected<void, Failure>{};
    denoiser.deferred_failure = std::move(denoiser.deferred_failure).or_else([&] -> std::optional<Failure> { return previous ? std::nullopt : std::optional{std::move(previous).error()}; });
}

auto configure(const oidn::DeviceRef& device, oidn::FilterRef& filter, const Denoise_job& job) -> void {
    const std::array channels{job.kind.primary, "output", "albedo", "normal"};
    std::ranges::for_each(std::views::zip(channels, job.images) | std::views::take(job.kind.guided ? 4 : 2), [&](const auto& bound) {
        const auto& [channel, buffer] = bound;
        buffer != nil ? filter.setImage(channel, device.newBuffer(static_cast<id<MTLBuffer> _Nonnull>(buffer)), job.layout.format, job.shape.width, job.shape.height, 0U, job.layout.stride)
                      : filter.unsetImage(channel);
    });
    std::ranges::for_each(job.kind.options, [&](const Filter_option& option) { filter.set(option.name, has_flag(job.shape.flags, option.flag) == option.when); });
    filter.set("inputScale", job.input_scale);
    filter.set("quality", job.quality);
}

auto commit_filter(rasm_metal_denoiser& denoiser, rasm_metal_denoiser::Lane& lane, const Denoise_job& job) -> std::expected<void, Failure> {
    settle(denoiser, std::exchange(lane.committed, std::nullopt) != job.shape);
    auto& filter = lane.filter ? *lane.filter : lane.filter.emplace(denoiser.device.newFilter(job.kind.type));
    configure(denoiser.device, filter, job);
    filter.commit();
    return check_device(denoiser.device).transform([&] { lane.committed = job.shape; });
}

auto make_denoiser(id<MTLCommandQueue> queue) -> std::expected<std::unique_ptr<rasm_metal_denoiser>, Failure> {
    oidn::getError();
    oidn::DeviceRef device = oidn::newMetalDevice(queue);
    device.commit();
    return check_device(device).transform([&] { return std::make_unique<rasm_metal_denoiser>(std::move(device)); });
}

auto synchronize(rasm_metal_denoiser& denoiser) -> std::expected<void, Failure> {
    const std::scoped_lock lock{denoiser.mutex};
    auto current = wait_for_filters(denoiser);
    std::ranges::for_each(denoiser.lanes, [](rasm_metal_denoiser::Lane& lane) static { lane.used ? static_cast<void>(lane.used = false) : static_cast<void>(lane = {}); });
    auto previous = std::exchange(denoiser.deferred_failure, std::nullopt);
    return previous ? std::unexpected{std::move(*previous)} : std::move(current);
}

auto log_failure(const std::expected<void, Failure>& synchronized) noexcept -> void {
    const auto log = [](const Failure& failure) static {
        os_log_error(OS_LOG_DEFAULT, "Unable to synchronize the native denoiser (%u): %{public}s", std::to_underlying(failure.status), failure.message.c_str());
    };
    const auto failure = synchronized ? std::nullopt : std::optional<const Failure&>{synchronized.error()};
    std::ranges::for_each(failure, log);
}

auto submit(rasm_metal_denoiser& denoiser, rasm_metal_denoiser::Lane& lane) -> std::expected<void, Failure> {
    denoiser.pending = true;
    lane.used = true;
    lane.filter->executeAsync();
    return check_device(denoiser.device).or_else([&](Failure failure) -> std::expected<void, Failure> {
        log_failure(wait_for_filters(denoiser));
        return std::unexpected{std::move(failure)};
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" uint64_t rasm_metal_denoiser_interface_digest() noexcept { return RASM_DENOISING_INTERFACE_DIGEST; }

extern "C" const char* rasm_metal_error_message_read(const rasm_metal_error* _Nullable error) noexcept { return error != nullptr ? error->message.c_str() : ""; }

extern "C" void rasm_metal_error_destroy(const rasm_metal_error* _Nullable error) noexcept { const std::unique_ptr<const rasm_metal_error> owned{error != nullptr && error->owned ? error : nullptr}; }

extern "C" rasm_metal_status rasm_metal_denoiser_create(
    uint64_t interface_digest, void* _Nullable command_queue, rasm_metal_denoiser* _Nullable* _Nullable denoiser, const rasm_metal_error* _Nullable* _Nullable error) noexcept {
    return graphics::denoising::boundary(graphics::denoising::borrowed(error), [&] -> std::expected<void, Failure> {
        std::ranges::fill(graphics::denoising::borrowed(denoiser), nullptr);
        return denoiser == nullptr || command_queue == nullptr || interface_digest != RASM_DENOISING_INTERFACE_DIGEST
                   ? std::unexpected{Failure{.status = rasm_metal_status_invalid}}
                   : make_denoiser((__bridge id<MTLCommandQueue>)command_queue).transform([&](auto device) { *denoiser = device.release(); });
    }).error_or(rasm_metal_status_done);
}

extern "C" void rasm_metal_denoiser_destroy(rasm_metal_denoiser* _Nullable denoiser) noexcept {
    log_failure(graphics::denoising::contain([denoiser] {
        const std::unique_ptr<rasm_metal_denoiser> owned{denoiser};
        return owned ? synchronize(*owned) : std::expected<void, Failure>{};
    }));
}

extern "C" rasm_metal_status rasm_metal_denoiser_execute(
    rasm_metal_denoiser* _Nullable denoiser, const rasm_metal_denoise_request* _Nullable request, const rasm_metal_error* _Nullable* _Nullable error) noexcept {
    return graphics::denoising::boundary(graphics::denoising::borrowed(error), [&] -> std::expected<void, Failure> {
        return denoiser == nullptr || request == nullptr ? std::unexpected{Failure{.status = rasm_metal_status_invalid}} : decode_request(*request).and_then([&](const Denoise_job& job) {
            const std::scoped_lock lock{denoiser->mutex};
            auto& lane = denoiser->lanes[job.lane];
            return commit_filter(*denoiser, lane, job).and_then([&] { return submit(*denoiser, lane); });
        });
    }).error_or(rasm_metal_status_done);
}

extern "C" rasm_metal_status rasm_metal_denoiser_sync(rasm_metal_denoiser* _Nullable denoiser, const rasm_metal_error* _Nullable* _Nullable error) noexcept {
    return graphics::denoising::boundary(graphics::denoising::borrowed(error), [&] -> std::expected<void, Failure> {
        return denoiser == nullptr ? std::unexpected{Failure{.status = rasm_metal_status_invalid}} : synchronize(*denoiser);
    }).error_or(rasm_metal_status_done);
}
