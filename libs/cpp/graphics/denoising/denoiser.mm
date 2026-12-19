#include "graphics/denoising/denoiser.h"

#import <Metal/MTLBuffer.h>
#import <Metal/MTLCommandQueue.h>
#include <OpenImageDenoise/oidn.hpp>
#include <os/log.h>
#include <simd/vector_make.h>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <string>
#include <string_view>
#include <tuple>
#include <type_traits>
#include <utility>
#include <variant>

#include "graphics/denoising/errors.hpp"

namespace {

using graphics::denoising::failure;

// --- [ERRORS] --------------------------------------------------------------------------

constexpr auto invalid = std::bind_back(failure, metal_status_invalid);

auto outcome(oidn::DeviceRef& device) -> std::expected<void, metal_error> {
    const char* message = nullptr;
    const auto error = device.getError(message);
    const auto reported = [&](metal_status status) { return failure(message != nullptr && *message != '\0' ? message : "Open Image Denoise failed", status); };
    switch (error) {
    case oidn::Error::None:
        return {};
    case oidn::Error::InvalidArgument:
    case oidn::Error::InvalidOperation:
        return reported(metal_status_invalid);
    case oidn::Error::UnsupportedHardware:
        return reported(metal_status_unsupported);
    case oidn::Error::OutOfMemory:
        return reported(metal_status_out_of_memory);
    case oidn::Error::Cancelled:
    case oidn::Error::Unknown:
        return reported(metal_status_failed);
    }
    return reported(metal_status_failed);
}

auto acquired(oidn::DeviceRef& device, const auto& resource, std::string_view message) -> std::expected<void, metal_error> {
    return outcome(device).and_then([&] { return resource ? std::expected<void, metal_error>{} : failure(std::string{message}); });
}

auto each_slot(std::ranges::input_range auto&& slots, std::invocable<std::size_t> auto step) -> std::expected<void, metal_error> {
    return std::ranges::fold_left(
        std::forward<decltype(slots)>(slots), std::expected<void, metal_error>{}, [&](auto result, std::size_t slot) { return std::move(result).and_then([&] { return std::invoke(step, slot); }); });
}

// --- [IMAGES] --------------------------------------------------------------------------

struct Extent {
    std::uint32_t width;
    std::uint32_t height;

    auto operator==(const Extent&) const -> bool = default;
};

struct Plane {
    id<MTLBuffer> buffer;
    std::size_t offset;
    std::size_t row_bytes;
    std::size_t pixel_bytes;
    oidn::Format format;

    auto operator==(const Plane&) const -> bool = default;
};

constexpr std::array planes{&metal_denoise_request::image, &metal_denoise_request::output, &metal_denoise_request::albedo, &metal_denoise_request::normal};

auto plane_of(const metal_denoise_plane& plane, Extent extent) -> std::expected<Plane, metal_error> {
    const auto layout = [&]<typename Pixel>(std::type_identity<Pixel>, oidn::Format format) -> std::expected<Plane, metal_error> {
        const auto buffer = (__bridge id<MTLBuffer>)plane.buffer;
        constexpr auto component = sizeof(typename simd::traits<Pixel>::scalar_t);
        const auto row = extent.width * sizeof(Pixel);
        const auto stride = plane.row_bytes == 0U ? row : plane.row_bytes;
        const auto length = buffer.length;
        const bool fits = plane.byte_offset <= length && row <= length - plane.byte_offset && extent.height - 1U <= (length - plane.byte_offset - row) / stride;
        return plane.byte_offset % component != 0U || stride % component != 0U ? invalid("image offset and row stride must align to the scalar component")
               : stride < row                                                  ? invalid("image row stride is smaller than its four-channel width")
               : !fits                                                         ? invalid("Metal buffer is smaller than the requested four-channel image")
                                                                               : std::expected<Plane, metal_error>{std::in_place, buffer, plane.byte_offset, stride, sizeof(Pixel), format};
    };
    switch (plane.format) {
    case metal_pixel_format_float4:
        return layout(std::type_identity<simd_float4>{}, oidn::Format::Float3);
    case metal_pixel_format_half4:
        return layout(std::type_identity<simd_half4>{}, oidn::Format::Half3);
    }
    return invalid("unknown image format");
}

// --- [FILTERS] -------------------------------------------------------------------------

struct Beauty {
    enum class Encoding : std::uint8_t { hdr_linear, ldr_linear, ldr_srgb };

    Encoding encoding;
    bool clean_aux;

    auto operator==(const Beauty&) const -> bool = default;
};

struct Lightmap {
    bool directional;

    auto operator==(const Lightmap&) const -> bool = default;
};

enum class Guide : std::uint8_t { albedo, normal };

struct Settings {
    std::optional<float> input_scale;
    std::optional<int> memory_budget_mib;
    oidn::Quality quality;
    std::variant<Beauty, Lightmap, Guide> mode;

    auto operator==(const Settings&) const -> bool = default;
};

struct Request {
    Settings settings;
    Extent extent;
    std::array<std::optional<Plane>, planes.size()> images{};

    auto operator==(const Request&) const -> bool = default;
};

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

auto settings_of(const metal_denoise_request& request, oidn::Quality quality) -> std::expected<Settings, metal_error> {
    const auto select = [&](auto mode) -> std::expected<Settings, metal_error> {
        return Settings{
            .input_scale = request.input_scale > 0.0F ? std::optional{request.input_scale} : std::nullopt,
            .memory_budget_mib = request.memory_budget_mib > 0U ? std::optional{static_cast<int>(request.memory_budget_mib)} : std::nullopt,
            .quality = quality,
            .mode = mode
        };
    };
    const auto flags = std::to_underlying(request.flags);
    const auto enabled = [flags](metal_denoise_flags flag) { return (flags & flag) != 0U; };
    const bool albedo = request.albedo.buffer != nullptr;
    const bool normal = request.normal.buffer != nullptr;
    switch (request.kind) {
    case metal_denoise_kind_beauty: {
        constexpr auto allowed = std::uint32_t{metal_denoise_flags_clean_aux} | metal_denoise_flags_ldr_srgb | metal_denoise_flags_ldr_linear;
        const bool srgb = enabled(metal_denoise_flags_ldr_srgb);
        const bool linear = enabled(metal_denoise_flags_ldr_linear);
        const Beauty beauty{.encoding = srgb ? Beauty::Encoding::ldr_srgb : linear ? Beauty::Encoding::ldr_linear : Beauty::Encoding::hdr_linear, .clean_aux = enabled(metal_denoise_flags_clean_aux)};
        return (flags & ~allowed) != 0U      ? invalid("unsupported flags for filter")
               : srgb && linear              ? invalid("conflicting LDR encoding flags")
               : !albedo && normal           ? invalid("normal guide requires albedo")
               : !albedo && beauty.clean_aux ? invalid("clean guides require albedo")
                                             : select(beauty);
    }
    case metal_denoise_kind_lightmap:
    case metal_denoise_kind_albedo:
    case metal_denoise_kind_normal: {
        const bool lightmap = request.kind == metal_denoise_kind_lightmap;
        const auto allowed = lightmap ? std::to_underlying(metal_denoise_flags_directional) : 0U;
        return (flags & ~allowed) != 0U                  ? invalid("unsupported flags for filter")
               : albedo || normal                        ? invalid("only beauty accepts guides")
               : !lightmap && request.input_scale > 0.0F ? invalid("auxiliary filters do not take an input scale")
               : lightmap                                ? select(Lightmap{.directional = enabled(metal_denoise_flags_directional)})
                                                         : select(request.kind == metal_denoise_kind_albedo ? Guide::albedo : Guide::normal);
    }
    }
    return invalid("unknown filter kind");
}

auto request_of(const metal_denoise_request& request) -> std::expected<Request, metal_error> {
    const auto quality = quality_of(request.quality);
    const auto decode = [&](const Settings& settings) {
        Request decoded{.settings = settings, .extent = {.width = request.width, .height = request.height}};
        const auto read = [&](std::size_t slot) -> std::expected<void, metal_error> {
            const auto member = planes[slot];
            const auto& plane = request.*member;
            const auto omitted = [&] {
                decoded.images[slot] = member == &metal_denoise_request::output ? decoded.images.front() : std::nullopt;
                return std::expected<void, metal_error>{};
            };
            return plane.buffer != nullptr                            ? plane_of(plane, decoded.extent).transform([&](Plane image) { decoded.images[slot] = std::move(image); })
                   : plane.byte_offset != 0U || plane.row_bytes != 0U ? invalid("image layout supplied without a Metal buffer")
                                                                      : omitted();
        };
        return each_slot(std::views::indices(planes.size()), read).transform([&] { return std::move(decoded); });
    };
    return request.reserved != 0U                                              ? invalid("reserved bits must be zero")
           : request.image.buffer == nullptr                                   ? invalid("missing input image")
           : request.width == 0U || request.height == 0U                       ? invalid("empty image")
           : !quality                                                          ? invalid("unknown filter quality")
           : !std::isfinite(request.input_scale) || request.input_scale < 0.0F ? invalid("input scale must be finite and nonnegative")
           : !std::in_range<int>(request.memory_budget_mib)                    ? invalid("scratch memory budget is out of range")
                                                                               : settings_of(request, *quality).and_then(decode);
}

// --- [BINDINGS] ------------------------------------------------------------------------

template <typename... Arms>
struct Overloaded : Arms... {
    using Arms::operator()...;
};

template <typename... Arms>
Overloaded(Arms...) -> Overloaded<Arms...>;

struct Configuration {
    Request request;
    std::array<oidn::BufferRef, planes.size()> storage{};
};

struct Filter {
    oidn::FilterRef handle{};
    std::optional<Configuration> committed{};
    int default_budget{};
    float default_scale{};

    auto open(oidn::DeviceRef& device, oidn::FilterRef created) -> std::expected<void, metal_error> {
        return acquired(device, created, "Open Image Denoise could not create filter").and_then([&] {
            default_budget = created.get<int>("maxMemoryMB");
            default_scale = created.get<float>("inputScale");
            return outcome(device).transform([&] { handle = std::move(created); });
        });
    }

    auto bind(oidn::DeviceRef& device, const Configuration& next) -> std::expected<void, metal_error> {
        const auto previous = committed.transform([](Configuration& prior) static { return std::move(prior.request); });
        committed.reset();
        const auto& request = next.request;
        const auto& settings = request.settings;
        const auto changed = [&](std::size_t slot) { return !previous || previous->images[slot] != request.images[slot] || (request.images[slot] && previous->extent != request.extent); };
        const auto update = [&](auto field, std::invocable auto write) {
            return [&, field, write] {
                const auto apply = [&] {
                    std::invoke(write);
                    return outcome(device);
                };
                return previous && previous->settings.*field == settings.*field ? std::expected<void, metal_error>{} : apply();
            };
        };
        const auto configure = [&](std::invocable auto create, const auto& names) {
            const auto attach = [&](std::size_t slot, const Plane& image) {
                handle.setImage(names[slot], next.storage[slot], image.format, request.extent.width, request.extent.height, image.offset, image.pixel_bytes, image.row_bytes);
            };
            const auto bind_image = [&](std::size_t slot) {
                const auto& image = request.images[slot];
                image ? attach(slot, *image) : handle.unsetImage(names[slot]);
                return outcome(device);
            };
            return (handle ? std::expected<void, metal_error>{} : open(device, std::invoke(std::move(create))))
                .and_then([&] { return each_slot(std::views::indices(names.size()) | std::views::filter(changed), bind_image); })
                .and_then(update(&Settings::quality, [&] { handle.set("quality", settings.quality); }))
                .and_then(update(&Settings::memory_budget_mib, [&] { handle.set("maxMemoryMB", settings.memory_budget_mib.value_or(default_budget)); }));
        };
        const auto realtime = [&] { return device.newFilter("RT"); };
        const auto scale = update(&Settings::input_scale, [&] { handle.set("inputScale", settings.input_scale.value_or(default_scale)); });
        return settings.mode.visit(Overloaded{
            [&](const Beauty& mode) {
                return configure(realtime, std::array{"color", "output", "albedo", "normal"}).and_then(scale).and_then(update(&Settings::mode, [&] {
                    handle.set("hdr", mode.encoding == Beauty::Encoding::hdr_linear);
                    handle.set("srgb", mode.encoding == Beauty::Encoding::ldr_srgb);
                    handle.set("cleanAux", mode.clean_aux);
                }));
            },
            [&](const Lightmap& mode) {
                return configure([&] { return device.newFilter("RTLightmap"); }, std::array{"color", "output"}).and_then(scale).and_then(update(&Settings::mode, [&] {
                    handle.set("directional", mode.directional);
                }));
            },
            [&](Guide guide) { return configure(realtime, std::array{guide == Guide::albedo ? "albedo" : "normal", "output"}); }
        });
    }
};

}

// --- [SERVICES] ------------------------------------------------------------------------

struct metal_denoiser {
    oidn::DeviceRef device;
    std::mutex mutex{};
    Filter beauty{};
    Filter lightmap{};
    Filter albedo{};
    Filter normal{};
    bool pending{};

    auto configurations() { return std::array{std::ref(beauty), std::ref(lightmap), std::ref(albedo), std::ref(normal)} | std::views::transform(&Filter::committed); }

    auto completion() -> std::expected<void, metal_error> {
        return outcome(device).transform_error([&](metal_error cause) {
            std::ranges::fill(configurations(), std::nullopt);
            return cause;
        });
    }

    auto drain() -> std::expected<void, metal_error> {
        const auto wait = [&] {
            device.sync();
            pending = false;
            return completion();
        };
        return pending ? wait() : std::expected<void, metal_error>{};
    }

    auto prepare(Configuration& next) -> std::expected<void, metal_error> {
        const auto bindings = [](const Configuration& held) static { return std::views::zip(held.request.images, held.storage); };
        const auto& images = next.request.images;
        auto supplied = std::views::indices(images.size()) | std::views::filter([&](std::size_t slot) { return images[slot].has_value(); });
        return each_slot(supplied, [&](std::size_t slot) {
            const auto buffer = images[slot]->buffer;
            auto available = std::views::concat(bindings(next), configurations() | std::views::join | std::views::transform(bindings) | std::views::join);
            const auto found = std::ranges::find_if(available, [&](const auto& entry) {
                const auto& [plane, storage] = entry;
                return storage && plane->buffer == buffer;
            });
            const bool reuse = found != available.end();
            auto& storage = next.storage[slot];
            storage = reuse ? oidn::BufferRef{std::get<1>(*found)} : device.newBuffer(buffer);
            return reuse ? std::expected<void, metal_error>{} : acquired(device, storage, "Open Image Denoise could not import Metal buffer");
        });
    }

    auto execute(Request&& request) -> std::expected<void, metal_error> {
        auto& filter = request.settings.mode.visit(Overloaded{
            [this](Beauty) -> Filter& { return beauty; }, [this](Lightmap) -> Filter& { return lightmap; }, [this](Guide guide) -> Filter& { return guide == Guide::albedo ? albedo : normal; }
        });
        const auto refresh = [&] {
            Configuration next{.request = std::move(request)};
            return prepare(next)
                .and_then([&] { return filter.bind(device, next); })
                .and_then([&] {
                    filter.handle.commit();
                    return completion();
                })
                .transform([&] { filter.committed.emplace(std::move(next)); });
        };
        const bool current = filter.committed && filter.committed->request == request;
        return (current ? std::expected<void, metal_error>{} : refresh()).and_then([&] {
            pending = true;
            filter.handle.executeAsync();
            return completion().or_else([&](metal_error cause) { return drain().and_then([&] -> std::expected<void, metal_error> { return std::unexpected{std::move(cause)}; }); });
        });
    }
};

namespace {

auto open_device(id<MTLCommandQueue> queue) -> std::expected<std::unique_ptr<metal_denoiser>, metal_error> {
    oidn::getError();
    auto device = oidn::newMetalDevice(queue);
    return acquired(device, device, "Open Image Denoise could not create Metal device")
        .and_then([&] {
            device.commit();
            return outcome(device);
        })
        .transform([&] { return std::make_unique<metal_denoiser>(std::move(device)); });
}

template <auto Operation, typename... Args>
    requires std::invocable<decltype(Operation), metal_denoiser&, Args...>
auto serialized(metal_denoiser& denoiser, Args&&... args) -> std::expected<void, metal_error> {
    const std::scoped_lock lock{denoiser.mutex};
    return std::invoke(Operation, denoiser, std::forward<Args>(args)...);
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
    return graphics::denoising::boundary(error, [&] -> std::expected<void, metal_error> {
        std::ranges::fill(graphics::denoising::borrowed(denoiser), nullptr);
        return denoiser == nullptr                              ? invalid("missing denoiser output")
               : command_queue == nullptr                       ? invalid("missing Metal command queue")
               : interface_digest != DENOISING_INTERFACE_DIGEST ? invalid("denoiser interface mismatch")
                                                                : open_device((__bridge id<MTLCommandQueue>)command_queue).transform([&](auto owner) { *denoiser = owner.release(); });
    }).error_or(metal_status_done);
}

extern "C" void metal_denoiser_destroy(metal_denoiser* _Nullable denoiser) noexcept {
    const auto drained = graphics::denoising::contain([denoiser] {
        const std::unique_ptr<metal_denoiser> owned{denoiser};
        return owned ? serialized<&metal_denoiser::drain>(*owned) : std::expected<void, metal_error>{};
    });
    const auto refusal = drained ? std::nullopt : std::optional<const metal_error&>{drained.error()};
    std::ranges::for_each(refusal, [](const metal_error& cause) static noexcept {
        os_log_error(OS_LOG_DEFAULT, "Unable to synchronize the native denoiser (%u): %{public}s", std::to_underlying(cause.status), cause.message.c_str());
    });
}

extern "C" metal_status metal_denoiser_execute(metal_denoiser* _Nullable denoiser, const metal_denoise_request* _Nullable request, const metal_error* _Nullable* _Nullable error) noexcept {
    return graphics::denoising::boundary(error, [&] -> std::expected<void, metal_error> {
        return denoiser == nullptr  ? invalid("missing denoiser")
               : request == nullptr ? invalid("missing denoise request")
                                    : request_of(*request).and_then([denoiser](Request&& job) { return serialized<&metal_denoiser::execute>(*denoiser, std::move(job)); });
    }).error_or(metal_status_done);
}

extern "C" metal_status metal_denoiser_sync(metal_denoiser* _Nullable denoiser, const metal_error* _Nullable* _Nullable error) noexcept {
    return graphics::denoising::boundary(error, [denoiser] { return denoiser != nullptr ? serialized<&metal_denoiser::drain>(*denoiser) : invalid("missing denoiser"); }).error_or(metal_status_done);
}
