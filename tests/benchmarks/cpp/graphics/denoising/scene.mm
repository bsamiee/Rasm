#include "scene.hpp"

#include <benchmark/counter.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <limits>
#include <optional>
#include <ranges>
#include <string_view>
#include <utility>

#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "metal/buffer.hpp"
#include "metal/gpu_case.hpp"

// --- [SERVICES] ------------------------------------------------------------------------

@interface RASMCapturingQueue ()
@property (nonatomic, strong, readwrite) id<MTLCommandQueue> upstream;
@property (nonatomic, strong) NSMutableArray<id<MTLCommandBuffer>>* commands;
@end

@implementation RASMCapturingQueue

- (instancetype)configureWithQueue:(id<MTLCommandQueue>)queue {
    self.upstream = queue;
    self.commands = [NSMutableArray new];
    return self;
}

- (instancetype)initWithQueue:(id<MTLCommandQueue>)queue {
    self = [super init];
    return self == nil ? nil : [self configureWithQueue:queue];
}

- (id<MTLCommandBuffer>)captured:(id<MTLCommandBuffer>)command {
    std::ranges::for_each(command != nil ? std::optional{command} : std::nullopt, [self](id<MTLCommandBuffer> held) { [self.commands addObject:held]; });
    return command;
}

- (NSArray<id<MTLCommandBuffer>>*)drainCommands {
    NSArray<id<MTLCommandBuffer>>* const drained = self.commands;
    self.commands = [NSMutableArray new];
    return drained;
}

- (void)clearCommands {
    [self.commands removeAllObjects];
}

- (id<MTLCommandBuffer>)commandBuffer {
    return [self captured:[self.upstream commandBuffer]];
}

- (id<MTLCommandBuffer>)commandBufferWithDescriptor:(MTLCommandBufferDescriptor*)descriptor {
    return [self captured:[self.upstream commandBufferWithDescriptor:descriptor]];
}

- (id<MTLCommandBuffer>)commandBufferWithUnretainedReferences {
    return [self captured:[self.upstream commandBufferWithUnretainedReferences]];
}

- (id)forwardingTargetForSelector:(SEL)selector {
    return [self.upstream respondsToSelector:selector] ? self.upstream : [super forwardingTargetForSelector:selector];
}

- (BOOL)respondsToSelector:(SEL)selector {
    return [super respondsToSelector:selector] || [self.upstream respondsToSelector:selector];
}

- (BOOL)conformsToProtocol:(Protocol*)protocol {
    return [super conformsToProtocol:protocol] || [self.upstream conformsToProtocol:protocol];
}

@end

namespace rasm::bench::denoising {

namespace {

using test::metal::buffer_span;
using test::metal::Gpu_interval;

// --- [MODELS] --------------------------------------------------------------------------

struct Surface {
    std::array<float, 4> clean;
    std::array<float, 4> albedo;
    std::array<float, 4> normal;
    float noise;
};

struct Destroys_error {
    static auto operator()(const rasm_metal_error* error) noexcept -> void { rasm_metal_error_destroy(error); }
};

struct Timing_fold {
    Gpu_interval gpu;
    Gpu_interval schedule;
    double previous_end;
    double stall;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto checked_status(rasm_metal_status status, const std::unique_ptr<const rasm_metal_error, Destroys_error>& error, std::string_view fallback) -> std::expected<void, std::string> {
    return status == rasm_metal_status_done ? std::expected<void, std::string>{} : std::unexpected{std::string{error ? rasm_metal_error_message_read(error.get()) : fallback}};
}

constexpr auto wall_albedo(float across) noexcept -> std::array<float, 3> {
    return across < 0.22F ? std::array{0.78F, 0.24F, 0.20F} : across > 0.78F ? std::array{0.22F, 0.74F, 0.30F} : std::array{0.68F, 0.66F, 0.62F};
}

auto surface_of(float across, float down) noexcept -> Surface {
    const float dx = (across * 2.0F) - 1.0F;
    const float dy = (down * 2.0F) - 1.0F;
    const bool sphere = ((dx * dx) + (dy * dy)) < 0.25F;
    const bool floor = !sphere && down > 0.72F;
    const float nx = sphere ? dx * 2.0F : 0.0F;
    const float ny = sphere ? dy * 2.0F : (floor ? 1.0F : 0.0F);
    const float nz = sphere ? std::sqrt(std::ranges::max(0.01F, 1.0F - (nx * nx) - (ny * ny))) : (floor ? 0.0F : 1.0F);
    const float inverse_norm = 1.0F / std::sqrt((nx * nx) + (ny * ny) + (nz * nz));
    const std::array<float, 3> albedo = sphere ? std::array{0.82F, 0.76F, 0.68F} : wall_albedo(across);
    const float key = std::ranges::max(0.12F, (nx * 0.45F) + (ny * 0.62F) + (nz * 0.64F));
    const float light = (std::fabs(dx) < 0.22F && down < 0.14F) ? 3.2F : 0.0F;
    return Surface{
        .clean = {(albedo[0] * key * 1.45F) + light, (albedo[1] * key * 1.38F) + (light * 0.94F), (albedo[2] * key * 1.25F) + (light * 0.82F), 1.0F},
        .albedo = {albedo[0], albedo[1], albedo[2], 1.0F},
        .normal = {nx * inverse_norm, ny * inverse_norm, nz * inverse_norm, 0.0F},
        .noise = 0.26F * (0.4F + (0.6F * key)),
    };
}

auto target_texel(const Surface& surface, Fixture_spec spec) noexcept -> std::array<float, 4> {
    const bool ldr = (spec.flags & rasm_metal_denoise_flags_ldr_srgb) != 0U;
    const bool directional = (spec.flags & rasm_metal_denoise_flags_directional) != 0U;
    const auto clamped = [](const std::array<float, 4>& val) { return std::array{std::clamp(val[0], 0.0F, 1.0F), std::clamp(val[1], 0.0F, 1.0F), std::clamp(val[2], 0.0F, 1.0F), 1.0F}; };
    return spec.kind == rasm_metal_denoise_kind_albedo                    ? surface.albedo
           : spec.kind == rasm_metal_denoise_kind_normal                  ? std::array{surface.normal[0], surface.normal[1], surface.normal[2], 1.0F}
           : spec.kind == rasm_metal_denoise_kind_lightmap && directional ? std::array{surface.normal[0] * 0.8F, surface.normal[1] * 0.8F, surface.normal[2] * 0.8F, 1.0F}
           : ldr                                                          ? clamped(surface.clean)
                                                                          : surface.clean;
}

auto write_texel(id<MTLBuffer> _Nonnull buffer, std::size_t pixel_index, const std::array<float, 4>& values, rasm_metal_pixel_format format) -> void {
    const std::size_t offset = pixel_index * channels_per_pixel;
    std::ranges::for_each(format == rasm_metal_pixel_format_half4 ? std::optional{0} : std::nullopt, [&](int) {
        const auto dst = buffer_span<_Float16>(buffer).subspan(offset, channels_per_pixel);
        std::ranges::transform(values, dst.begin(), [](float level) { return static_cast<_Float16>(level); });
    });
    std::ranges::for_each(format == rasm_metal_pixel_format_float4 ? std::optional{0} : std::nullopt, [&](int) {
        const auto dst = buffer_span<float>(buffer).subspan(offset, channels_per_pixel);
        std::ranges::copy(values, dst.begin());
    });
}

auto read_output_floats(const Scene& scene) -> std::vector<float> {
    const std::size_t count = scene.clean.size();
    return scene.spec.format == rasm_metal_pixel_format_half4
               ? (buffer_span<const _Float16>(scene.output).first(count) | std::views::transform([](_Float16 val) { return static_cast<float>(val); }) | std::ranges::to<std::vector>())
               : (buffer_span<const float>(scene.output).first(count) | std::ranges::to<std::vector>());
}

auto scene_of(id<MTLDevice> _Nonnull device, std::uint32_t width, std::uint32_t height, Fixture_spec spec, std::size_t count) -> std::expected<Scene, std::string> {
    const std::size_t pixels = std::size_t{width} * height;
    const std::size_t floats = pixels * channels_per_pixel;
    const std::size_t bpp = spec.format == rasm_metal_pixel_format_half4 ? channels_per_pixel * sizeof(_Float16) : channels_per_pixel * sizeof(float);
    const std::size_t plane_bytes = pixels * bpp;
    return test::metal::collected(std::views::iota(0UZ, 3U + count) | std::views::transform([device, plane_bytes](std::size_t) -> std::expected<id<MTLBuffer>, std::string> {
        const id<MTLBuffer> plane = [device newBufferWithLength:plane_bytes options:MTLResourceStorageModeShared];
        return plane == nil ? std::expected<id<MTLBuffer>, std::string>{std::unexpect, "Cannot allocate shared HDR and AOV buffers"} : std::expected<id<MTLBuffer>, std::string>{plane};
    })).transform([&](const std::vector<id<MTLBuffer>>& planes) {
        const auto plane = [&planes](std::size_t at) { return static_cast<id<MTLBuffer> _Nonnull>(planes[at]); };
        auto noise = std::views::iota(0UZ, count)
                     | std::views::transform([&](std::size_t frame) { return Deterministic_lcg{denoising_seed ^ static_cast<std::uint32_t>(frame * 0x9E37U) ^ ((width * 31U) + height)}; })
                     | std::ranges::to<std::vector>();
        std::vector<float> clean(floats);
        const float across_step = width > 1U ? 1.0F / static_cast<float>(width - 1U) : 1.0F;
        const float down_step = height > 1U ? 1.0F / static_cast<float>(height - 1U) : 1.0F;
        const bool signed_range = spec.kind == rasm_metal_denoise_kind_normal || (spec.kind == rasm_metal_denoise_kind_lightmap && (spec.flags & rasm_metal_denoise_flags_directional) != 0U);
        const bool unit_range = spec.kind == rasm_metal_denoise_kind_albedo || (spec.flags & rasm_metal_denoise_flags_ldr_srgb) != 0U;
        const auto squared = std::ranges::fold_left(std::views::indices(pixels), std::vector<double>(count), [&](std::vector<double> held, std::size_t at) {
            const auto row = at / width;
            const Surface surface = surface_of(static_cast<float>(at % width) * across_step, static_cast<float>(row) * down_step);
            const std::array<float, 4> truth = target_texel(surface, spec);
            std::ranges::copy(truth, clean.begin() + static_cast<std::ptrdiff_t>(at * channels_per_pixel));
            write_texel(plane(0U), at, surface.albedo, spec.format);
            write_texel(plane(1U), at, surface.normal, spec.format);
            std::ranges::for_each(std::views::zip(std::views::iota(3UZ, planes.size()), noise, held), [&](auto&& entry) {
                auto&& [plane_idx, lcg, error] = entry;
                const auto noisy_of = [&](float level) {
                    const float raw = level + (static_cast<float>(lcg.next_signed_unit()) * surface.noise);
                    return signed_range ? std::clamp(raw, -1.0F, 1.0F) : unit_range ? std::clamp(raw, 0.0F, 1.0F) : std::ranges::max(0.0F, raw);
                };
                const std::array noisy{noisy_of(truth[0]), noisy_of(truth[1]), noisy_of(truth[2]), 1.0F};
                write_texel(plane(plane_idx), at, noisy, spec.format);
                error = std::ranges::fold_left(std::views::zip(noisy, truth) | std::views::take(3U), error, [](double sum, const auto& pair) {
                    const auto [measured, ref] = pair;
                    return sum + (static_cast<double>(measured - ref) * static_cast<double>(measured - ref));
                });
            });
            return held;
        });
        const std::size_t total_res_bytes = std::ranges::fold_left(planes, 0UZ, [](std::size_t sum, id<MTLBuffer> buf) { return sum + buf.allocatedSize; });
        return Scene{
            .clean = std::move(clean),
            .frames = std::views::zip(std::views::iota(3UZ, planes.size()), squared) | std::views::transform([&](const auto& frame) {
                const auto [at, error] = frame;
                return Frame{.color = plane(at), .initial_mse = error / static_cast<double>(pixels * 3U)};
            }) | std::ranges::to<std::vector>(),
            .device = device,
            .albedo = plane(0U),
            .normal = plane(1U),
            .output = plane(2U),
            .resource_bytes = total_res_bytes,
            .bytes_per_pixel = bpp,
            .width = width,
            .height = height,
            .spec = spec,
        };
    });
}

auto session_of(id<MTLDevice> _Nonnull device) -> std::expected<Session, std::string> {
    @autoreleasepool {
        const id<MTLCommandQueue> queue = [device newCommandQueue];
        return (queue != nil ? std::expected<RASMCapturingQueue*, std::string>{[[RASMCapturingQueue alloc] initWithQueue:static_cast<id<MTLCommandQueue> _Nonnull>(queue)]}
                             : std::unexpected{std::string{"Cannot create a Metal command queue for OIDN"}})
            .and_then([](RASMCapturingQueue* _Nonnull capturing) {
                std::unique_ptr<rasm_metal_denoiser, Destroys_denoiser> denoiser{};
                std::unique_ptr<const rasm_metal_error, Destroys_error> error{};
                const auto status = rasm_metal_denoiser_create(RASM_DENOISING_INTERFACE_DIGEST, (__bridge void*)capturing, std::out_ptr(denoiser), std::out_ptr(error));
                return checked_status(status, error, "rasm_metal_denoiser_create failed").transform([&] { return Session{.queue = capturing, .denoiser = std::move(denoiser)}; });
            });
    }
}

auto request_of(const Scene& scene, const Frame& frame) noexcept -> rasm_metal_denoise_request {
    return rasm_metal_denoise_request{
        .image_buffer = (__bridge void*)frame.color,
        .output_buffer = (__bridge void*)scene.output,
        .albedo_buffer = scene.spec.use_albedo ? (__bridge void*)scene.albedo : nullptr,
        .normal_buffer = scene.spec.use_normal ? (__bridge void*)scene.normal : nullptr,
        .width = scene.width,
        .height = scene.height,
        .input_scale = 0.0F,
        .format = scene.spec.format,
        .kind = scene.spec.kind,
        .quality = scene.spec.quality,
        .flags = scene.spec.flags,
        .reserved = 0U,
    };
}

auto oracle_of(const Scene& scene, const Frame& frame) -> std::expected<Oracle, std::string> {
    const std::vector<float> output = read_output_floats(scene);
    const double squared = std::ranges::fold_left(std::views::indices(scene.pixels() * 3U), 0.0, [&](double held, std::size_t channel) {
        const std::size_t at = ((channel / 3U) * channels_per_pixel) + (channel % 3U);
        const double error = static_cast<double>(output[at]) - static_cast<double>(scene.clean[at]);
        return held + (error * error);
    });
    const Oracle oracle{.digest = digest_floats(output), .denoised_mse = squared / static_cast<double>(scene.pixels() * 3U)};
    const double ceiling = scene.spec.kind == rasm_metal_denoise_kind_normal ? 0.75 : 0.55;
    return std::ranges::all_of(output, [](float level) { return std::isfinite(level); }) && oracle.denoised_mse < frame.initial_mse * ceiling
               ? std::expected<Oracle, std::string>{oracle}
               : std::unexpected{std::string{"OIDN output is not finite or did not reduce input error"}};
}

auto execute_request(const Session& session, const rasm_metal_denoise_request& request) -> std::expected<void, std::string> {
    std::unique_ptr<const rasm_metal_error, Destroys_error> error{};
    const auto status = rasm_metal_denoiser_execute(session.denoiser.get(), &request, std::out_ptr(error));
    return checked_status(status, error, "rasm_metal_denoiser_execute failed");
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto sync(const Session& session) -> std::expected<void, std::string> {
    std::unique_ptr<const rasm_metal_error, Destroys_error> error{};
    const auto status = rasm_metal_denoiser_sync(session.denoiser.get(), std::out_ptr(error));
    return checked_status(status, error, "rasm_metal_denoiser_sync failed");
}

auto submit(Fixture& fixture) -> std::expected<void, std::string> {
    return execute_request(fixture.session, fixture.requests[fixture.submitted % fixture.requests.size()]).transform([&fixture] { ++fixture.submitted; });
}

auto timing_of(const Session& session) -> std::expected<Queue_timing, std::string> {
    return sync(session).and_then([&] -> std::expected<Queue_timing, std::string> {
        constexpr Gpu_interval empty{.start = std::numeric_limits<double>::infinity(), .end = 0.0};
        const auto widened = [](Gpu_interval held, double start, double end) { return Gpu_interval{.start = std::min(held.start, start), .end = std::max(held.end, end)}; };
        const auto commands = [session.queue drainCommands];
        const auto submitted = std::views::indices(commands.count);
        const bool complete = !submitted.empty() && std::ranges::all_of(submitted, [commands](NSUInteger index) {
            const auto command = commands[index];
            return command.status == MTLCommandBufferStatusCompleted && command.GPUStartTime > 0.0 && command.GPUEndTime > command.GPUStartTime && std::isfinite(command.GPUEndTime)
                   && command.kernelStartTime > 0.0 && command.kernelEndTime > command.kernelStartTime && std::isfinite(command.kernelEndTime);
        });
        const auto folded = std::ranges::fold_left(submitted, Timing_fold{.gpu = empty, .schedule = empty, .previous_end = 0.0, .stall = 0.0}, [&](Timing_fold held, NSUInteger index) {
            const auto command = commands[index];
            const double gap = held.previous_end > 0.0 && command.GPUStartTime > held.previous_end ? command.GPUStartTime - held.previous_end : 0.0;
            return Timing_fold{
                .gpu = widened(held.gpu, command.GPUStartTime, command.GPUEndTime),
                .schedule = widened(held.schedule, command.kernelStartTime, command.kernelEndTime),
                .previous_end = std::max(held.previous_end, command.GPUEndTime),
                .stall = held.stall + gap,
            };
        });
        return complete ? std::expected<Queue_timing, std::string>{Queue_timing{.gpu = folded.gpu, .schedule = folded.schedule, .stall_seconds = folded.stall}}
                        : std::unexpected{std::string{"OIDN command buffers failed, are missing, or reported no GPU interval"}};
    });
}

auto fixture_of(const benchmark::State& state, Fixture_spec spec, std::size_t frames) -> std::expected<Fixture, std::string> {
    const auto width = static_cast<std::uint32_t>(state.range(0));
    const auto height = static_cast<std::uint32_t>(state.range(1));
    return test::metal::select_device()
        .transform_error(described)
        .and_then([&](id<MTLDevice> _Nonnull device) {
            return session_of(device).and_then([&](Session session) {
                return scene_of(device, width, height, spec, frames).transform([&](Scene scene) {
                    auto requests = scene.frames | std::views::transform([&](const Frame& frame) { return request_of(scene, frame); }) | std::ranges::to<std::vector>();
                    return Fixture{.session = std::move(session), .scene = std::move(scene), .requests = std::move(requests)};
                });
            });
        })
        .and_then([](Fixture fixture) {
            return test::metal::collected(fixture.scene.frames | std::views::transform([&fixture](const Frame& frame) {
                return submit(fixture).and_then([&] { return sync(fixture.session); }).and_then([&] { return oracle_of(fixture.scene, frame); });
            })).and_then([&](std::vector<Oracle> expected) -> std::expected<Fixture, std::string> {
                [fixture.session.queue clearCommands];
                const bool distinct = std::ranges::adjacent_find(expected, {}, &Oracle::digest) == expected.end() && expected.front().digest != expected.back().digest;
                fixture.expected = std::move(expected);
                return distinct ? std::expected<Fixture, std::string>{std::move(fixture)}
                                : std::unexpected{std::string{"Alternating frames produced equal OIDN output digests, so a skipped execute would pass the oracle"}};
            });
        });
}

auto verify(benchmark::State& state, const Fixture& fixture, std::size_t per_iteration, std::size_t alloc_before) -> void {
    const auto settled = sync(fixture.session).transform([&] { [fixture.session.queue clearCommands]; });
    const auto last = oracle_of(fixture.scene, fixture.scene.frames[(fixture.submitted - 1U) % fixture.scene.frames.size()]);
    const bool matched = settled && last && last->digest == fixture.expected[(fixture.submitted - 1U) % fixture.expected.size()].digest;
    verify_oracle(state, matched, "OIDN output differs from the digest its frame produced before the loop");
    const double mse = std::ranges::fold_left(fixture.expected, 0.0, [](double held, const Oracle& oracle) { return held + oracle.denoised_mse; }) / static_cast<double>(fixture.expected.size());
    const std::size_t alloc_after = fixture.scene.device.currentAllocatedSize;
    const std::size_t aux_planes = (fixture.scene.spec.use_albedo ? 1UZ : 0UZ) + (fixture.scene.spec.use_normal ? 1UZ : 0UZ);
    const std::size_t bytes_per_frame = fixture.scene.pixels() * fixture.scene.bytes_per_pixel * (2U + aux_planes);
    state.counters["mpix_per_sec"] = benchmark::Counter{static_cast<double>(state.iterations()) * static_cast<double>(per_iteration * fixture.scene.pixels()) / 1.0e6, benchmark::Counter::kIsRate};
    state.counters["denoised_mse"] = benchmark::Counter{mse};
    state.counters["resource_bytes"] = benchmark::Counter{static_cast<double>(fixture.scene.resource_bytes)};
    state.counters["gpu_allocated_bytes"] = benchmark::Counter{static_cast<double>(alloc_after > alloc_before ? alloc_after - alloc_before : 0UZ)};
    state.SetBytesProcessed(static_cast<std::int64_t>(state.iterations()) * static_cast<std::int64_t>(per_iteration * bytes_per_frame));
    state.SetComplexityN(static_cast<benchmark::ComplexityN>(fixture.scene.pixels()));
}

}
