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
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <span>
#include <unordered_map>
#include <utility>

#include "graphics/denoising/errors.hpp"

namespace {

using graphics::denoising::boundary;
using graphics::denoising::contain;
using graphics::denoising::failure;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Submission : std::uint8_t { idle, pending, invalidated };

// --- [MODELS] --------------------------------------------------------------------------

struct Extent {
    std::uint32_t width;
    std::uint32_t height;

    auto operator==(const Extent&) const noexcept -> bool = default;
};

struct Pixel_format {
    oidn::Format rgb;
    std::size_t scalar_bytes;

    constexpr auto pixel_bytes() const noexcept -> std::size_t { return 4U * scalar_bytes; }

    auto operator==(const Pixel_format&) const noexcept -> bool = default;
};

struct Plane {
    id<MTLBuffer> _Nonnull buffer;
    std::size_t offset;
    std::size_t row_bytes;
    Pixel_format format;

    auto operator==(const Plane&) const noexcept -> bool = default;
};

constexpr std::array planes{&metal_denoise_request::image, &metal_denoise_request::output, &metal_denoise_request::albedo, &metal_denoise_request::normal};
constexpr auto ldr_flags = std::uint32_t{metal_denoise_flags_ldr_srgb} | metal_denoise_flags_ldr_linear;

struct Toggle {
    const char* name;
    std::uint32_t flags;
    bool inverted{};

    constexpr auto value(std::uint32_t flags_set) const noexcept -> bool { return ((flags_set & flags) != 0U) != inverted; }
};

constexpr std::array beauty_options{
    Toggle{.name = "hdr", .flags = ldr_flags, .inverted = true},
    Toggle{.name = "srgb", .flags = metal_denoise_flags_ldr_srgb},
    Toggle{.name = "cleanAux", .flags = metal_denoise_flags_clean_aux}
};
constexpr std::array lightmap_options{Toggle{.name = "directional", .flags = metal_denoise_flags_directional}};

struct Filter_layout {
    metal_denoise_kind kind;
    const char* filter;
    std::array<const char* _Nullable, planes.size()> images;
    std::span<const Toggle> options{};

    constexpr auto flags() const noexcept -> std::uint32_t {
        return std::ranges::fold_left(options, std::uint32_t{}, [](auto flags, const Toggle& option) static { return flags | option.flags; });
    }
};

constexpr std::array layouts{
    Filter_layout{.kind = metal_denoise_kind_beauty, .filter = "RT", .images = {"color", "output", "albedo", "normal"}, .options = beauty_options},
    Filter_layout{.kind = metal_denoise_kind_lightmap, .filter = "RTLightmap", .images = {"color", "output"}, .options = lightmap_options},
    Filter_layout{.kind = metal_denoise_kind_albedo, .filter = "RT", .images = {"albedo", "output"}},
    Filter_layout{.kind = metal_denoise_kind_normal, .filter = "RT", .images = {"normal", "output"}}
};

struct Settings {
    oidn::Quality quality;
    std::optional<int> memory_budget_mib;
    std::uint32_t flags;

    auto operator==(const Settings&) const noexcept -> bool = default;
};

struct Request {
    const Filter_layout* layout;
    Extent extent;
    Settings settings;
    std::optional<float> scale;
    std::array<std::optional<Plane>, planes.size()> images{};

    auto same_model(const Request& other) const noexcept -> bool {
        const auto format = [](const auto& image) static { return image.transform(&Plane::format); };
        return extent == other.extent && settings == other.settings && std::ranges::equal(images, other.images, {}, format, format);
    }
};

// --- [ERRORS] --------------------------------------------------------------------------

constexpr auto invalid = std::bind_back(failure, metal_status_invalid);

auto outcome(oidn::DeviceRef& device) -> std::expected<void, metal_error> {
    const char* message = nullptr;
    const auto reported = [&](metal_status status) { return failure(message != nullptr && *message != '\0' ? message : "Open Image Denoise failed", status); };
    switch (device.getError(message)) {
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

auto acquired(oidn::DeviceRef& device, const auto& resource, const char* message) -> std::expected<void, metal_error> {
    return outcome(device).and_then([&] { return resource ? std::expected<void, metal_error>{} : failure(message); });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto each_slot(std::ranges::input_range auto&& slots, auto step) -> std::expected<void, metal_error> {
    return std::ranges::fold_left(slots, std::expected<void, metal_error>{}, [&](auto held, std::size_t slot) { return std::move(held).and_then([&] { return step(slot); }); });
}

constexpr auto pixel_format(metal_pixel_format format) noexcept -> std::optional<Pixel_format> {
    switch (format) {
    case metal_pixel_format_float4:
        return Pixel_format{.rgb = oidn::Format::Float3, .scalar_bytes = sizeof(float)};
    case metal_pixel_format_half4:
        return Pixel_format{.rgb = oidn::Format::Half3, .scalar_bytes = sizeof(_Float16)};
    }
    return std::nullopt;
}

auto plane_of(const metal_denoise_plane& plane, Extent extent, Pixel_format format) -> std::expected<Plane, metal_error> {
    const auto buffer = (__bridge id<MTLBuffer>)plane.buffer;
    const auto row = extent.width * format.pixel_bytes();
    const auto stride = plane.row_bytes == 0U ? row : plane.row_bytes;
    const auto length = buffer.length;
    const bool fits = plane.byte_offset <= length && row <= length - plane.byte_offset && extent.height - 1U <= (length - plane.byte_offset - row) / stride;
    return plane.byte_offset % format.scalar_bytes != 0U || stride % format.scalar_bytes != 0U ? invalid("image offset and row stride must align to the scalar component")
           : stride < row                                                                    ? invalid("image row stride is smaller than its four-channel width")
           : !fits                                                                           ? invalid("Metal buffer is smaller than the requested four-channel image")
                                                                                             : std::expected<Plane, metal_error>{std::in_place, buffer, plane.byte_offset, stride, format};
}

constexpr auto filter_quality(metal_denoise_quality quality) noexcept -> std::optional<oidn::Quality> {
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

auto request_of(const metal_denoise_request& raw) -> std::expected<Request, metal_error> {
    const auto layout = std::ranges::find(layouts, raw.kind, &Filter_layout::kind);
    const auto quality = filter_quality(raw.quality);
    const auto flags = std::to_underlying(raw.flags);
    const bool albedo = raw.albedo.buffer != nullptr;
    const bool normal = raw.normal.buffer != nullptr;
    const bool beauty = raw.kind == metal_denoise_kind_beauty;
    const auto read = [&] {
        const auto budget = raw.memory_budget_mib > 0U ? std::optional{static_cast<int>(raw.memory_budget_mib)} : std::nullopt;
        const auto scale = raw.input_scale > 0.0F ? std::optional{raw.input_scale} : std::nullopt;
        Request request{
            .layout = layout,
            .extent = {raw.width, raw.height},
            .settings = {.quality = *quality, .memory_budget_mib = budget, .flags = normal ? flags : flags & ~std::uint32_t{metal_denoise_flags_clean_aux}},
            .scale = scale
        };
        const auto decode = [&](std::size_t index) -> std::expected<void, metal_error> {
            const auto member = planes[index];
            const auto& plane = raw.*member;
            const auto bind = [&]() -> std::expected<void, metal_error> {
                const auto format = pixel_format(plane.format);
                return format ? plane_of(plane, request.extent, *format).transform([&](Plane image) { request.images[index].emplace(std::move(image)); })
                              : invalid("unknown image format");
            };
            const auto omit = [&] {
                request.images[index] = member == &metal_denoise_request::output ? request.images.front() : std::nullopt;
                return std::expected<void, metal_error>{};
            };
            return plane.buffer != nullptr                            ? bind()
                   : plane.byte_offset != 0U || plane.row_bytes != 0U ? invalid("image layout supplied without a Metal buffer")
                                                                      : omit();
        };
        return each_slot(std::views::indices(planes.size()), decode).transform([&] { return std::move(request); });
    };
    return raw.reserved != 0U                                    ? invalid("reserved bits must be zero")
           : raw.image.buffer == nullptr                         ? invalid("missing input image")
           : raw.width == 0U || raw.height == 0U                  ? invalid("empty image")
           : !quality                                            ? invalid("unknown filter quality")
           : layout == layouts.end()                             ? invalid("unknown filter kind")
           : !std::isfinite(raw.input_scale) || raw.input_scale < 0.0F ? invalid("input scale must be finite and nonnegative")
           : !std::in_range<int>(raw.memory_budget_mib)           ? invalid("scratch memory budget is out of range")
           : (flags & ~layout->flags()) != 0U                    ? invalid("unsupported flags for filter")
           : (flags & ldr_flags) == ldr_flags                   ? invalid("conflicting LDR encoding flags")
           : !beauty && (albedo || normal)                        ? invalid("only beauty accepts guides")
           : normal && !albedo                                   ? invalid("normal guide requires albedo")
           : !albedo && (flags & metal_denoise_flags_clean_aux) != 0U ? invalid("clean guides require albedo")
           : !beauty && raw.kind != metal_denoise_kind_lightmap && raw.input_scale > 0.0F ? invalid("auxiliary filters do not take an input scale")
                                                                                         : read();
}

// --- [SERVICES] ------------------------------------------------------------------------

struct Filter {
    oidn::FilterRef handle{};
    std::optional<Request> committed{};
    int default_budget{};
    float default_scale{};

    auto update(oidn::DeviceRef& device, std::unordered_map<void*, oidn::BufferRef>& imports, const Request& request) -> std::expected<void, metal_error> {
        const auto initialize = [&] {
            handle = device.newFilter(request.layout->filter);
            return acquired(device, handle, "Open Image Denoise could not create filter").and_then([&] {
                default_budget = handle.get<int>("maxMemoryMB");
                default_scale = handle.get<float>("inputScale");
                return outcome(device);
            });
        };
        const auto changed = [&](std::size_t slot) {
            return committed ? committed->images[slot] != request.images[slot] || (request.images[slot] && committed->extent != request.extent) : request.images[slot].has_value();
        };
        const auto bind = [&](std::size_t slot) -> std::expected<void, metal_error> {
            const auto* name = request.layout->images[slot];
            const auto& image = request.images[slot];
            const auto attach = [&] {
                const auto [found, inserted] = imports.try_emplace((__bridge void*)image->buffer);
                auto& buffer = found->second;
                const auto acquire = [&] {
                    buffer = device.newBuffer(image->buffer);
                    return acquired(device, buffer, "Open Image Denoise could not import Metal buffer");
                };
                return (inserted ? acquire() : std::expected<void, metal_error>{}).and_then([&] {
                    handle.setImage(name, buffer, image->format.rgb, request.extent.width, request.extent.height, image->offset, image->format.pixel_bytes(), image->row_bytes);
                    return outcome(device);
                });
            };
            const auto remove = [&] {
                handle.unsetImage(name);
                return outcome(device);
            };
            return image ? attach() : remove();
        };
        const auto configure = [&] {
            const auto& settings = request.settings;
            handle.set("quality", settings.quality);
            handle.set("maxMemoryMB", settings.memory_budget_mib.value_or(default_budget));
            std::ranges::for_each(request.layout->options, [&](const Toggle& option) { handle.set(option.name, option.value(settings.flags)); });
            return outcome(device);
        };
        const auto rescale = [&] {
            handle.set("inputScale", request.scale.value_or(default_scale));
            return outcome(device);
        };
        return (handle ? std::expected<void, metal_error>{} : initialize())
            .and_then([&] { return each_slot(std::views::indices(planes.size()) | std::views::filter(changed), bind); })
            .and_then([&] { return committed && committed->settings == request.settings ? std::expected<void, metal_error>{} : configure(); })
            .and_then([&] { return request.scale == committed.and_then(&Request::scale) ? std::expected<void, metal_error>{} : rescale(); });
    }
};

}

struct metal_denoiser {
    oidn::DeviceRef device;
    std::mutex mutex{};
    std::unordered_map<void*, oidn::BufferRef> imports{};
    std::array<Filter, layouts.size()> filters{};
    Submission submission{Submission::idle};
    std::optional<metal_error> completion_error{};

    auto complete() -> std::expected<void, metal_error> {
        const auto prior = submission;
        const auto wait = [this] {
            submission = Submission::invalidated;
            device.sync();
            submission = Submission::idle;
            return outcome(device);
        };
        const auto settle = [&] {
            return contain(wait)
                .transform([&] { prior == Submission::invalidated ? discard() : retire(); })
                .transform_error([&](metal_error cause) {
                    std::ranges::for_each(graphics::denoising::borrowed(submission == Submission::idle ? this : nullptr), &metal_denoiser::discard);
                    return cause;
                });
        };
        return prior == Submission::idle ? std::expected<void, metal_error>{} : settle();
    }

    auto execute(Request&& request) -> std::expected<void, metal_error> {
        const std::scoped_lock lock{mutex};
        auto& filter = filters[static_cast<std::size_t>(request.layout - layouts.begin())];
        const auto submit = [&] {
            return filter.update(device, imports, request)
                .and_then([&] {
                    filter.handle.commit();
                    return outcome(device);
                })
                .and_then([&] {
                    filter.committed.emplace(std::move(request));
                    submission = Submission::pending;
                    filter.handle.executeAsync();
                    return outcome(device);
                });
        };
        const auto ready = [&] {
            return complete().transform_error([&](metal_error cause) -> metal_error { return completion_error ? std::move(cause) : completion_error.emplace(std::move(cause)); });
        };
        const auto recover = [&](metal_error cause) {
            submission = Submission::invalidated;
            auto completion = complete();
            completion_error = std::move(completion_error).or_else([&]() -> std::optional<metal_error> { return completion ? std::nullopt : std::optional{std::move(completion).error()}; });
            return cause;
        };
        const bool wait = submission == Submission::invalidated || (submission == Submission::pending && (!filter.committed || !request.same_model(*filter.committed)));
        return (wait ? ready() : std::expected<void, metal_error>{}).and_then([&] { return contain(submit).transform_error(recover); });
    }

    auto sync() -> std::expected<void, metal_error> {
        const std::scoped_lock lock{mutex};
        auto completion = complete();
        auto earlier = std::exchange(completion_error, std::nullopt);
        return earlier ? std::unexpected{std::move(*earlier)} : std::move(completion);
    }

    auto discard() -> void {
        std::ranges::fill(filters, Filter{});
        imports.clear();
    }

    auto retire() -> void {
        auto active = filters | std::views::transform(&Filter::committed) | std::views::join | std::views::transform(&Request::images) | std::views::join | std::views::join;
        std::erase_if(imports, [&](const auto& entry) { return !std::ranges::contains(active, (__bridge id<MTLBuffer>)entry.first, &Plane::buffer); });
    }
};

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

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

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" uint64_t metal_denoiser_interface_digest() noexcept { return DENOISING_INTERFACE_DIGEST; }

extern "C" const char* metal_error_message_read(const metal_error* _Nullable error) noexcept { return error != nullptr ? error->message.c_str() : ""; }

extern "C" void metal_error_destroy(const metal_error* _Nullable error) noexcept {
    const std::unique_ptr<const metal_error> owned{error != &graphics::denoising::out_of_memory_error ? error : nullptr};
}

extern "C" metal_status metal_denoiser_create(
    uint64_t interface_digest, void* _Nullable command_queue, metal_denoiser* _Nullable* _Nullable denoiser, const metal_error* _Nullable* _Nullable error) noexcept {
    return boundary(error, [&] -> std::expected<void, metal_error> {
        std::ranges::fill(graphics::denoising::borrowed(denoiser), nullptr);
        return denoiser == nullptr                              ? invalid("missing denoiser output")
               : command_queue == nullptr                       ? invalid("missing Metal command queue")
               : interface_digest != DENOISING_INTERFACE_DIGEST ? invalid("denoiser interface mismatch")
                                                                : open_device((__bridge id<MTLCommandQueue>)command_queue).transform([&](auto owner) { *denoiser = owner.release(); });
    }).error_or(metal_status_done);
}

extern "C" void metal_denoiser_destroy(metal_denoiser* _Nullable denoiser) noexcept {
    const auto drained = contain([denoiser] {
        const std::unique_ptr<metal_denoiser> owned{denoiser};
        return owned ? owned->sync() : std::expected<void, metal_error>{};
    });
    const auto refusal = drained ? std::nullopt : std::optional<const metal_error&>{drained.error()};
    std::ranges::for_each(refusal, [](const metal_error& cause) static noexcept {
        os_log_error(OS_LOG_DEFAULT, "Unable to synchronize the native denoiser (%u): %{public}s", std::to_underlying(cause.status), cause.message.c_str());
    });
}

extern "C" metal_status metal_denoiser_execute(metal_denoiser* _Nullable denoiser, const metal_denoise_request* _Nullable request, const metal_error* _Nullable* _Nullable error) noexcept {
    return boundary(error, [&] -> std::expected<void, metal_error> {
        return denoiser == nullptr  ? invalid("missing denoiser")
               : request == nullptr ? invalid("missing denoise request")
                                    : request_of(*request).and_then([denoiser](Request&& job) { return denoiser->execute(std::move(job)); });
    }).error_or(metal_status_done);
}

extern "C" metal_status metal_denoiser_sync(metal_denoiser* _Nullable denoiser, const metal_error* _Nullable* _Nullable error) noexcept {
    return boundary(error, [denoiser] { return denoiser != nullptr ? denoiser->sync() : invalid("missing denoiser"); }).error_or(metal_status_done);
}
