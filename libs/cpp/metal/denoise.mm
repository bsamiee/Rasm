#import <Metal/Metal.h>
#include <OpenImageDenoise/oidn.hpp>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <utility>
#include <vector>

#include "metal/bridge.h"
#include "metal/status.hpp"

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::size_t filter_cache_capacity = 16U;
constexpr std::size_t pixel_byte_stride = 4U * sizeof(float);
constexpr RasmMetalDenoiseFlags all_denoise_flags = static_cast<RasmMetalDenoiseFlags>(RasmMetalDenoiseFlagBitsHdr) | static_cast<RasmMetalDenoiseFlags>(RasmMetalDenoiseFlagBitsCleanAux)
                                                    | static_cast<RasmMetalDenoiseFlags>(RasmMetalDenoiseFlagBitsDirectional);

// --- [MODELS] --------------------------------------------------------------------------

struct FilterKey {
    std::uint32_t width;
    std::uint32_t height;
    RasmMetalDenoiseKind kind;
    RasmMetalDenoiseQuality quality;
    RasmMetalDenoiseFlags flags;
    std::uint8_t has_albedo;
    std::uint8_t has_normal;
    std::uint8_t pad0{};
    std::uint8_t pad1{};

    friend auto operator==(const FilterKey&, const FilterKey&) -> bool = default;
};

struct CachedFilter {
    oidn::FilterRef filter;
    FilterKey key;
};

struct DenoiseBuffers {
    oidn::BufferRef color;
    oidn::BufferRef output;
    oidn::BufferRef albedo;
    oidn::BufferRef normal;
};

struct ProgressBridge {
    RasmMetalProgressCallback callback;
    void* _Nullable context;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto has_flag(RasmMetalDenoiseFlags flags, RasmMetalDenoiseFlagBits bit) noexcept -> bool { return (flags & static_cast<RasmMetalDenoiseFlags>(bit)) != 0U; }

constexpr auto refusal_of(oidn::Error error) noexcept -> std::expected<void, rasm::metal::Refusal> {
    switch (error) {
    case oidn::Error::None:
        return {};
    case oidn::Error::Cancelled:
        return std::unexpected{rasm::metal::Refusal::Cancelled};
    case oidn::Error::OutOfMemory:
        return std::unexpected{rasm::metal::Refusal::OutOfMemory};
    case oidn::Error::InvalidArgument:
    case oidn::Error::InvalidOperation:
        return std::unexpected{rasm::metal::Refusal::Invalid};
    case oidn::Error::UnsupportedHardware:
        return std::unexpected{rasm::metal::Refusal::Unsupported};
    case oidn::Error::Unknown:
        return std::unexpected{rasm::metal::Refusal::Declined};
    }
    rasm::metal::unreachable_enumerator();
}

constexpr auto quality_of(RasmMetalDenoiseQuality quality) noexcept -> oidn::Quality {
    switch (quality) {
    case RasmMetalDenoiseQualityDefault:
        return oidn::Quality::Default;
    case RasmMetalDenoiseQualityFast:
        return oidn::Quality::Fast;
    case RasmMetalDenoiseQualityBalanced:
        return oidn::Quality::Balanced;
    case RasmMetalDenoiseQualityHigh:
        return oidn::Quality::High;
    }
    rasm::metal::unreachable_enumerator();
}

auto new_filter(const oidn::DeviceRef& device, RasmMetalDenoiseKind kind) noexcept -> oidn::FilterRef {
    switch (kind) {
    case RasmMetalDenoiseKindBeauty:
    case RasmMetalDenoiseKindAlbedo:
    case RasmMetalDenoiseKindNormal:
        return device.newFilter("RT");
    case RasmMetalDenoiseKindLightmap:
        return device.newFilter("RTLightmap");
    }
    rasm::metal::unreachable_enumerator();
}

auto bind_primary(oidn::FilterRef& filter, RasmMetalDenoiseKind kind, const oidn::BufferRef& color, std::size_t width, std::size_t height, std::size_t row_stride) noexcept -> void {
    switch (kind) {
    case RasmMetalDenoiseKindBeauty:
    case RasmMetalDenoiseKindLightmap:
        filter.setImage("color", color, oidn::Format::Float3, width, height, 0U, pixel_byte_stride, row_stride);
        return;
    case RasmMetalDenoiseKindAlbedo:
        filter.setImage("albedo", color, oidn::Format::Float3, width, height, 0U, pixel_byte_stride, row_stride);
        return;
    case RasmMetalDenoiseKindNormal:
        filter.setImage("normal", color, oidn::Format::Float3, width, height, 0U, pixel_byte_stride, row_stride);
        return;
    }
    rasm::metal::unreachable_enumerator();
}

auto unbind_primary(oidn::FilterRef& filter, RasmMetalDenoiseKind kind) noexcept -> void {
    switch (kind) {
    case RasmMetalDenoiseKindBeauty:
    case RasmMetalDenoiseKindLightmap:
        filter.unsetImage("color");
        return;
    case RasmMetalDenoiseKindAlbedo:
        filter.unsetImage("albedo");
        return;
    case RasmMetalDenoiseKindNormal:
        filter.unsetImage("normal");
        return;
    }
    rasm::metal::unreachable_enumerator();
}

auto required_bytes(std::uint32_t width, std::uint32_t height) noexcept -> std::expected<std::size_t, rasm::metal::Refusal> {
    if (width == 0U || height == 0U) {
        return std::unexpected{rasm::metal::Refusal::Invalid};
    }
    const std::size_t pixels = static_cast<std::size_t>(width) * static_cast<std::size_t>(height);
    if (pixels > std::numeric_limits<std::size_t>::max() / pixel_byte_stride) {
        return std::unexpected{rasm::metal::Refusal::Invalid};
    }
    return pixels * pixel_byte_stride;
}

auto validate_request(const RasmMetalDenoiseRequest& request) noexcept -> std::expected<std::size_t, rasm::metal::Refusal> {
    const bool valid_enums = magic_enum::enum_contains(request.kind) && magic_enum::enum_contains(request.quality);
    const bool valid_flags = (request.flags & ~all_denoise_flags) == 0U && request.reserved == 0U;
    const bool valid_guides = request.kind == RasmMetalDenoiseKindBeauty || (request.albedo_buffer == nullptr && request.normal_buffer == nullptr);
    return rasm::metal::require(valid_enums && valid_flags && valid_guides, rasm::metal::Refusal::Invalid).and_then([&] { return required_bytes(request.width, request.height); });
}

auto fits_metal_buffer(const id<MTLBuffer> buffer, std::size_t bytes) noexcept -> bool { return buffer == nil || buffer.length >= bytes; }

}

// --- [SERVICES] ------------------------------------------------------------------------

struct RasmMetalDenoiser {
public:
    explicit RasmMetalDenoiser(oidn::DeviceRef device) noexcept
        : device_{std::move(device)} {
        filters_.reserve(filter_cache_capacity);
    }

    auto execute(const RasmMetalDenoiseRequest& request) noexcept -> std::expected<void, rasm::metal::Refusal> {
        return validate_request(request).and_then([&](std::size_t bytes) { return wrap_buffers(request, bytes); }).and_then([&](const DenoiseBuffers& buffers) { return run(request, buffers); });
    }

private:
    oidn::DeviceRef device_;
    std::vector<CachedFilter> filters_;

    auto status() noexcept -> std::expected<void, rasm::metal::Refusal> { return refusal_of(device_.getError()); }

    auto wrap_buffers(const RasmMetalDenoiseRequest& request, std::size_t bytes) noexcept -> std::expected<DenoiseBuffers, rasm::metal::Refusal> {
        const auto color_mtl = (__bridge id<MTLBuffer>)request.color_buffer;
        const auto output_mtl = (__bridge id<MTLBuffer>)request.output_buffer;
        const id<MTLBuffer> albedo_mtl = request.albedo_buffer != nullptr ? (__bridge id<MTLBuffer>)request.albedo_buffer : nil;
        const id<MTLBuffer> normal_mtl = request.normal_buffer != nullptr ? (__bridge id<MTLBuffer>)request.normal_buffer : nil;
        if (color_mtl.length < bytes || output_mtl.length < bytes || !fits_metal_buffer(albedo_mtl, bytes) || !fits_metal_buffer(normal_mtl, bytes)) {
            return std::unexpected{rasm::metal::Refusal::Invalid};
        }
        oidn::BufferRef color = device_.newBuffer(color_mtl);
        oidn::BufferRef output = request.output_buffer == request.color_buffer ? color : device_.newBuffer(output_mtl);
        oidn::BufferRef albedo = albedo_mtl != nil ? device_.newBuffer(albedo_mtl) : oidn::BufferRef{};
        oidn::BufferRef normal = normal_mtl != nil ? device_.newBuffer(normal_mtl) : oidn::BufferRef{};
        const bool ok = color && output && (albedo_mtl == nil || albedo) && (normal_mtl == nil || normal);
        if (!ok) {
            const auto checked = status();
            return std::unexpected{checked ? rasm::metal::Refusal::Declined : checked.error()};
        }
        return DenoiseBuffers{.color = std::move(color), .output = std::move(output), .albedo = std::move(albedo), .normal = std::move(normal)};
    }

    auto acquire_filter(const FilterKey& key) noexcept -> std::expected<std::reference_wrapper<oidn::FilterRef>, rasm::metal::Refusal> {
        const auto existing = std::ranges::find(filters_, key, &CachedFilter::key);
        if (existing != filters_.end()) {
            std::ranges::rotate(filters_.begin(), existing, std::next(existing));
            return std::ref(filters_.front().filter);
        }
        oidn::FilterRef created = new_filter(device_, key.kind);
        if (!created) {
            const auto checked = status();
            return std::unexpected{checked ? rasm::metal::Refusal::Declined : checked.error()};
        }
        configure_filter(created, key);
        if (filters_.size() == filter_cache_capacity) {
            filters_.pop_back();
        }
        filters_.insert(filters_.begin(), CachedFilter{.filter = std::move(created), .key = key});
        return std::ref(filters_.front().filter);
    }

    static auto configure_filter(oidn::FilterRef& filter, const FilterKey& key) noexcept -> void {
        switch (key.kind) {
        case RasmMetalDenoiseKindBeauty:
            filter.set("hdr", has_flag(key.flags, RasmMetalDenoiseFlagBitsHdr));
            if (key.has_albedo != 0U || key.has_normal != 0U) {
                filter.set("cleanAux", has_flag(key.flags, RasmMetalDenoiseFlagBitsCleanAux));
            }
            break;
        case RasmMetalDenoiseKindLightmap:
            filter.set("directional", has_flag(key.flags, RasmMetalDenoiseFlagBitsDirectional));
            break;
        case RasmMetalDenoiseKindAlbedo:
        case RasmMetalDenoiseKindNormal:
            break;
        }
        filter.set("quality", quality_of(key.quality));
    }

    auto run(const RasmMetalDenoiseRequest& request, const DenoiseBuffers& buffers) noexcept -> std::expected<void, rasm::metal::Refusal> {
        const FilterKey key{
            .width = request.width,
            .height = request.height,
            .kind = request.kind,
            .quality = request.quality,
            .flags = request.flags,
            .has_albedo = static_cast<std::uint8_t>(buffers.albedo ? 1U : 0U),
            .has_normal = static_cast<std::uint8_t>(buffers.normal ? 1U : 0U),
        };
        return acquire_filter(key).and_then([&](std::reference_wrapper<oidn::FilterRef> held) -> std::expected<void, rasm::metal::Refusal> {
            oidn::FilterRef& filter = held.get();
            const std::size_t width = request.width;
            const std::size_t height = request.height;
            const std::size_t row_stride = width * pixel_byte_stride;
            ProgressBridge bridge{.callback = request.progress, .context = request.progress_context};

            bool evict = false;
            const auto purge = boost::scope::make_scope_exit([&] noexcept {
                if (evict) {
                    filters_.erase(filters_.begin());
                }
            });
            const auto unbind = boost::scope::make_scope_exit([&] noexcept {
                filter.setProgressMonitorFunction(nullptr, nullptr);
                unbind_primary(filter, request.kind);
                filter.unsetImage("output");
                if (buffers.albedo) {
                    filter.unsetImage("albedo");
                }
                if (buffers.normal) {
                    filter.unsetImage("normal");
                }
            });

            bind_primary(filter, request.kind, buffers.color, width, height, row_stride);
            if (buffers.albedo) {
                filter.setImage("albedo", buffers.albedo, oidn::Format::Float3, width, height, 0U, pixel_byte_stride, row_stride);
            }
            if (buffers.normal) {
                filter.setImage("normal", buffers.normal, oidn::Format::Float3, width, height, 0U, pixel_byte_stride, row_stride);
            }
            filter.setImage("output", buffers.output, oidn::Format::Float3, width, height, 0U, pixel_byte_stride, row_stride);
            if (request.progress != nullptr) {
                filter.setProgressMonitorFunction(
                    [](void* user_ptr, double progress) noexcept -> bool {
                        const auto& active = *static_cast<const ProgressBridge*>(user_ptr);
                        return active.callback(active.context, progress) != 0U;
                    },
                    &bridge);
            }
            filter.commit();
            const auto committed = status();
            if (!committed) {
                evict = true;
                return std::unexpected{committed.error()};
            }
            filter.execute();
            return status();
        });
    }
};

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmMetalStatus rasm_metal_denoiser_create(uint64_t interface_digest, void* command_queue, RasmMetalDenoiser* _Nullable* _Nonnull denoiser) noexcept {
    if (interface_digest != RASM_METAL_INTERFACE_DIGEST) {
        return RasmMetalStatusInvalid;
    }
    const auto queue = (__bridge id<MTLCommandQueue>)command_queue;
    if (!oidn::isMetalDeviceSupported(queue.device)) {
        return RasmMetalStatusUnsupported;
    }
    oidn::DeviceRef device = oidn::newMetalDevice(queue);
    if (!device) {
        const auto global_error = refusal_of(oidn::getError());
        return global_error ? RasmMetalStatusDeclined : rasm::metal::status_of(global_error);
    }
    device.commit();
    if (const auto committed = refusal_of(device.getError()); !committed) {
        return rasm::metal::status_of(committed);
    }
    auto owned = std::make_unique<RasmMetalDenoiser>(std::move(device));
    *denoiser = owned.release();
    return RasmMetalStatusDone;
}

extern "C" void rasm_metal_denoiser_destroy(RasmMetalDenoiser* denoiser) noexcept { const std::unique_ptr<RasmMetalDenoiser> owned{denoiser}; }

extern "C" RasmMetalStatus rasm_metal_denoiser_execute(RasmMetalDenoiser* denoiser, const RasmMetalDenoiseRequest* request) noexcept { return rasm::metal::status_of(denoiser->execute(*request)); }
