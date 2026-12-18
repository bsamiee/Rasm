#include "graphics/denoising/denoiser.h"

#import <Metal/MTLBuffer.h>
#import <Metal/MTLCommandQueue.h>
#import <Metal/MTLDevice.h>
#import <Metal/MTLResource.h>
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
#include <string>
#include <string_view>
#include <utility>
#include <variant>

#include "graphics/denoising/errors.hpp"

namespace {

using graphics::denoising::Failure;

// --- [TYPES] ---------------------------------------------------------------------------

template <typename... Arms>
struct Overloaded : Arms... {
    using Arms::operator()...;
};

template <typename... Arms>
Overloaded(Arms...) -> Overloaded<Arms...>;

enum class Color_encoding : std::uint8_t { hdr_linear, ldr_linear, ldr_srgb };

// --- [MODELS] --------------------------------------------------------------------------

struct Pixel_format {
    std::size_t component;
    oidn::Format rgb;

    constexpr auto operator==(const Pixel_format&) const noexcept -> bool = default;
};

struct Extent {
    std::uint32_t width;
    std::uint32_t height;

    constexpr auto operator==(const Extent&) const noexcept -> bool = default;
};

struct Plane {
    void* _Nonnull buffer;
    std::size_t offset;
    std::size_t row_bytes;
    Pixel_format format;

    constexpr auto operator==(const Plane&) const noexcept -> bool = default;
};

struct Beauty_mode {
    Color_encoding encoding;
    bool clean_aux;

    constexpr auto operator==(const Beauty_mode&) const noexcept -> bool = default;
};

struct Lightmap_mode {
    bool directional;

    constexpr auto operator==(const Lightmap_mode&) const noexcept -> bool = default;
};

struct Albedo_mode {
    constexpr auto operator==(const Albedo_mode&) const noexcept -> bool = default;
};

struct Normal_mode {
    constexpr auto operator==(const Normal_mode&) const noexcept -> bool = default;
};

struct Settings {
    std::optional<float> input_scale;
    std::optional<int> memory_budget_mib;
    oidn::Quality quality;
    std::variant<Beauty_mode, Lightmap_mode, Albedo_mode, Normal_mode> mode;

    constexpr auto operator==(const Settings&) const noexcept -> bool = default;
};

struct Request {
    std::array<std::optional<Plane>, 4U> planes;
    Settings settings;
    Extent extent;
};

struct Filter_spec {
    const char* name;
    const char* primary;
    std::size_t slots;
};

struct Filter_setting {
    const char* name;
    std::variant<bool, int, float, oidn::Quality> value;
};

struct Binding {
    Plane plane;
    oidn::BufferRef storage;
};

struct Configuration {
    std::array<std::optional<Binding>, 4U> images{};
    Settings settings;
    Extent extent;
};

struct Lane {
    oidn::FilterRef filter{};
    std::optional<Configuration> configured{};
};

}

// --- [SERVICES] ------------------------------------------------------------------------

struct metal_denoiser {
    id<MTLDevice> metal_device;
    oidn::DeviceRef device;
    std::mutex mutex{};
    Lane beauty{};
    Lane lightmap{};
    Lane albedo{};
    Lane normal{};
    bool pending{};
};

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto invalid(std::string_view message) -> std::unexpected<Failure> { return std::unexpected{Failure{.status = metal_status_invalid, .message = std::string{message}}}; }

auto checked(oidn::DeviceRef& device) -> std::expected<void, Failure> {
    const char* message = nullptr;
    const auto error = device.getError(message);
    const auto status = [error] noexcept {
        switch (error) {
        case oidn::Error::None:
            return metal_status_done;
        case oidn::Error::InvalidArgument:
        case oidn::Error::InvalidOperation:
            return metal_status_invalid;
        case oidn::Error::UnsupportedHardware:
            return metal_status_unsupported;
        case oidn::Error::OutOfMemory:
            return metal_status_out_of_memory;
        case oidn::Error::Cancelled:
        case oidn::Error::Unknown:
            return metal_status_failed;
        }
        return metal_status_failed;
    }();
    return status == metal_status_done ? std::expected<void, Failure>{}
                                       : std::unexpected{Failure{.status = status, .message = std::string{message != nullptr && *message != '\0' ? message : "Open Image Denoise failed"}}};
}

constexpr auto format_of(metal_pixel_format format) noexcept -> std::optional<Pixel_format> {
    switch (format) {
    case metal_pixel_format_float4:
        return Pixel_format{.component = sizeof(float), .rgb = oidn::Format::Float3};
    case metal_pixel_format_half4:
        return Pixel_format{.component = sizeof(_Float16), .rgb = oidn::Format::Half3};
    }
    return std::nullopt;
}

constexpr auto quality_of(metal_denoise_quality quality) noexcept -> std::optional<oidn::Quality> {
    switch (quality) {
    case metal_denoise_quality_fast:
        return oidn::Quality::Fast;
    case metal_denoise_quality_balanced:
        return oidn::Quality::Balanced;
    case metal_denoise_quality_high:
        return oidn::Quality::High;
    }
    return std::nullopt;
}

auto settings_of(const metal_denoise_request& request) -> std::expected<Settings, Failure> {
    const auto quality = quality_of(request.quality);
    const auto decode_mode = [&](oidn::Quality decoded_quality) -> std::expected<Settings, Failure> {
        const auto build = [&](std::variant<Beauty_mode, Lightmap_mode, Albedo_mode, Normal_mode> mode) -> std::expected<Settings, Failure> {
            return Settings{
                .input_scale = request.input_scale > 0.0F ? std::optional{request.input_scale} : std::nullopt,
                .memory_budget_mib = request.memory_budget_mib > 0U ? std::optional{static_cast<int>(request.memory_budget_mib)} : std::nullopt,
                .quality = decoded_quality,
                .mode = mode
            };
        };
        const bool has_albedo = request.albedo.buffer != nullptr;
        const bool has_normal = request.normal.buffer != nullptr;
        const auto flags = std::uint32_t{request.flags};
        const auto auxiliary = [&](std::variant<Beauty_mode, Lightmap_mode, Albedo_mode, Normal_mode> mode) -> std::expected<Settings, Failure> {
            return flags != 0U                   ? invalid("unsupported flags for filter")
                   : has_albedo || has_normal    ? invalid("only beauty accepts guides")
                   : request.input_scale != 0.0F ? invalid("auxiliary filters do not take an input scale")
                                                 : build(mode);
        };
        switch (request.kind) {
        case metal_denoise_kind_beauty: {
            constexpr auto allowed = std::uint32_t{metal_denoise_flags_clean_aux} | metal_denoise_flags_ldr_srgb | metal_denoise_flags_ldr_linear;
            const bool srgb = (flags & metal_denoise_flags_ldr_srgb) != 0U;
            const bool linear = (flags & metal_denoise_flags_ldr_linear) != 0U;
            const bool clean_aux = (flags & metal_denoise_flags_clean_aux) != 0U;
            return (flags & ~allowed) != 0U    ? invalid("unsupported flags for filter")
                   : srgb && linear            ? invalid("conflicting LDR encoding flags")
                   : !has_albedo && has_normal ? invalid("normal guide requires albedo")
                   : !has_albedo && clean_aux  ? invalid("clean guides require albedo")
                                               : build(Beauty_mode{
                                                     .encoding = srgb ? Color_encoding::ldr_srgb : linear ? Color_encoding::ldr_linear : Color_encoding::hdr_linear,
                                                     .clean_aux = clean_aux
                                                 });
        }
        case metal_denoise_kind_lightmap:
            return (flags & ~std::uint32_t{metal_denoise_flags_directional}) != 0U ? invalid("unsupported flags for filter")
                   : has_albedo || has_normal                                      ? invalid("only beauty accepts guides")
                                                                                   : build(Lightmap_mode{.directional = (flags & metal_denoise_flags_directional) != 0U});
        case metal_denoise_kind_albedo:
            return auxiliary(Albedo_mode{});
        case metal_denoise_kind_normal:
            return auxiliary(Normal_mode{});
        }
        return invalid("unknown filter kind");
    };
    return request.reserved != 0U                                              ? invalid("reserved bits must be zero")
           : request.image.buffer == nullptr                                   ? invalid("missing input image")
           : request.width == 0U || request.height == 0U                       ? invalid("empty image")
           : !quality                                                          ? invalid("unknown filter quality")
           : !std::isfinite(request.input_scale) || request.input_scale < 0.0F ? invalid("input scale must be finite and nonnegative")
           : !std::in_range<int>(request.memory_budget_mib)                    ? invalid("scratch memory budget is out of range")
                                                                               : decode_mode(*quality);
}

auto plane_of(const metal_denoise_plane& plane, Extent extent, id<MTLDevice> device) -> std::expected<std::optional<Plane>, Failure> {
    const auto decode = [&] -> std::expected<std::optional<Plane>, Failure> {
        const auto format = format_of(plane.format);
        const auto layout = [&](Pixel_format pixel) -> std::expected<std::optional<Plane>, Failure> {
            const auto buffer = (__bridge id<MTLBuffer>)plane.buffer;
            const auto row = std::size_t{extent.width} * 4U * pixel.component;
            const auto stride = plane.row_bytes == 0U ? row : plane.row_bytes;
            const auto length = buffer.length;
            const bool supported_storage = buffer.storageMode == MTLStorageModeShared || buffer.storageMode == MTLStorageModePrivate;
            const bool fits = plane.byte_offset <= length && row <= length - plane.byte_offset && extent.height - 1U <= (length - plane.byte_offset - row) / stride;
            return buffer.device != device                                                       ? invalid("Metal buffer belongs to a different device")
                   : buffer.hazardTrackingMode != MTLHazardTrackingModeTracked                   ? invalid("Metal buffer requires tracked hazards")
                   : !supported_storage                                                          ? invalid("Metal buffer requires shared or private storage")
                   : plane.byte_offset % pixel.component != 0U || stride % pixel.component != 0U ? invalid("image offset and row stride must align to the scalar component")
                   : stride < row                                                                ? invalid("image row stride is smaller than its four-channel width")
                   : !fits ? invalid("Metal buffer is smaller than the requested four-channel image")
                           : std::expected<std::optional<Plane>, Failure>{
                                 Plane{.buffer = static_cast<void* _Nonnull>(plane.buffer), .offset = plane.byte_offset, .row_bytes = stride, .format = pixel}
                             };
        };
        return format ? layout(*format) : invalid("unknown image format");
    };
    return plane.buffer != nullptr                               ? decode()
           : plane.byte_offset != 0U || plane.row_bytes != 0U    ? invalid("image layout supplied without a Metal buffer")
                                                                 : std::expected<std::optional<Plane>, Failure>{};
}

auto request_of(const metal_denoise_request& request, id<MTLDevice> device) -> std::expected<Request, Failure> {
    return settings_of(request).and_then([&](const Settings& settings) -> std::expected<Request, Failure> {
        const Extent extent{.width = request.width, .height = request.height};
        const std::array raw{request.image, request.output, request.albedo, request.normal};
        return std::ranges::fold_left(
                   std::views::indices(raw.size()),
                   std::expected<std::array<std::optional<Plane>, 4U>, Failure>{},
                   [&](std::expected<std::array<std::optional<Plane>, 4U>, Failure> held, std::size_t slot) {
                       return std::move(held).and_then([&](std::array<std::optional<Plane>, 4U> decoded) {
                           return plane_of(raw[slot], extent, device).transform([&](const std::optional<Plane>& plane) {
                               decoded[slot] = slot == 1U ? plane.or_else([&] { return decoded[0]; }) : plane;
                               return decoded;
                           });
                       });
                   }
               )
            .transform([&](const std::array<std::optional<Plane>, 4U>& planes) { return Request{.planes = planes, .settings = settings, .extent = extent}; });
    });
}

constexpr auto spec_of(const std::variant<Beauty_mode, Lightmap_mode, Albedo_mode, Normal_mode>& mode) noexcept -> Filter_spec {
    return mode.visit(Overloaded{
        [](const Beauty_mode&) static noexcept { return Filter_spec{.name = "RT", .primary = "color", .slots = 4U}; },
        [](const Lightmap_mode&) static noexcept { return Filter_spec{.name = "RTLightmap", .primary = "color", .slots = 2U}; },
        [](const Albedo_mode&) static noexcept { return Filter_spec{.name = "RT", .primary = "albedo", .slots = 2U}; },
        [](const Normal_mode&) static noexcept { return Filter_spec{.name = "RT", .primary = "normal", .slots = 2U}; }
    });
}

auto lane_of(metal_denoiser& denoiser [[clang::lifetimebound]], const std::variant<Beauty_mode, Lightmap_mode, Albedo_mode, Normal_mode>& mode) noexcept -> Lane& {
    return mode.visit(Overloaded{
        [&denoiser](const Beauty_mode&) noexcept -> Lane& { return denoiser.beauty; },
        [&denoiser](const Lightmap_mode&) noexcept -> Lane& { return denoiser.lightmap; },
        [&denoiser](const Albedo_mode&) noexcept -> Lane& { return denoiser.albedo; },
        [&denoiser](const Normal_mode&) noexcept -> Lane& { return denoiser.normal; }
    });
}

auto filter_settings(const Settings& settings, const std::optional<Settings>& previous) noexcept -> std::array<std::optional<Filter_setting>, 6U> {
    const auto when = [](bool active, const char* name, auto value) static noexcept -> std::optional<Filter_setting> {
        return active ? std::optional{Filter_setting{.name = name, .value = value}} : std::nullopt;
    };
    const auto quality = when(!previous || previous->quality != settings.quality, "quality", settings.quality);
    const auto budget = when(!previous || previous->memory_budget_mib != settings.memory_budget_mib, "maxMemoryMB", settings.memory_budget_mib.value_or(-1));
    const auto scale = when(!previous || previous->input_scale != settings.input_scale, "inputScale", settings.input_scale.value_or(std::numeric_limits<float>::quiet_NaN()));
    const bool mode_changed = !previous || previous->mode != settings.mode;
    return settings.mode.visit(Overloaded{
        [&](const Beauty_mode& beauty) noexcept -> std::array<std::optional<Filter_setting>, 6U> {
            return {
                quality,
                budget,
                scale,
                when(mode_changed, "hdr", beauty.encoding == Color_encoding::hdr_linear),
                when(mode_changed, "srgb", beauty.encoding == Color_encoding::ldr_srgb),
                when(mode_changed, "cleanAux", beauty.clean_aux)
            };
        },
        [&](const Lightmap_mode& lightmap) noexcept -> std::array<std::optional<Filter_setting>, 6U> {
            return {quality, budget, scale, when(mode_changed, "directional", lightmap.directional), std::nullopt, std::nullopt};
        },
        [&](const Albedo_mode&) noexcept -> std::array<std::optional<Filter_setting>, 6U> { return {quality, budget, std::nullopt, std::nullopt, std::nullopt, std::nullopt}; },
        [&](const Normal_mode&) noexcept -> std::array<std::optional<Filter_setting>, 6U> { return {quality, budget, std::nullopt, std::nullopt, std::nullopt, std::nullopt}; }
    });
}

auto synchronize(metal_denoiser& denoiser) -> std::expected<void, Failure> {
    const auto drain = [&] {
        denoiser.device.sync();
        denoiser.pending = false;
        return checked(denoiser.device);
    };
    return denoiser.pending ? drain() : std::expected<void, Failure>{};
}

auto execute(metal_denoiser& denoiser, const Request& request) -> std::expected<void, Failure> {
    const Filter_spec spec = spec_of(request.settings.mode);
    Lane& lane = lane_of(denoiser, request.settings.mode);
    const auto open_filter = [&] -> std::expected<void, Failure> {
        lane.filter = denoiser.device.newFilter(spec.name);
        return checked(denoiser.device).and_then([&] -> std::expected<void, Failure> {
            return lane.filter ? std::expected<void, Failure>{} : std::unexpected{Failure{.status = metal_status_failed, .message = "Open Image Denoise could not create filter"}};
        });
    };
    const auto commit = [&] -> std::expected<void, Failure> {
        lane.filter.commit();
        return checked(denoiser.device);
    };
    const auto matches_plane = [](const std::optional<Plane>& plane, const std::optional<Binding>& binding) static noexcept {
        return binding.transform([](const Binding& held) static noexcept { return held.plane; }) == plane;
    };
    const auto bind = [&] -> std::expected<void, Failure> {
        const auto previous = std::exchange(lane.configured, std::nullopt);
        const std::array names{spec.primary, "output", "albedo", "normal"};
        const auto find_storage = [](std::span<const std::optional<Binding>> bindings, const void* address) static -> std::optional<oidn::BufferRef> {
            const auto found = std::ranges::find_if(bindings, [address](const std::optional<Binding>& binding) { return binding && binding->plane.buffer == address; });
            return found != bindings.end() ? found->transform([](const Binding& held) static { return held.storage; }) : std::nullopt;
        };
        const Configuration seed{.settings = request.settings, .extent = request.extent};
        return std::ranges::fold_left(
                   std::views::indices(spec.slots),
                   std::expected<Configuration, Failure>{seed},
                   [&](std::expected<Configuration, Failure> held, std::size_t slot) -> std::expected<Configuration, Failure> {
                       return std::move(held).and_then([&](Configuration next) -> std::expected<Configuration, Failure> {
                           const auto& plane = request.planes[slot];
                           auto prior = previous.and_then([slot](const Configuration& prior_config) { return prior_config.images[slot]; });
                           const auto reuse = [&] -> std::expected<Configuration, Failure> {
                               next.images[slot] = std::move(prior);
                               return std::move(next);
                           };
                           const auto remove = [&] -> std::expected<Configuration, Failure> {
                               lane.filter.unsetImage(names[slot]);
                               return checked(denoiser.device).transform([&] { return std::move(next); });
                           };
                           const auto attach = [&](const Plane& target) -> std::expected<Configuration, Failure> {
                               auto cached = find_storage(std::span{next.images}.first(slot), target.buffer).or_else([&] {
                                   return previous.and_then([&](const Configuration& prior_config) { return find_storage(prior_config.images, target.buffer); });
                               });
                               auto storage = cached ? std::move(*cached) : denoiser.device.newBuffer((__bridge id<MTLBuffer>)target.buffer);
                               const auto imported = storage ? std::expected<void, Failure>{} : checked(denoiser.device).and_then([] -> std::expected<void, Failure> {
                                   return std::unexpected{Failure{.status = metal_status_failed, .message = "Open Image Denoise could not import Metal buffer"}};
                               });
                               return imported.and_then([&] -> std::expected<Configuration, Failure> {
                                   lane.filter.setImage(
                                       names[slot], storage, target.format.rgb, request.extent.width, request.extent.height, target.offset, 4U * target.format.component, target.row_bytes);
                                   next.images[slot] = Binding{.plane = target, .storage = std::move(storage)};
                                   return checked(denoiser.device).transform([&] { return std::move(next); });
                               });
                           };
                           return previous && previous->extent == request.extent && matches_plane(plane, prior) ? reuse()
                                  : plane                                                                       ? attach(*plane)
                                  : previous && !prior                                                          ? std::expected<Configuration, Failure>{std::move(next)}
                                                                                                                : remove();
                       });
                   }
               )
            .and_then([&](Configuration built) -> std::expected<Configuration, Failure> {
                const auto prior_settings = previous.transform([](const Configuration& prior_config) static noexcept { return prior_config.settings; });
                std::ranges::for_each(filter_settings(request.settings, prior_settings) | std::views::join, [&](const Filter_setting& setting) {
                    setting.value.visit([&](const auto value) { lane.filter.set(setting.name, value); });
                });
                return checked(denoiser.device).and_then(commit).transform([&] { return std::move(built); });
            })
            .transform([&](Configuration built) { lane.configured.emplace(std::move(built)); });
    };
    const bool unchanged = lane.configured && lane.configured->extent == request.extent && lane.configured->settings == request.settings
                           && std::ranges::equal(request.planes, lane.configured->images, matches_plane);
    return (lane.filter ? std::expected<void, Failure>{} : open_filter()).and_then([&] { return unchanged ? commit() : bind(); }).and_then([&] {
        denoiser.pending = true;
        lane.filter.executeAsync();
        return checked(denoiser.device).or_else([&](Failure failure) -> std::expected<void, Failure> {
            return synchronize(denoiser).and_then([&] -> std::expected<void, Failure> { return std::unexpected{std::move(failure)}; });
        });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" uint64_t metal_denoiser_interface_digest() noexcept { return DENOISING_INTERFACE_DIGEST; }

extern "C" const char* metal_error_message_read(const metal_error* _Nullable error) noexcept { return error != nullptr ? error->message.c_str() : ""; }

extern "C" void metal_error_destroy(const metal_error* _Nullable error) noexcept {
    const std::unique_ptr<const metal_error> owned{error != &graphics::denoising::out_of_memory_error ? error : nullptr};
}

extern "C" metal_status metal_denoiser_create(
    uint64_t interface_digest, void* _Nullable command_queue, metal_denoiser* _Nullable* _Nullable denoiser, const metal_error* _Nullable* _Nullable error) noexcept {
    return graphics::denoising::boundary(graphics::denoising::borrowed(error), [&] -> std::expected<void, Failure> {
        std::ranges::fill(graphics::denoising::borrowed(denoiser), nullptr);
        const auto create = [&] -> std::expected<void, Failure> {
            const auto queue = (__bridge id<MTLCommandQueue>)command_queue;
            const id<MTLDevice> metal_device = queue.device;
            const auto open = [&] -> std::expected<void, Failure> {
                oidn::getError();
                auto device = oidn::newMetalDevice(queue);
                return checked(device)
                    .and_then([&] -> std::expected<void, Failure> {
                        return device ? std::expected<void, Failure>{} : std::unexpected{Failure{.status = metal_status_failed, .message = "Open Image Denoise could not create Metal device"}};
                    })
                    .and_then([&] {
                        device.commit();
                        return checked(device);
                    })
                    .transform([&] { *denoiser = std::make_unique<metal_denoiser>(metal_device, std::move(device)).release(); });
            };
            return metal_device == nil                           ? invalid("Metal command queue has no device")
                   : !oidn::isMetalDeviceSupported(metal_device) ? std::unexpected{Failure{.status = metal_status_unsupported, .message = "Open Image Denoise does not support this Metal device"}}
                                                                 : open();
        };
        return denoiser == nullptr                              ? invalid("missing denoiser output")
               : command_queue == nullptr                       ? invalid("missing Metal command queue")
               : interface_digest != DENOISING_INTERFACE_DIGEST ? invalid("denoiser interface mismatch")
                                                                : create();
    }).error_or(metal_status_done);
}

extern "C" void metal_denoiser_destroy(metal_denoiser* _Nullable denoiser) noexcept {
    const auto drained = graphics::denoising::contain([denoiser] {
        const std::unique_ptr<metal_denoiser> owned{denoiser};
        return owned ? synchronize(*owned) : std::expected<void, Failure>{};
    });
    std::ranges::for_each(graphics::denoising::refusal(drained), [](const Failure& failure) static noexcept {
        os_log_error(OS_LOG_DEFAULT, "Unable to synchronize the native denoiser (%u): %{public}s", std::to_underlying(failure.status), failure.message.c_str());
    });
}

extern "C" metal_status metal_denoiser_execute(metal_denoiser* _Nullable denoiser, const metal_denoise_request* _Nullable request, const metal_error* _Nullable* _Nullable error) noexcept {
    return graphics::denoising::boundary(graphics::denoising::borrowed(error), [&] -> std::expected<void, Failure> {
        const auto dispatch = [&] -> std::expected<void, Failure> {
            return request_of(*request, denoiser->metal_device).and_then([&](const Request& decoded) {
                const std::scoped_lock lock{denoiser->mutex};
                return execute(*denoiser, decoded);
            });
        };
        return denoiser == nullptr ? invalid("missing denoiser") : request == nullptr ? invalid("missing denoise request") : dispatch();
    }).error_or(metal_status_done);
}

extern "C" metal_status metal_denoiser_sync(metal_denoiser* _Nullable denoiser, const metal_error* _Nullable* _Nullable error) noexcept {
    return graphics::denoising::boundary(graphics::denoising::borrowed(error), [&] -> std::expected<void, Failure> {
        const auto synchronized = [denoiser] {
            const std::scoped_lock lock{denoiser->mutex};
            return synchronize(*denoiser);
        };
        return denoiser == nullptr ? invalid("missing denoiser") : synchronized();
    }).error_or(metal_status_done);
}
