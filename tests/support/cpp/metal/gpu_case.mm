#include "metal/gpu_case.hpp"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/counter.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cctype>
#include <format>
#include <memory>
#include <string>
#include <string_view>
#include <utility>
#include <variant>
#include <vector>

#include "bench/oracle.hpp"

namespace rasm::bench {

namespace {

using test::metal::Commit_mode;
using test::metal::Commit_timing;
using test::metal::Compiled_draw;
using test::metal::Compiled_render;
using test::metal::Compute_harness;
using test::metal::Copy;
using test::metal::Counter_capabilities;
using test::metal::Dispatch;
using test::metal::Fill;
using test::metal::Gpu_interval;
using test::metal::Kernel;
using test::metal::Overloaded;
using test::metal::Pass_timing;
using test::metal::Pipeline_inspector;
using test::metal::Pipeline_metrics;
using test::metal::Render_attachment;
using test::metal::Render_pass;
using test::metal::Sample_buffer_reading;

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto digest_bytes(std::span<const std::byte> bytes) noexcept -> std::uint64_t {
    constexpr auto width = sizeof(std::uint64_t);
    const auto words = (bytes.size() / width) + (bytes.size() % width != 0 ? 1U : 0U);
    return std::ranges::fold_left(std::views::indices(words), mix_u64(digest_seed, bytes.size()), [bytes, width](std::uint64_t held, std::size_t index) {
        const auto offset = index * width;
        std::array<std::byte, width> word{};
        std::ranges::copy(bytes.subspan(offset, std::min(width, bytes.size() - offset)), word.begin());
        return mix_u64(held, std::bit_cast<std::uint64_t>(word));
    });
}

static_assert([] {
    std::array<std::byte, sizeof(std::uint64_t) + 1U> bytes{};
    const auto original = digest_bytes(bytes);
    const auto prefix = digest_bytes(std::span{bytes}.first<sizeof(std::uint64_t)>());
    bytes.back() = std::byte{1};
    return original != prefix && original != digest_bytes(bytes);
}());

auto digest_of(const Compute_harness& harness, const std::variant<id<MTLBuffer>, id<MTLTexture>>& output) -> std::expected<std::uint64_t, std::string> {
    const Overloaded digest{
        [&harness](id<MTLBuffer> buffer) -> std::expected<std::uint64_t, std::string> {
            return buffer != nil && buffer.device == harness.device() && buffer.storageMode == MTLStorageModeShared && buffer.contents != nullptr && buffer.length != 0
                       ? std::expected<std::uint64_t, std::string>{digest_bytes(test::metal::buffer_span<const std::byte>(static_cast<id<MTLBuffer> _Nonnull>(buffer)))}
                       : std::expected<std::uint64_t, std::string>{std::unexpect, "Expected a shared GPU output buffer on the dispatch device"};
        },
        [&harness](
            id<MTLTexture> texture) { return harness.read_texture<std::byte>(texture).transform_error(described).transform([](const std::vector<std::byte>& bytes) { return digest_bytes(bytes); }); },
    };
    return output.visit(digest);
}

auto registry_number(io_registry_entry_t entry, CFStringRef key) -> std::optional<long long> {
    const std::unique_ptr<const void, decltype([](CFTypeRef held) noexcept { CFRelease(held); })> value{IORegistryEntryCreateCFProperty(entry, key, kCFAllocatorDefault, 0)};
    long long number{};
    return value && CFGetTypeID(value.get()) == CFNumberGetTypeID() && CFNumberGetValue(static_cast<CFNumberRef>(value.get()), kCFNumberLongLongType, &number) != 0 ? std::optional{number}
                                                                                                                                                                    : std::nullopt;
}

auto unique_allocations(std::span<const std::vector<std::variant<Kernel, Fill, Copy, Compiled_render>>> frames, id<MTLHeap> _Nullable heap) -> std::vector<id<MTLAllocation>> {
    std::vector<id<MTLAllocation>> listed;
    const auto add = [&listed](id<MTLAllocation> _Nullable allocation) {
        std::ranges::for_each(
            allocation != nil && !std::ranges::contains(listed, allocation) ? std::optional{allocation} : std::nullopt, [&listed](id<MTLAllocation> _Nonnull held) { listed.push_back(held); });
    };
    add(heap);
    const Overloaded collect{
        [&](const Kernel& kernel) {
            std::ranges::for_each(kernel.buffers, [&](const test::metal::Buffer_binding& binding) { add(binding.buffer); });
            std::ranges::for_each(kernel.textures, [&](const test::metal::Texture_binding& binding) { add(binding.texture); });
            std::ranges::for_each(kernel.indirect_resources, add);
        },
        [&](const Fill& fill) { add(fill.buffer); },
        [&](const Copy& copy) {
            add(copy.source);
            add(copy.destination);
        },
        [&](const Compiled_render& render) {
            std::ranges::for_each(render.colors, [&](const Render_attachment& color) { add(color.texture); });
            std::ranges::for_each(render.draws, [&](const Compiled_draw& draw) {
                std::ranges::for_each(draw.vertex_buffers, [&](const test::metal::Buffer_binding& binding) { add(binding.buffer); });
                std::ranges::for_each(draw.fragment_buffers, [&](const test::metal::Buffer_binding& binding) { add(binding.buffer); });
                std::ranges::for_each(draw.fragment_textures, [&](const test::metal::Texture_binding& binding) { add(binding.texture); });
            });
        },
    };
    std::ranges::for_each(frames, [&](const auto& frame) { std::ranges::for_each(frame, [&collect](const auto& command) { command.visit(collect); }); });
    return listed;
}

auto total_resource_bytes(std::span<const id<MTLAllocation>> allocations, const Pipeline_metrics& pipeline) -> NSUInteger {
    return std::ranges::fold_left(allocations, pipeline.allocated_bytes, [](NSUInteger sum, id<MTLAllocation> allocation) { return sum + allocation.allocatedSize; });
}

auto sanitized_metric_label(std::string_view raw) -> std::string {
    return raw
           | std::views::transform([](char ch) { return std::isalnum(static_cast<unsigned char>(ch)) != 0 ? static_cast<char>(std::tolower(static_cast<unsigned char>(ch))) : '_'; })
           | std::ranges::to<std::string>();
}

auto counter_sets_summary(Counter_capabilities caps) -> std::string {
    return std::format("timestamp={},stage_utilization={},statistic={}", caps.has_timestamp ? 1 : 0, caps.has_stage_utilization ? 1 : 0, caps.has_statistic ? 1 : 0);
}

auto sampling_points_summary(Counter_capabilities caps) -> std::string {
    return std::format("stage={},draw={},dispatch={},tile={},blit={}",
        caps.at_stage_boundary ? 1 : 0,
        caps.at_draw_boundary ? 1 : 0,
        caps.at_dispatch_boundary ? 1 : 0,
        caps.at_tile_dispatch_boundary ? 1 : 0,
        caps.at_blit_boundary ? 1 : 0);
}

}

// --- [SERVICES] ------------------------------------------------------------------------

auto Gpu_case::open_graph(const Compute_harness& harness,
    std::span<const std::vector<std::variant<Dispatch, Fill, Copy, Render_pass>>> frames,
    std::variant<id<MTLBuffer>, id<MTLTexture>> output,
    std::function<std::chrono::steady_clock::time_point()> clock,
    Gpu_case_options options) -> std::expected<Gpu_case, std::string> {
    return test::metal::collected(frames | std::views::transform([&harness](const auto& frame) { return harness.compile_graph(frame); }))
        .transform_error(described)
        .and_then([&](auto compiled) -> std::expected<Gpu_case, std::string> {
            const auto allocations = unique_allocations(compiled, options.heap);
            return harness.residency_scope(allocations, clock).transform_error(described).and_then([&](test::metal::Residency_scope residency) -> std::expected<Gpu_case, std::string> {
                const Overloaded copied_source{
                    [](const Copy& copy, id<MTLBuffer> buffer) { return buffer == copy.destination && copy.source.length == buffer.length ? copy.source : static_cast<id<MTLBuffer>>(nil); },
                    [](const auto&, id<MTLBuffer>) { return static_cast<id<MTLBuffer>>(nil); },
                    [](const auto&, id<MTLTexture>) { return static_cast<id<MTLBuffer>>(nil); },
                };
                return test::metal::collected(compiled | std::views::transform([&](const auto& frame) {
                    const id<MTLBuffer> source = frame.size() == 1U ? std::visit(copied_source, frame.front(), output) : nil;
                    return source != nil ? digest_of(harness, source)
                                         : harness.commit_graph(frame, Commit_mode::unmeasured, std::nullopt)
                                               .and_then([](const test::metal::Gpu_commit& made) { return made.wait(); })
                                               .transform_error(described)
                                               .and_then([&](Gpu_interval) { return digest_of(harness, output); });
                })).and_then([&](std::vector<std::uint64_t> expected) -> std::expected<Gpu_case, std::string> {
                    auto ordered = expected;
                    std::ranges::sort(ordered);
                    const bool distinct = expected.size() >= 2U && std::ranges::adjacent_find(ordered) == ordered.end();
                    const Pipeline_metrics metrics = !distinct           ? Pipeline_metrics{}
                                                     : options.inspector ? options.inspector->get().inspect_graph(compiled.front())
                                                                         : Pipeline_inspector::open(harness).inspect_graph(compiled.front());
                    const NSUInteger resources = total_resource_bytes(allocations, metrics);
                    const std::optional<Sample_buffer_reading> sample_reading =
                        distinct && options.include_counter_sample
                            ? harness.sample_counter_pass(compiled.front()).transform([](Sample_buffer_reading reading) { return std::optional{reading}; }).value_or(std::nullopt)
                            : std::nullopt;
                    return distinct ? std::expected<Gpu_case, std::string>{Gpu_case{
                                          harness,
                                          std::move(compiled),
                                          std::move(output),
                                          std::move(expected),
                                          std::move(clock),
                                          std::move(residency),
                                          metrics,
                                          sample_reading,
                                          resources,
                                          options,
                                      }}
                                    : std::unexpected{std::string{"Alternating frames produced equal output digests, so a skipped dispatch would pass the oracle"}};
                });
            });
        });
}

auto Gpu_case::open(const Compute_harness& harness,
    std::span<const std::vector<std::variant<Dispatch, Fill, Copy>>> frames,
    std::variant<id<MTLBuffer>, id<MTLTexture>> output,
    std::function<std::chrono::steady_clock::time_point()> clock,
    Gpu_case_options options) -> std::expected<Gpu_case, std::string> {
    const auto widened = frames | std::views::transform([](const auto& frame) {
        return frame | std::views::transform([](const std::variant<Dispatch, Fill, Copy>& step) {
            return step.visit([](const auto& item) -> std::variant<Dispatch, Fill, Copy, Render_pass> { return item; });
        }) | std::ranges::to<std::vector>();
    }) | std::ranges::to<std::vector>();
    return open_graph(harness, widened, std::move(output), std::move(clock), options);
}

auto Gpu_case::schedule(std::size_t repeats) -> void {
    repeats_ = repeats;
    batches_ = std::views::indices(frames_.size()) | std::views::transform([this](std::size_t start) {
        return std::views::iota(start, start + repeats_)
               | std::views::transform([this](std::size_t at) -> const auto& { return frames_[at % frames_.size()]; })
               | std::views::join
               | std::ranges::to<std::vector>();
    }) | std::ranges::to<std::vector>();
}

auto Gpu_case::step() -> std::expected<double, std::string> {
    const Commit_mode active_mode = options_.mode;
    const auto active_clock = std::optional{clock_};
    const auto submit = [this, active_mode, &active_clock] {
        const std::size_t start = next_;
        next_ = (start + repeats_) % frames_.size();
        return harness_.commit_graph(batches_[start], active_mode, active_clock).transform_error(described).transform([&](test::metal::Gpu_commit made) {
            return Submission{.commit = std::move(made), .frames = repeats_, .last = (start + repeats_ - 1U) % frames_.size()};
        });
    };
    const auto primed = pending_ ? std::expected<void, std::string>{} : submit().transform([this](Submission made) { pending_.emplace(std::move(made)); });
    return primed.and_then(submit).and_then([this](Submission fresh) {
        const auto finished = pending_->commit.wait_timed(clock_).transform_error(described);
        const std::size_t frame_count = pending_->frames;
        pending_.emplace(std::move(fresh));
        return finished.and_then([this, frame_count](const Commit_timing& timing) -> std::expected<double, std::string> {
            const bool ordered = timing.gpu.start >= previous_end_;
            const double stall_ns = previous_end_ > 0.0 && ordered ? (timing.gpu.start - previous_end_) * 1.0e9 : 0.0;
            previous_end_ = timing.gpu.end;
            std::ranges::for_each(ordered && recording_ ? std::optional{0} : std::nullopt, [&](int) {
                total_encode_ns_ += timing.encode_ns;
                total_cpu_wait_ns_ += timing.cpu_wait_ns;
                total_gpu_stall_ns_ += stall_ns;
                recorded_frames_ += frame_count;
                recorded_submissions_ += 1U;
                std::ranges::for_each(timing.passes, [this](const Pass_timing& item) { pass_ns_[sanitized_metric_label(item.label)] += item.ns; });
                std::ranges::for_each(timing.stages, [this](const Pass_timing& item) { stage_ns_[sanitized_metric_label(item.label)] += item.ns; });
            });
            return ordered ? std::expected<double, std::string>{timing.gpu.seconds() / static_cast<double>(frame_count)}
                           : std::unexpected{std::string{"Metal 4 commits overlapped, so their GPU intervals stretch each other"}};
        });
    });
}

auto Gpu_case::drain() -> std::expected<std::size_t, std::string> {
    const auto finished = pending_ ? pending_->commit.wait_timed(clock_).transform_error(described).transform([last = pending_->last](const Commit_timing&) { return last; })
                                   : std::expected<std::size_t, std::string>{std::unexpect, "No GPU commit ran before the oracle"};
    pending_.reset();
    return finished;
}

auto Gpu_case::record_counters(benchmark::State& state, NSUInteger gpu_allocated_bytes) const -> void {
    const double frames_divisor = static_cast<double>(std::max<std::size_t>(1U, recorded_frames_));
    const double submissions_divisor = static_cast<double>(std::max<std::size_t>(1U, recorded_submissions_));
    const auto res_metrics = residency_.metrics();
    state.counters["encode_ns"] = benchmark::Counter{total_encode_ns_ / frames_divisor};
    state.counters["cpu_wait_ns"] = benchmark::Counter{total_cpu_wait_ns_ / frames_divisor};
    state.counters["gpu_stall_ns"] = benchmark::Counter{total_gpu_stall_ns_ / submissions_divisor};
    state.counters["gpu_allocated_bytes"] = benchmark::Counter{static_cast<double>(gpu_allocated_bytes)};
    state.counters["resource_bytes"] = benchmark::Counter{static_cast<double>(resource_bytes_)};
    state.counters["heap_bytes"] = benchmark::Counter{static_cast<double>(options_.heap != nil ? options_.heap.size : 0U)};
    state.counters["heap_used_bytes"] = benchmark::Counter{static_cast<double>(options_.heap != nil ? options_.heap.usedSize : 0U)};
    state.counters["residency_ns"] = benchmark::Counter{res_metrics.residency_ns};
    state.counters["residency_bytes"] = benchmark::Counter{static_cast<double>(res_metrics.residency_bytes)};
    state.counters["residency_allocations"] = benchmark::Counter{static_cast<double>(res_metrics.allocation_count)};
    state.counters["max_threads_per_threadgroup"] = benchmark::Counter{static_cast<double>(pipeline_.max_threads_per_threadgroup)};
    state.counters["simd_width"] = benchmark::Counter{static_cast<double>(pipeline_.simd_width)};
    state.counters["occupancy_ratio"] = benchmark::Counter{pipeline_.occupancy_ratio};
    state.counters["threadgroup_bytes"] = benchmark::Counter{static_cast<double>(pipeline_.threadgroup_bytes)};
    state.counters["tile_bytes"] = benchmark::Counter{static_cast<double>(pipeline_.tile_bytes)};
    state.counters["pipeline_binary_bytes"] = benchmark::Counter{static_cast<double>(pipeline_.binary_bytes)};
    state.counters["pipeline_code_bytes"] = benchmark::Counter{static_cast<double>(pipeline_.code_bytes)};
    state.counters["pipeline_archive_bytes"] = benchmark::Counter{static_cast<double>(pipeline_.archive_bytes)};
    state.counters["pipeline_air_instructions"] = benchmark::Counter{static_cast<double>(pipeline_.air.total)};
    state.counters["pipeline_alu_instructions"] = benchmark::Counter{static_cast<double>(pipeline_.air.alu)};
    state.counters["pipeline_texture_instructions"] = benchmark::Counter{static_cast<double>(pipeline_.air.texture)};
    state.counters["pipeline_memory_instructions"] = benchmark::Counter{static_cast<double>(pipeline_.air.memory)};
    std::ranges::for_each(pass_ns_, [&](const auto& entry) { state.counters[std::format("pass_{}_ns", entry.first)] = benchmark::Counter{entry.second / frames_divisor}; });
    std::ranges::for_each(stage_ns_, [&](const auto& entry) { state.counters[std::format("stage_{}_ns", entry.first)] = benchmark::Counter{entry.second / frames_divisor}; });
    std::ranges::for_each(sample_reading_, [&](const Sample_buffer_reading& reading) {
        state.counters["sample_buffer_gpu_ns"] = benchmark::Counter{reading.gpu_ns};
        std::ranges::for_each(reading.total_cycles, [&](std::uint64_t val) { state.counters["gpu_cycles"] = benchmark::Counter{static_cast<double>(val)}; });
        std::ranges::for_each(reading.vertex_cycles, [&](std::uint64_t val) { state.counters["vertex_cycles"] = benchmark::Counter{static_cast<double>(val)}; });
        std::ranges::for_each(reading.fragment_cycles, [&](std::uint64_t val) { state.counters["fragment_cycles"] = benchmark::Counter{static_cast<double>(val)}; });
        std::ranges::for_each(reading.render_target_cycles, [&](std::uint64_t val) { state.counters["render_target_cycles"] = benchmark::Counter{static_cast<double>(val)}; });
        std::ranges::for_each(reading.compute_invocations, [&](std::uint64_t val) { state.counters["compute_invocations"] = benchmark::Counter{static_cast<double>(val)}; });
        std::ranges::for_each(reading.vertex_invocations, [&](std::uint64_t val) { state.counters["vertex_invocations"] = benchmark::Counter{static_cast<double>(val)}; });
        std::ranges::for_each(reading.fragment_invocations, [&](std::uint64_t val) { state.counters["fragment_invocations"] = benchmark::Counter{static_cast<double>(val)}; });
        std::ranges::for_each(reading.fragments_passed, [&](std::uint64_t val) { state.counters["fragments_passed"] = benchmark::Counter{static_cast<double>(val)}; });
    });
    std::ranges::for_each(options_.pixels > 0U ? std::optional{options_.pixels} : std::nullopt,
        [&](std::size_t pixels) { state.counters["mpix_per_sec"] = benchmark::Counter{static_cast<double>(state.iterations()) * static_cast<double>(pixels) / 1.0e6, benchmark::Counter::kIsRate}; });
    std::ranges::for_each(
        options_.bytes > 0U ? std::optional{options_.bytes} : std::nullopt, [&](std::size_t bytes) { state.SetBytesProcessed(state.iterations() * static_cast<std::int64_t>(bytes)); });
    std::ranges::for_each(
        options_.complexity > 0U ? std::optional{options_.complexity} : std::nullopt, [&](std::size_t complexity) { state.SetComplexityN(static_cast<benchmark::ComplexityN>(complexity)); });
}

auto Gpu_case::measure(benchmark::State& state) -> void {
    auto submit = [this] { return step(); };
    const double frequency = static_cast<double>([harness_.device() queryTimestampFrequency]);
    recording_ = false;
    schedule(1U);
    const auto warmed = frequency == 0.0 ? std::expected<double, std::string>{std::unexpect, "Metal did not report a GPU timestamp frequency"}
                                         : settle(submit).and_then([&](double seconds) -> std::expected<double, std::string> {
                                               const auto ticks = frequency * seconds;
                                               return ticks >= 0.5 && std::isfinite(ticks) ? [&] {
                                                   const auto minimum = static_cast<std::size_t>(std::ceil(timed_ticks / ticks));
                                                   const auto stride = frames_.size();
                                                   const auto repeats = 1U + ((minimum + stride - 2U) / stride) * stride;
                                                   schedule(repeats);
                                                   return repeats == 1U ? std::expected<double, std::string>{seconds} : settle(submit);
                                               }()
                                                                                           : std::expected<double, std::string>{std::unexpect, "GPU interval is shorter than one timestamp tick"};
                                           });
    NSUInteger allocated_delta = 0U;
    const auto matched = warmed
                             .transform_error([this](const std::string& failure) {
                                 return pending_
                                            ? drain()
                                                  .transform_error([&](const std::string& error) { return std::format("{} (waiting for the pending GPU commit also failed with {})", failure, error); })
                                                  .error_or(failure)
                                            : failure;
                             })
                             .and_then([&](double) {
                                 total_encode_ns_ = 0.0;
                                 total_cpu_wait_ns_ = 0.0;
                                 total_gpu_stall_ns_ = 0.0;
                                 recorded_frames_ = 0U;
                                 recorded_submissions_ = 0U;
                                 pass_ns_.clear();
                                 stage_ns_.clear();
                                 const NSUInteger allocated_before = harness_.device().currentAllocatedSize;
                                 recording_ = true;
                                 measure_gpu(state, submit);
                                 const auto drained = drain();
                                 recording_ = false;
                                 const NSUInteger allocated_after = harness_.device().currentAllocatedSize;
                                 allocated_delta = allocated_after > allocated_before ? allocated_after - allocated_before : 0U;
                                 return drained;
                             })
                             .and_then([this](std::size_t frame) { return digest_of(harness_, output_).transform([&](std::uint64_t value) { return value == expected_[frame]; }); });
    const bool ok = matched.value_or(false);
    verify_oracle(state, ok, matched ? std::string_view{"GPU output differs from the digest its frame produced before warmup"} : std::string_view{matched.error()});
    std::ranges::for_each(ok && !state.skipped() ? std::optional{allocated_delta} : std::nullopt, [&](NSUInteger delta) { record_counters(state, delta); });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto record_gpu_context() -> void {
    const auto device = test::metal::select_device();
    std::ranges::for_each(device ? std::optional{*device} : std::nullopt, [](id<MTLDevice> _Nonnull gpu) {
        const io_service_t accelerator = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AGXAccelerator"));
        const auto cores = accelerator == IO_OBJECT_NULL ? std::nullopt : registry_number(accelerator, CFSTR("gpu-core-count"));
        std::ranges::for_each(accelerator != IO_OBJECT_NULL ? std::optional{accelerator} : std::nullopt, [](io_service_t handle) { IOObjectRelease(handle); });
        const char* const name = gpu.name.UTF8String;
        const auto label = name == nullptr ? std::string_view{"Metal"} : std::string_view{name};
        const char* const arch_name = gpu.architecture.name.UTF8String;
        const Counter_capabilities caps = test::metal::query_counter_capabilities(gpu);
        benchmark::AddCustomContext("gpu", cores.transform([label](long long count) { return std::format("{} {}-core", label, count); }).value_or(std::string{label}));
        benchmark::AddCustomContext("gpu_arch", arch_name == nullptr ? std::string{"unknown"} : std::string{arch_name});
        benchmark::AddCustomContext("gpu_max_working_set_bytes", std::to_string(gpu.recommendedMaxWorkingSetSize));
        benchmark::AddCustomContext("gpu_max_threadgroup_bytes", std::to_string(gpu.maxThreadgroupMemoryLength));
        benchmark::AddCustomContext("gpu_timestamp_hz", std::to_string([gpu queryTimestampFrequency]));
        benchmark::AddCustomContext("gpu_counter_sets", counter_sets_summary(caps));
        benchmark::AddCustomContext("gpu_counter_sampling", sampling_points_summary(caps));
    });
}

}
