#include "metal/pipeline_metrics.hpp"

#import <Foundation/Foundation.h>
#include <mach-o/fat.h>
#include <mach-o/loader.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <format>
#include <optional>
#include <ranges>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace rasm::test::metal {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::uint32_t metal_fat_cigam = 0xBEBA'FECBU;

constexpr std::array<std::string_view, 4> stage_sections{"__compute", "__vertex", "__fragment", "__mesh"};

constexpr std::array<std::string_view, 7> memory_opcodes{
    "load",
    "store",
    "getelementptr",
    "atomicrmw",
    "cmpxchg",
    "fence",
    "alloca",
};

constexpr std::array<std::string_view, 36> alu_opcodes{
    "fadd",
    "fsub",
    "fmul",
    "fdiv",
    "frem",
    "fneg",
    "add",
    "sub",
    "mul",
    "udiv",
    "sdiv",
    "urem",
    "srem",
    "shl",
    "lshr",
    "ashr",
    "and",
    "or",
    "xor",
    "fcmp",
    "icmp",
    "select",
    "bitcast",
    "zext",
    "sext",
    "trunc",
    "fpext",
    "fptrunc",
    "sitofp",
    "uitofp",
    "fptosi",
    "fptoui",
    "extractelement",
    "insertelement",
    "shufflevector",
    "extractvalue",
};

constexpr std::array<std::string_view, 6> texture_calls{"texture", "sample", "read_", "write_", "get_width", "get_height"};

constexpr std::array<std::string_view, 3> memory_calls{"@air.atomic", "@air.wg.barrier", "@air.simdgroup"};

constexpr std::array<std::string_view, 7> alu_calls{"@air.fast_", "@air.precise_", "@air.clamp", "@air.fma", "@llvm.fma", "@air.min", "@air.max"};

// --- [MODELS] --------------------------------------------------------------------------

struct Slice_range {
    std::size_t offset;
    std::size_t size;
};

struct Macho_walk {
    std::size_t cursor;
    std::vector<section_64> sections{};
};

struct Captured_compiler {
    id<MTL4PipelineDataSetSerializer> _Nonnull serializer;
    id<MTL4Compiler> _Nonnull compiler;
};

struct Binary_archive_lookup {
    std::uint64_t bytes{};
    double lookup_ns{};
};

struct Air_parse_state {
    std::map<std::string, Air_counts, std::less<>> counts{};
    std::optional<std::string> active{};
};

// --- [SERVICES] ------------------------------------------------------------------------

class Temporary_archive {
public:
    explicit Temporary_archive(std::string_view entry)
        : url_{[NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"rasm_metal_%@_%@.metallib", ns_string(entry), NSUUID.UUID.UUIDString]]]} {}

    Temporary_archive(Temporary_archive&&) = delete;
    auto operator=(Temporary_archive&&) -> Temporary_archive& = delete;

    ~Temporary_archive() { [NSFileManager.defaultManager removeItemAtURL:url_ error:nil]; }

    auto url() const noexcept -> NSURL* _Nonnull { return url_; }

    auto contents() const -> NSData* _Nullable { return [NSData dataWithContentsOfURL:url_]; }

private:
    NSURL* _Nonnull url_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename T>
auto load_at(std::span<const std::byte> bytes, std::size_t offset) -> std::optional<T> {
    return offset <= bytes.size() && sizeof(T) <= bytes.size() - offset ? [&] {
        std::array<std::byte, sizeof(T)> raw{};
        std::ranges::copy(bytes.subspan(offset, sizeof(T)), raw.begin());
        return std::optional{std::bit_cast<T>(raw)};
    }()
                                                                        : std::nullopt;
}

auto fixed_name(std::span<const char, 16> chars) -> std::string_view {
    const auto zero = std::ranges::find(chars, '\0');
    return std::string_view{chars.data(), static_cast<std::size_t>(zero - chars.begin())};
}

auto sections_of(std::span<const std::byte> object) -> std::vector<section_64> {
    const auto header = load_at<mach_header_64>(object, 0U).and_then([](const mach_header_64& held) { return held.magic == MH_MAGIC_64 ? std::optional{held} : std::nullopt; });
    const auto commands = std::views::indices(header ? header->ncmds : 0U);
    return std::ranges::fold_left(commands, Macho_walk{.cursor = sizeof(mach_header_64)}, [object](Macho_walk held, std::uint32_t) {
        const auto command = load_at<load_command>(object, held.cursor);
        const auto segment = command && command->cmd == LC_SEGMENT_64 ? load_at<segment_command_64>(object, held.cursor) : std::nullopt;
        const bool valid = command && command->cmdsize != 0U && command->cmdsize <= object.size() - held.cursor;
        held.sections.append_range(std::views::indices(valid && segment ? segment->nsects : 0U) | std::views::transform([object, cursor = held.cursor](std::uint32_t at) {
            return load_at<section_64>(object, cursor + sizeof(segment_command_64) + (std::size_t{at} * sizeof(section_64))).value_or(section_64{});
        }));
        held.cursor = valid ? held.cursor + command->cmdsize : object.size();
        return held;
    }).sections;
}

auto code_bytes_of(std::span<const std::byte> object) -> std::uint64_t {
    return std::ranges::fold_left(sections_of(object), 0ULL, [](std::uint64_t sum, const section_64& section) {
        return sum + (fixed_name(section.segname) == SEG_TEXT && fixed_name(section.sectname) == SECT_TEXT ? section.size : 0ULL);
    });
}

auto parse_gpu_slice(std::span<const std::byte> slice) -> Binary_sizes {
    auto stages = sections_of(slice) | std::views::filter([](const section_64& section) { return std::ranges::contains(stage_sections, fixed_name(section.sectname)); });
    return std::ranges::fold_left(stages, Binary_sizes{}, [slice](Binary_sizes held, const section_64& section) {
        const bool bounded = section.offset <= slice.size() && section.size <= slice.size() - section.offset;
        held.binary_bytes += section.size;
        held.code_bytes += bounded ? code_bytes_of(slice.subspan(section.offset, section.size)) : 0ULL;
        return held;
    });
}

auto fat_slices(std::span<const std::byte> bytes) -> std::vector<Slice_range> {
    const auto header = load_at<fat_header>(bytes, 0U).value_or(fat_header{});
    const auto listed = [&]<typename Arch>(std::type_identity<Arch>) {
        return std::views::indices(std::byteswap(header.nfat_arch)) | std::views::transform([bytes](std::uint32_t at) {
            const auto arch = load_at<Arch>(bytes, sizeof(fat_header) + (std::size_t{at} * sizeof(Arch))).value_or(Arch{});
            return Slice_range{.offset = std::byteswap(arch.offset), .size = std::byteswap(arch.size)};
        }) | std::ranges::to<std::vector>();
    };
    return header.magic == FAT_CIGAM_64                                   ? listed(std::type_identity<fat_arch_64>{})
           : header.magic == FAT_CIGAM || header.magic == metal_fat_cigam ? listed(std::type_identity<fat_arch>{})
                                                                          : std::vector<Slice_range>{{.offset = 0U, .size = bytes.size()}};
}

auto extract_defined_name(std::string_view line) -> std::optional<std::string> {
    const bool is_define = line.starts_with("define ");
    const auto at_pos = is_define ? line.find('@') : std::string_view::npos;
    const auto open_pos = at_pos != std::string_view::npos ? line.find('(', at_pos + 1U) : std::string_view::npos;
    return open_pos != std::string_view::npos && open_pos > at_pos + 1U ? [&] {
        const std::string_view raw = line.substr(at_pos + 1U, open_pos - at_pos - 1U);
        const bool quoted = raw.size() >= 2U && raw.front() == '"' && raw.back() == '"';
        return std::optional{std::string{quoted ? raw.substr(1U, raw.size() - 2U) : raw}};
    }()
                                                                        : std::nullopt;
}

auto trimmed_opcode(std::string_view instruction) -> std::string_view {
    const auto eq_pos = instruction.find(" = ");
    const std::string_view rhs = eq_pos != std::string_view::npos ? instruction.substr(eq_pos + 3U) : instruction;
    const auto non_space = rhs.find_first_not_of(' ');
    const std::string_view started = non_space != std::string_view::npos ? rhs.substr(non_space) : std::string_view{};
    const auto after_tail = started.starts_with("tail ") ? started.substr(5U) : started;
    const auto end = after_tail.find(' ');
    return end != std::string_view::npos ? after_tail.substr(0U, end) : after_tail;
}

auto mentions(std::string_view line, std::span<const std::string_view> calls) -> bool {
    return std::ranges::any_of(calls, [line](std::string_view call) { return line.contains(call); });
}

auto classify_air_line(std::string_view line) -> Air_counts {
    const bool is_instruction = line.size() >= 3U && line[0] == ' ' && line[1] == ' ' && line[2] != ' ' && line[2] != ';' && !line.contains(':');
    return !is_instruction ? Air_counts{} : [&] {
        const std::string_view opcode = trimmed_opcode(line);
        const bool is_texture = line.contains("@air.") && mentions(line, texture_calls);
        const bool is_memory = !is_texture && (std::ranges::contains(memory_opcodes, opcode) || mentions(line, memory_calls));
        const bool is_alu = !is_texture && !is_memory && (std::ranges::contains(alu_opcodes, opcode) || mentions(line, alu_calls));
        return Air_counts{.total = 1ULL, .alu = is_alu ? 1ULL : 0ULL, .texture = is_texture ? 1ULL : 0ULL, .memory = is_memory ? 1ULL : 0ULL};
    }();
}

auto disassemble_metallib(const std::filesystem::path& library_path) -> std::string {
    @autoreleasepool {
        NSTask* const task = [NSTask new];
        task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/xcrun"];
        task.arguments = @[ @"metal-objdump", @"--metallib", @"-d", ns_string(library_path.string()) ];
        NSPipe* const output_pipe = [NSPipe pipe];
        NSPipe* const error_pipe = [NSPipe pipe];
        task.standardOutput = output_pipe;
        task.standardError = error_pipe;
        NSError* launch_error = nil;
        const BOOL launched = [task launchAndReturnError:&launch_error];
        return launched == YES && launch_error == nil ? [&] {
            NSData* const raw = [output_pipe.fileHandleForReading readDataToEndOfFile];
            [task waitUntilExit];
            std::string text;
            text.resize_and_overwrite(task.terminationStatus == 0 ? raw.length : 0U, [raw](char* into, std::size_t size) {
                [raw getBytes:into length:size];
                return size;
            });
            return text;
        }()
                                                      : std::string{};
    }
}

auto archive_sizes(NSData* _Nullable archive) -> Binary_sizes {
    std::vector<std::byte> bytes(archive.length);
    [archive getBytes:bytes.data() length:bytes.size()];
    return parse_metal_archive_sizes(bytes);
}

auto capturing_compiler(id<MTLDevice> _Nonnull device) -> std::expected<Captured_compiler, Compute_error> {
    MTL4PipelineDataSetSerializerDescriptor* const captured = [MTL4PipelineDataSetSerializerDescriptor new];
    captured.configuration = MTL4PipelineDataSetSerializerConfigurationCaptureBinaries;
    MTL4CompilerDescriptor* const descriptor = [MTL4CompilerDescriptor new];
    descriptor.pipelineDataSetSerializer = [device newPipelineDataSetSerializerWithDescriptor:captured];
    NSError* error = nil;
    const auto compiler = [device newCompilerWithDescriptor:descriptor error:&error];
    return present(compiler, Compute_failure::pipeline, "Cannot create capturing MTL4Compiler", error).transform([descriptor](id<MTL4Compiler> _Nonnull made) {
        return Captured_compiler{.serializer = static_cast<id<MTL4PipelineDataSetSerializer> _Nonnull>(descriptor.pipelineDataSetSerializer), .compiler = made};
    });
}

auto flushed(id<MTL4PipelineDataSetSerializer> _Nonnull serializer, const Temporary_archive& archive) -> std::expected<void, Compute_error> {
    NSError* error = nil;
    const BOOL written = [serializer serializeAsArchiveAndFlushToURL:archive.url() error:&error];
    return require(written == YES, Compute_failure::pipeline, "Cannot serialize MTL4Archive", error);
}

template <std::invocable<id<MTL4Compiler>> Compile>
auto compiled_sizes(const Compute_harness& harness, std::string_view entry, Compile compile) -> Binary_sizes {
    @autoreleasepool {
        return capturing_compiler(harness.device())
            .and_then([&](const Captured_compiler& captured) {
                const Temporary_archive archive{entry};
                return std::invoke(compile, captured.compiler).and_then([&](const auto&) { return flushed(captured.serializer, archive); }).transform([&] {
                    return archive_sizes(archive.contents());
                });
            })
            .value_or(Binary_sizes{});
    }
}

auto binary_archive_lookup(const Compute_harness& harness, std::string_view entry, const std::function<std::chrono::steady_clock::time_point()>& clock)
    -> std::expected<Binary_archive_lookup, Compute_error> {
    const id<MTLDevice> device = harness.device();
    const Temporary_archive stored{entry};
    MTLComputePipelineDescriptor* const pipeline = [MTLComputePipelineDescriptor new];
    const auto opened = [device](NSURL* _Nullable url) {
        MTLBinaryArchiveDescriptor* const descriptor = [MTLBinaryArchiveDescriptor new];
        descriptor.url = url;
        NSError* error = nil;
        const auto archive = [device newBinaryArchiveWithDescriptor:descriptor error:&error];
        return present(archive, Compute_failure::pipeline, "Cannot open MTLBinaryArchive", error);
    };
    return present([harness.library() newFunctionWithName:ns_string(entry)], Compute_failure::function, std::format("No Metal function named {}", entry))
        .and_then([&](id<MTLFunction> _Nonnull function) {
            pipeline.computeFunction = function;
            return opened(nil);
        })
        .and_then([&](id<MTLBinaryArchive> _Nonnull archive) {
            NSError* error = nil;
            const BOOL written = [archive addComputePipelineFunctionsWithDescriptor:pipeline error:&error] && [archive serializeToURL:stored.url() error:&error];
            return require(written == YES, Compute_failure::pipeline, "Cannot serialize MTLBinaryArchive", error);
        })
        .and_then([&] { return opened(stored.url()); })
        .and_then([&](id<MTLBinaryArchive> _Nonnull archive) {
            pipeline.binaryArchives = @[ archive ];
            NSError* error = nil;
            const auto start = clock();
            const auto made = [device newComputePipelineStateWithDescriptor:pipeline options:MTLPipelineOptionFailOnBinaryArchiveMiss reflection:nil error:&error];
            const double lookup_ns = std::chrono::duration<double, std::nano>{clock() - start}.count();
            return present(made, Compute_failure::pipeline, std::format("MTLBinaryArchive lookup missed {}", entry), error).transform([&](id<MTLComputePipelineState> _Nonnull) {
                return Binary_archive_lookup{.bytes = stored.contents().length, .lookup_ns = lookup_ns};
            });
        });
}

auto compiled(id<MTL4Compiler> _Nonnull compiler, MTL4ComputePipelineDescriptor* _Nonnull descriptor, MTL4CompilerTaskOptions* _Nullable options, std::string detail)
    -> std::expected<id<MTLComputePipelineState>, Compute_error> {
    NSError* error = nil;
    const auto made = [compiler newComputePipelineStateWithDescriptor:descriptor compilerTaskOptions:options error:&error];
    return present(made, Compute_failure::pipeline, std::move(detail), error);
}

auto sum_air(Air_counts lhs, Air_counts rhs) noexcept -> Air_counts {
    return Air_counts{
        .total = lhs.total + rhs.total,
        .alu = lhs.alu + rhs.alu,
        .texture = lhs.texture + rhs.texture,
        .memory = lhs.memory + rhs.memory,
    };
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto parse_metal_archive_sizes(std::span<const std::byte> archive_bytes) -> Binary_sizes {
    const auto slices = fat_slices(archive_bytes);
    const Binary_sizes summed = std::ranges::fold_left(slices, Binary_sizes{}, [&](Binary_sizes held, Slice_range range) {
        const bool valid = range.offset <= archive_bytes.size() && range.size <= archive_bytes.size() - range.offset;
        const Binary_sizes piece = valid ? parse_gpu_slice(archive_bytes.subspan(range.offset, range.size)) : Binary_sizes{};
        return Binary_sizes{
            .archive_bytes = 0ULL,
            .binary_bytes = held.binary_bytes + piece.binary_bytes,
            .code_bytes = held.code_bytes + piece.code_bytes,
        };
    });
    return Binary_sizes{.archive_bytes = archive_bytes.size(), .binary_bytes = summed.binary_bytes, .code_bytes = summed.code_bytes};
}

auto parse_air_disassembly(std::string_view text) -> std::map<std::string, Air_counts, std::less<>> {
    return std::ranges::fold_left(text | std::views::split('\n'), Air_parse_state{}, [](Air_parse_state state, auto raw_line) {
        const std::string_view line{raw_line.begin(), raw_line.end()};
        state.active = line.starts_with('}') ? std::nullopt : extract_defined_name(line).or_else([&state] { return state.active; });
        std::ranges::for_each(state.active, [&state, line](const std::string& name) {
            Air_counts& held = state.counts[name];
            held = sum_air(held, classify_air_line(line));
        });
        return state;
    }).counts;
}

// --- [SERVICES] ------------------------------------------------------------------------

auto Pipeline_inspector::open(const Compute_harness& harness) -> Pipeline_inspector { return Pipeline_inspector{harness, parse_air_disassembly(disassemble_metallib(harness.library_path()))}; }

auto Pipeline_inspector::air_of(std::string_view entry) const -> Air_counts {
    const auto found = air_table_.find(entry);
    return found != air_table_.end() ? found->second : Air_counts{};
}

template <std::invocable Measure>
auto Pipeline_inspector::sizes_of(const std::string& key, Measure measure) -> Binary_sizes {
    const auto found = binary_cache_.find(key);
    return found != binary_cache_.end() ? found->second : binary_cache_.emplace(key, std::invoke(measure)).first->second;
}

auto Pipeline_inspector::inspect_kernel(const Kernel& kernel) -> Pipeline_metrics {
    const Dispatch& dispatch = kernel.dispatch;
    const Binary_sizes sizes = sizes_of(pipeline_key(dispatch), [&] {
        return compiled_sizes(harness_, dispatch.entry, [&](id<MTL4Compiler> _Nonnull compiler) {
            return pipeline_descriptor(harness_.library(), dispatch).and_then([&](MTL4ComputePipelineDescriptor* _Nonnull descriptor) { return compiled(compiler, descriptor, nil, dispatch.entry); });
        });
    });
    const NSUInteger dynamic_tg = std::ranges::fold_left(dispatch.threadgroup_memory, NSUInteger{0U}, [](NSUInteger sum, const Threadgroup_memory& item) { return sum + item.length; });
    const NSUInteger max_threads = kernel.pipeline.maxTotalThreadsPerThreadgroup;
    const NSUInteger device_max = harness_.device().maxThreadsPerThreadgroup.width;
    return Pipeline_metrics{
        .occupancy_ratio = device_max > 0U ? static_cast<double>(max_threads) / static_cast<double>(device_max) : 0.0,
        .max_threads_per_threadgroup = max_threads,
        .simd_width = kernel.pipeline.threadExecutionWidth,
        .threadgroup_bytes = kernel.pipeline.staticThreadgroupMemoryLength + dynamic_tg,
        .tile_bytes = [kernel.pipeline imageblockMemoryLengthForDimensions:kernel.group],
        .allocated_bytes = kernel.pipeline.allocatedSize,
        .archive_bytes = sizes.archive_bytes,
        .binary_bytes = sizes.binary_bytes,
        .code_bytes = sizes.code_bytes,
        .air = std::ranges::fold_left(
            dispatch.stitched.value_or(Stitched_graph{}).steps, air_of(dispatch.entry), [this](Air_counts held, const std::string& step) { return sum_air(held, air_of(step)); }),
    };
}

auto Pipeline_inspector::inspect_draw(const Compiled_draw& compiled_draw) -> Pipeline_metrics {
    const Render_draw& draw = compiled_draw.draw;
    const id<MTLRenderPipelineState> pipeline = compiled_draw.pipeline;
    const Binary_sizes sizes = sizes_of(pipeline_key(draw, compiled_draw.color_formats), [&] {
        return compiled_sizes(harness_, draw.fragment_entry, [&](id<MTL4Compiler> _Nonnull compiler) {
            return pipeline_descriptor(harness_.library(), draw, compiled_draw.color_formats).and_then([&](MTL4RenderPipelineDescriptor* _Nonnull descriptor) {
                NSError* error = nil;
                const auto made = [compiler newRenderPipelineStateWithDescriptor:descriptor compilerTaskOptions:nil error:&error];
                return present(made, Compute_failure::pipeline, draw.fragment_entry, error);
            });
        });
    });
    const NSUInteger max_threads = pipeline.maxTotalThreadsPerThreadgroup;
    const NSUInteger device_max = harness_.device().maxThreadsPerThreadgroup.width;
    return Pipeline_metrics{
        .occupancy_ratio = device_max > 0U ? static_cast<double>(max_threads) / static_cast<double>(device_max) : 0.0,
        .max_threads_per_threadgroup = max_threads,
        .simd_width = pipeline.meshThreadExecutionWidth,
        .threadgroup_bytes = 0U,
        .tile_bytes = pipeline.imageblockSampleLength,
        .allocated_bytes = pipeline.allocatedSize,
        .archive_bytes = sizes.archive_bytes,
        .binary_bytes = sizes.binary_bytes,
        .code_bytes = sizes.code_bytes,
        .air = sum_air(air_of(draw.vertex_entry), air_of(draw.fragment_entry)),
    };
}

auto Pipeline_inspector::inspect_graph(std::span<const std::variant<Kernel, Fill, Copy, Compiled_render>> commands) -> Pipeline_metrics {
    std::map<std::string, Pipeline_metrics, std::less<>> pipelines{};
    const Overloaded inspect{
        [&](const Kernel& kernel) { pipelines.insert_or_assign(pipeline_key(kernel.dispatch), inspect_kernel(kernel)); },
        [&](const Compiled_render& render) {
            std::ranges::for_each(
                render.draws, [&](const Compiled_draw& compiled_draw) { pipelines.insert_or_assign(pipeline_key(compiled_draw.draw, compiled_draw.color_formats), inspect_draw(compiled_draw)); });
        },
        [](const Fill&) {},
        [](const Copy&) {},
    };
    std::ranges::for_each(commands, [&inspect](const auto& command) { command.visit(inspect); });
    const auto joined = [](const Pipeline_metrics& held, const Pipeline_metrics& item) {
        return Pipeline_metrics{
            .occupancy_ratio = std::min(held.occupancy_ratio, item.occupancy_ratio),
            .max_threads_per_threadgroup = std::min(held.max_threads_per_threadgroup, item.max_threads_per_threadgroup),
            .simd_width = std::min(held.simd_width, item.simd_width),
            .threadgroup_bytes = std::max(held.threadgroup_bytes, item.threadgroup_bytes),
            .tile_bytes = std::max(held.tile_bytes, item.tile_bytes),
            .allocated_bytes = held.allocated_bytes + item.allocated_bytes,
            .archive_bytes = held.archive_bytes + item.archive_bytes,
            .binary_bytes = held.binary_bytes + item.binary_bytes,
            .code_bytes = held.code_bytes + item.code_bytes,
            .air = sum_air(held.air, item.air),
        };
    };
    return std::ranges::fold_left(pipelines | std::views::values, std::optional<Pipeline_metrics>{}, [&joined](const std::optional<Pipeline_metrics>& held, const Pipeline_metrics& item) {
        return std::optional{held ? joined(*held, item) : item};
    }).value_or(Pipeline_metrics{});
}

auto Pipeline_inspector::measure_compile(const Dispatch& dispatch, const std::function<std::chrono::steady_clock::time_point()>& clock, std::uint32_t cold_salt) const
    -> std::expected<Compile_metrics, Compute_error> {
    @autoreleasepool {
        const id<MTLDevice> device = harness_.device();
        Dispatch salted = dispatch;
        std::ranges::for_each(salted.constants | std::views::take(cold_salt != 0U ? 1 : 0), [cold_salt](Function_constant& constant) { constant.value = cold_salt; });
        const auto timed = [&](id<MTL4Compiler> _Nonnull compiler, MTL4ComputePipelineDescriptor* _Nonnull descriptor, MTL4CompilerTaskOptions* _Nullable options, std::string_view phase) {
            const auto start = clock();
            const auto made = compiled(compiler, descriptor, options, std::format("{} compile failed for {}", phase, dispatch.entry));
            const double elapsed_ns = std::chrono::duration<double, std::nano>{clock() - start}.count();
            return made.transform([elapsed_ns](id<MTLComputePipelineState>) { return elapsed_ns; });
        };
        return pipeline_descriptor(harness_.library(), salted).and_then([&](MTL4ComputePipelineDescriptor* _Nonnull descriptor) {
            return capturing_compiler(device).and_then([&](const Captured_compiler& captured) {
                const Temporary_archive stored{dispatch.entry};
                Compile_metrics metrics{};
                return timed(captured.compiler, descriptor, nil, "Cold")
                    .and_then([&](double cold_ns) {
                        metrics.cold_ns = cold_ns;
                        return flushed(captured.serializer, stored);
                    })
                    .and_then([&] {
                        const Binary_sizes sizes = archive_sizes(stored.contents());
                        metrics.archive_bytes = sizes.archive_bytes;
                        metrics.binary_bytes = sizes.binary_bytes;
                        metrics.code_bytes = sizes.code_bytes;
                        NSError* error = nil;
                        const auto archive = [device newArchiveWithURL:stored.url() error:&error];
                        return present(archive, Compute_failure::pipeline, "Cannot open MTL4Archive", error);
                    })
                    .and_then([&](id<MTL4Archive> _Nonnull archive) {
                        MTL4CompilerTaskOptions* const options = [MTL4CompilerTaskOptions new];
                        options.lookupArchives = @[ archive ];
                        NSError* error = nil;
                        const auto compiler = [device newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&error];
                        return present(compiler, Compute_failure::pipeline, "Cannot create MTL4Compiler", error).and_then([&](id<MTL4Compiler> _Nonnull made) {
                            return timed(made, descriptor, options, "MTL4Archive lookup");
                        });
                    })
                    .and_then([&](double archive_ns) {
                        metrics.archive_ns = archive_ns;
                        return dispatch.stitched || !dispatch.constants.empty() ? std::expected<Binary_archive_lookup, Compute_error>{} : binary_archive_lookup(harness_, dispatch.entry, clock);
                    })
                    .and_then([&](const Binary_archive_lookup& lookup) {
                        metrics.binary_archive_bytes = lookup.bytes;
                        metrics.binary_archive_ns = lookup.lookup_ns;
                        return timed(captured.compiler, descriptor, nil, "Cached");
                    })
                    .transform([&](double cached_ns) {
                        metrics.cached_ns = cached_ns;
                        return metrics;
                    });
            });
        });
    }
}

}
