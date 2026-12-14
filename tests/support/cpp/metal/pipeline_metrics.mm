#include "metal/pipeline_metrics.hpp"

#import <Foundation/Foundation.h>
#include <libkern/OSByteOrder.h>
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

// --- [MODELS] --------------------------------------------------------------------------

struct Slice_range {
    std::size_t offset;
    std::size_t size;
};

struct Macho_walk {
    std::size_t cursor;
    std::uint64_t binary_bytes;
    std::uint64_t code_bytes;
};

struct Air_parse_state {
    std::map<std::string, Air_counts, std::less<>> counts{};
    std::optional<std::string> active{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto ns_string(std::string_view text) -> NSString* _Nonnull {
    NSString* const created = [[NSString alloc] initWithBytes:text.data() length:text.size() encoding:NSUTF8StringEncoding];
    return created == nil ? @"" : created;
}

template <typename T>
auto load_at(std::span<const std::byte> bytes, std::size_t offset) -> std::optional<T> {
    return offset <= bytes.size() && sizeof(T) <= bytes.size() - offset ? [&] {
        std::array<std::byte, sizeof(T)> raw{};
        std::ranges::copy(bytes.subspan(offset, sizeof(T)), raw.begin());
        return std::optional{std::bit_cast<T>(raw)};
    }()
                                                                        : std::nullopt;
}

auto fixed_name(const char (&chars)[16]) -> std::string_view {
    const auto span = std::span<const char, 16>{chars};
    const auto zero = std::ranges::find(span, '\0');
    return std::string_view{span.data(), static_cast<std::size_t>(zero - span.begin())};
}

auto parse_inner_code_bytes(std::span<const std::byte> object_bytes) -> std::uint64_t {
    const auto header = load_at<mach_header_64>(object_bytes, 0U);
    return header && header->magic == MH_MAGIC_64 ? [&] {
        const auto walked =
            std::ranges::fold_left(std::views::indices(header->ncmds), Macho_walk{.cursor = sizeof(mach_header_64), .binary_bytes = 0ULL, .code_bytes = 0ULL}, [&](Macho_walk held, std::uint32_t) {
                const auto cmd = load_at<load_command>(object_bytes, held.cursor);
                return !cmd || cmd->cmdsize == 0U || cmd->cmdsize > object_bytes.size() - held.cursor
                           ? Macho_walk{.cursor = object_bytes.size(), .binary_bytes = 0ULL, .code_bytes = held.code_bytes}
                           : [&] {
                                 const auto seg = cmd->cmd == LC_SEGMENT_64 ? load_at<segment_command_64>(object_bytes, held.cursor) : std::nullopt;
                                 const std::uint64_t added = seg ? std::ranges::fold_left(std::views::indices(seg->nsects),
                                                                       0ULL,
                                                                       [&](std::uint64_t sum, std::uint32_t idx) {
                                                                           const auto sect =
                                                                               load_at<section_64>(object_bytes, held.cursor + sizeof(segment_command_64) + (std::size_t{idx} * sizeof(section_64)));
                                                                           const bool is_text = sect && fixed_name(sect->segname) == "__TEXT" && fixed_name(sect->sectname) == "__text";
                                                                           return sum + (is_text ? sect->size : 0ULL);
                                                                       })
                                                                 : 0ULL;
                                 return Macho_walk{.cursor = held.cursor + cmd->cmdsize, .binary_bytes = 0ULL, .code_bytes = held.code_bytes + added};
                             }();
            });
        return walked.code_bytes;
    }()
                                                  : 0ULL;
}

auto parse_gpu_slice(std::span<const std::byte> slice) -> Binary_sizes {
    const auto header = load_at<mach_header_64>(slice, 0U);
    return header && header->magic == MH_MAGIC_64 ? [&] {
        const auto walked =
            std::ranges::fold_left(std::views::indices(header->ncmds), Macho_walk{.cursor = sizeof(mach_header_64), .binary_bytes = 0ULL, .code_bytes = 0ULL}, [&](Macho_walk held, std::uint32_t) {
                const auto cmd = load_at<load_command>(slice, held.cursor);
                return !cmd || cmd->cmdsize == 0U || cmd->cmdsize > slice.size() - held.cursor
                           ? Macho_walk{.cursor = slice.size(), .binary_bytes = held.binary_bytes, .code_bytes = held.code_bytes}
                           : [&] {
                                 const auto seg = cmd->cmd == LC_SEGMENT_64 ? load_at<segment_command_64>(slice, held.cursor) : std::nullopt;
                                 const auto step = seg ? std::ranges::fold_left(std::views::indices(seg->nsects),
                                                             Binary_sizes{},
                                                             [&](Binary_sizes sum, std::uint32_t idx) {
                                                                 const auto sect = load_at<section_64>(slice, held.cursor + sizeof(segment_command_64) + (std::size_t{idx} * sizeof(section_64)));
                                                                 const bool stage_obj = sect
                                                                                        && (fixed_name(sect->sectname) == "__compute" || fixed_name(sect->sectname) == "__vertex"
                                                                                            || fixed_name(sect->sectname) == "__fragment" || fixed_name(sect->sectname) == "__mesh");
                                                                 const bool bounded = stage_obj && sect->offset <= slice.size() && sect->size <= slice.size() - sect->offset;
                                                                 const std::uint64_t inner = bounded ? parse_inner_code_bytes(slice.subspan(sect->offset, sect->size)) : 0ULL;
                                                                 return Binary_sizes{
                                                                     .archive_bytes = 0ULL,
                                                                     .binary_bytes = sum.binary_bytes + (stage_obj ? sect->size : 0ULL),
                                                                     .code_bytes = sum.code_bytes + inner,
                                                                 };
                                                             })
                                                       : Binary_sizes{};
                                 return Macho_walk{
                                     .cursor = held.cursor + cmd->cmdsize,
                                     .binary_bytes = held.binary_bytes + step.binary_bytes,
                                     .code_bytes = held.code_bytes + step.code_bytes,
                                 };
                             }();
            });
        return Binary_sizes{.archive_bytes = 0ULL, .binary_bytes = walked.binary_bytes, .code_bytes = walked.code_bytes};
    }()
                                                  : Binary_sizes{};
}

auto fat_slices(std::span<const std::byte> bytes) -> std::vector<Slice_range> {
    const auto header = load_at<fat_header>(bytes, 0U);
    const bool is_64 = header && header->magic == FAT_CIGAM_64;
    const bool is_32 = header && (header->magic == FAT_CIGAM || header->magic == metal_fat_cigam);
    const std::uint32_t count = (is_64 || is_32) ? OSSwapBigToHostInt32(header->nfat_arch) : 0U;
    return is_64   ? std::views::indices(count) | std::views::transform([&](std::uint32_t idx) -> Slice_range {
        const auto arch = load_at<fat_arch_64>(bytes, sizeof(fat_header) + (std::size_t{idx} * sizeof(fat_arch_64)));
        return arch ? Slice_range{.offset = static_cast<std::size_t>(OSSwapBigToHostInt64(arch->offset)), .size = static_cast<std::size_t>(OSSwapBigToHostInt64(arch->size))}
                    : Slice_range{.offset = 0U, .size = 0U};
    }) | std::ranges::to<std::vector>()
           : is_32 ? std::views::indices(count) | std::views::transform([&](std::uint32_t idx) -> Slice_range {
                 const auto arch = load_at<fat_arch>(bytes, sizeof(fat_header) + (std::size_t{idx} * sizeof(fat_arch)));
                 return arch ? Slice_range{.offset = static_cast<std::size_t>(OSSwapBigToHostInt32(arch->offset)), .size = static_cast<std::size_t>(OSSwapBigToHostInt32(arch->size))}
                             : Slice_range{.offset = 0U, .size = 0U};
             }) | std::ranges::to<std::vector>()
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

auto classify_air_line(std::string_view line) -> Air_counts {
    const bool is_instruction = line.size() >= 3U && line[0] == ' ' && line[1] == ' ' && line[2] != ' ' && line[2] != ';' && line.find(':') == std::string_view::npos;
    return !is_instruction ? Air_counts{} : [&] {
        const std::string_view opcode = trimmed_opcode(line);
        const bool is_texture = line.find("@air.") != std::string_view::npos
                                && (line.find("texture") != std::string_view::npos || line.find("sample") != std::string_view::npos || line.find("read_") != std::string_view::npos
                                    || line.find("write_") != std::string_view::npos || line.find("get_width") != std::string_view::npos || line.find("get_height") != std::string_view::npos);
        const bool is_memory = !is_texture
                               && (std::ranges::contains(memory_opcodes, opcode) || line.find("@air.atomic") != std::string_view::npos || line.find("@air.wg.barrier") != std::string_view::npos
                                   || line.find("@air.simdgroup") != std::string_view::npos);
        const bool is_alu = !is_texture && !is_memory
                            && (std::ranges::contains(alu_opcodes, opcode) || line.find("@air.fast_") != std::string_view::npos || line.find("@air.precise_") != std::string_view::npos
                                || line.find("@air.clamp") != std::string_view::npos || line.find("@air.fma") != std::string_view::npos || line.find("@llvm.fma") != std::string_view::npos
                                || line.find("@air.min") != std::string_view::npos || line.find("@air.max") != std::string_view::npos);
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
            return task.terminationStatus == 0 && raw != nil ? std::string{static_cast<const char*>(raw.bytes), raw.length} : std::string{};
        }()
                                                      : std::string{};
    }
}

auto unique_archive_url(std::string_view stem) -> NSURL* _Nonnull {
    NSString* const filename = [NSString stringWithFormat:@"rasm_metal_%@_%@.metallib", ns_string(stem), [[NSUUID UUID] UUIDString]];
    return [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:filename]];
}

auto read_and_remove_archive(NSURL* _Nonnull url) -> Binary_sizes {
    NSData* const data = [NSData dataWithContentsOfURL:url];
    [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
    return data == nil ? Binary_sizes{} : parse_metal_archive_sizes(std::span<const std::byte>{static_cast<const std::byte*>(data.bytes), data.length});
}

auto make_compute_descriptor(id<MTLLibrary> _Nonnull library, std::string_view entry, std::span<const Function_constant> constants, const std::optional<Stitched_graph>& stitched)
    -> MTL4ComputePipelineDescriptor* _Nonnull {
    MTL4LibraryFunctionDescriptor* const base = [MTL4LibraryFunctionDescriptor new];
    base.name = ns_string(entry);
    base.library = library;
    MTL4FunctionDescriptor* const fn_desc = constants.empty() ? static_cast<MTL4FunctionDescriptor* _Nonnull>(base) : [&]()->MTL4FunctionDescriptor* _Nonnull {
        MTLFunctionConstantValues* const values = [MTLFunctionConstantValues new];
        std::ranges::for_each(constants, [values](const Function_constant& item) {
            const Overloaded assign{
                [values, index = item.index](bool flag) {
                    const BOOL raw = flag ? YES : NO;
                    [values setConstantValue:&raw type:MTLDataTypeBool atIndex:index];
                },
                [values, index = item.index](std::uint32_t value) { [values setConstantValue:&value type:MTLDataTypeUInt atIndex:index]; },
                [values, index = item.index](std::int32_t value) { [values setConstantValue:&value type:MTLDataTypeInt atIndex:index]; },
                [values, index = item.index](float value) { [values setConstantValue:&value type:MTLDataTypeFloat atIndex:index]; },
            };
            item.value.visit(assign);
        });
        MTL4SpecializedFunctionDescriptor* const specialized = [MTL4SpecializedFunctionDescriptor new];
        specialized.functionDescriptor = base;
        specialized.constantValues = values;
        return specialized;
    }
    ();
    MTL4ComputePipelineDescriptor* const descriptor = [MTL4ComputePipelineDescriptor new];
    descriptor.computeFunctionDescriptor = fn_desc;
    std::ranges::for_each(stitched, [&](const Stitched_graph& graph_spec) {
        MTLFunctionStitchingInputNode* const color_arg = [[MTLFunctionStitchingInputNode alloc] initWithArgumentIndex:0U];
        MTLFunctionStitchingInputNode* const position_arg = [[MTLFunctionStitchingInputNode alloc] initWithArgumentIndex:1U];
        MTLFunctionStitchingInputNode* const extent_arg = [[MTLFunctionStitchingInputNode alloc] initWithArgumentIndex:2U];
        MTLFunctionStitchingInputNode* const record_arg = [[MTLFunctionStitchingInputNode alloc] initWithArgumentIndex:3U];
        NSMutableArray<MTLFunctionStitchingFunctionNode*>* const nodes = [NSMutableArray new];
        MTLFunctionStitchingFunctionNode* const first = [[MTLFunctionStitchingFunctionNode alloc] initWithName:ns_string(graph_spec.steps.front())
                                                                                                     arguments:@[ color_arg, position_arg, extent_arg, record_arg ]
                                                                                           controlDependencies:@[]];
        [nodes addObject:first];
        struct Chain_state {
            id<MTLFunctionStitchingNode> _Nonnull color;
            id<MTLFunctionStitchingNode> _Nonnull record;
        };
        const Chain_state final_state =
            std::ranges::fold_left(graph_spec.steps | std::views::drop(1U), Chain_state{.color = first, .record = record_arg}, [&](Chain_state held, const std::string& step_name) {
                MTLFunctionStitchingFunctionNode* const advance = [[MTLFunctionStitchingFunctionNode alloc] initWithName:ns_string(graph_spec.next_step)
                                                                                                               arguments:@[ held.record ]
                                                                                                     controlDependencies:@[]];
                MTLFunctionStitchingFunctionNode* const applied = [[MTLFunctionStitchingFunctionNode alloc] initWithName:ns_string(step_name)
                                                                                                               arguments:@[ held.color, position_arg, extent_arg, advance ]
                                                                                                     controlDependencies:@[]];
                [nodes addObject:advance];
                [nodes addObject:applied];
                return Chain_state{.color = applied, .record = advance};
            });
        MTLFunctionStitchingGraph* const graph = [[MTLFunctionStitchingGraph alloc] initWithFunctionName:ns_string(graph_spec.function_name)
                                                                                                   nodes:nodes
                                                                                              outputNode:static_cast<MTLFunctionStitchingFunctionNode*>(final_state.color)
                                                                                              attributes:@[]];
        std::vector<std::string> names = graph_spec.steps;
        std::ranges::for_each(graph_spec.steps.size() > 1U ? std::optional{graph_spec.next_step} : std::nullopt, [&names](const std::string& item) { names.push_back(item); });
        std::ranges::sort(names);
        const auto trailing = std::ranges::unique(names);
        names.erase(trailing.begin(), trailing.end());
        NSMutableArray<MTL4FunctionDescriptor*>* const linked_descs = [NSMutableArray arrayWithCapacity:names.size()];
        std::ranges::for_each(names, [&](const std::string& item) {
            MTL4LibraryFunctionDescriptor* const sub = [MTL4LibraryFunctionDescriptor new];
            sub.name = ns_string(item);
            sub.library = library;
            [linked_descs addObject:sub];
        });
        MTL4StitchedFunctionDescriptor* const stitched_desc = [MTL4StitchedFunctionDescriptor new];
        stitched_desc.functionGraph = graph;
        stitched_desc.functionDescriptors = linked_descs;
        MTL4StaticLinkingDescriptor* const linking = [MTL4StaticLinkingDescriptor new];
        linking.functionDescriptors = @[ stitched_desc ];
        descriptor.staticLinkingDescriptor = linking;
    });
    return descriptor;
}

auto serialize_compute_sizes(const Compute_harness& harness, const Kernel& kernel) -> Binary_sizes {
    @autoreleasepool {
        MTL4PipelineDataSetSerializerDescriptor* const ser_desc = [MTL4PipelineDataSetSerializerDescriptor new];
        ser_desc.configuration = MTL4PipelineDataSetSerializerConfigurationCaptureBinaries;
        const id<MTL4PipelineDataSetSerializer> serializer = [harness.device() newPipelineDataSetSerializerWithDescriptor:ser_desc];
        MTL4CompilerDescriptor* const comp_desc = [MTL4CompilerDescriptor new];
        comp_desc.pipelineDataSetSerializer = serializer;
        NSError* compiler_error = nil;
        const id<MTL4Compiler> compiler = [harness.device() newCompilerWithDescriptor:comp_desc error:&compiler_error];
        return compiler == nil || compiler_error != nil ? Binary_sizes{} : [&] {
            MTL4ComputePipelineDescriptor* const pipe_desc = make_compute_descriptor(harness.library(), kernel.entry, kernel.constants, kernel.stitched);
            NSError* pipe_error = nil;
            const id<MTLComputePipelineState> made = [compiler newComputePipelineStateWithDescriptor:pipe_desc compilerTaskOptions:nil error:&pipe_error];
            return made == nil || pipe_error != nil ? Binary_sizes{} : [&] {
                NSURL* const url = unique_archive_url(kernel.entry);
                NSError* ser_error = nil;
                const BOOL ok = [serializer serializeAsArchiveAndFlushToURL:url error:&ser_error];
                return ok == YES && ser_error == nil ? read_and_remove_archive(url) : Binary_sizes{};
            }();
        }();
    }
}

auto serialize_render_sizes(const Compute_harness& harness, const Compiled_draw& draw) -> Binary_sizes {
    @autoreleasepool {
        MTL4PipelineDataSetSerializerDescriptor* const ser_desc = [MTL4PipelineDataSetSerializerDescriptor new];
        ser_desc.configuration = MTL4PipelineDataSetSerializerConfigurationCaptureBinaries;
        const id<MTL4PipelineDataSetSerializer> serializer = [harness.device() newPipelineDataSetSerializerWithDescriptor:ser_desc];
        MTL4CompilerDescriptor* const comp_desc = [MTL4CompilerDescriptor new];
        comp_desc.pipelineDataSetSerializer = serializer;
        NSError* compiler_error = nil;
        const id<MTL4Compiler> compiler = [harness.device() newCompilerWithDescriptor:comp_desc error:&compiler_error];
        return compiler == nil || compiler_error != nil ? Binary_sizes{} : [&] {
            MTL4LibraryFunctionDescriptor* const v_desc = [MTL4LibraryFunctionDescriptor new];
            v_desc.name = ns_string(draw.vertex_entry);
            v_desc.library = harness.library();
            MTL4LibraryFunctionDescriptor* const f_desc = [MTL4LibraryFunctionDescriptor new];
            f_desc.name = ns_string(draw.fragment_entry);
            f_desc.library = harness.library();
            MTL4RenderPipelineDescriptor* const pipe_desc = [MTL4RenderPipelineDescriptor new];
            pipe_desc.vertexFunctionDescriptor = v_desc;
            pipe_desc.fragmentFunctionDescriptor = f_desc;
            std::ranges::for_each(std::views::indices(draw.color_formats.size()), [&](std::size_t at) {
                pipe_desc.colorAttachments[at].pixelFormat = draw.color_formats[at];
                pipe_desc.colorAttachments[at].writeMask = at < draw.write_masks.size() ? draw.write_masks[at] : MTLColorWriteMaskAll;
            });
            NSError* pipe_error = nil;
            const id<MTLRenderPipelineState> made = [compiler newRenderPipelineStateWithDescriptor:pipe_desc compilerTaskOptions:nil error:&pipe_error];
            return made == nil || pipe_error != nil ? Binary_sizes{} : [&] {
                NSURL* const url = unique_archive_url(draw.fragment_entry);
                NSError* ser_error = nil;
                const BOOL ok = [serializer serializeAsArchiveAndFlushToURL:url error:&ser_error];
                return ok == YES && ser_error == nil ? read_and_remove_archive(url) : Binary_sizes{};
            }();
        }();
    }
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
    const Air_parse_state parsed = std::ranges::fold_left(text | std::views::split('\n'), Air_parse_state{}, [](Air_parse_state state, auto raw_line) {
        const std::string_view line{raw_line.begin(), raw_line.end()};
        const auto defined = extract_defined_name(line);
        const bool closing = line.starts_with("}");
        std::ranges::for_each(defined, [&](const std::string& name) {
            state.active = name;
            state.counts.try_emplace(name, Air_counts{});
        });
        std::ranges::for_each(!defined && closing ? std::optional{0} : std::nullopt, [&](int) { state.active.reset(); });
        std::ranges::for_each(!defined && !closing && state.active ? state.active : std::nullopt, [&](const std::string& active_name) {
            const Air_counts delta = classify_air_line(line);
            state.counts[active_name] = sum_air(state.counts[active_name], delta);
        });
        return state;
    });
    return parsed.counts;
}

// --- [SERVICES] ------------------------------------------------------------------------

auto Pipeline_inspector::open(const Compute_harness& harness) -> Pipeline_inspector { return Pipeline_inspector{harness, parse_air_disassembly(disassemble_metallib(harness.library_path()))}; }

auto Pipeline_inspector::air_of(std::string_view entry) const -> Air_counts {
    const auto found = air_table_.find(entry);
    return found != air_table_.end() ? found->second : Air_counts{};
}

auto Pipeline_inspector::inspect_kernel(const Kernel& kernel) -> Pipeline_metrics {
    const std::string cache_key = kernel.stitched ? std::format("c:{}|{}", kernel.entry, kernel.stitched->steps.size()) : std::format("c:{}", kernel.entry);
    const auto cached = binary_cache_.find(cache_key);
    const Binary_sizes sizes = cached != binary_cache_.end() ? cached->second : binary_cache_.emplace(cache_key, serialize_compute_sizes(harness_, kernel)).first->second;
    const NSUInteger dynamic_tg = std::ranges::fold_left(kernel.threadgroup_memory, NSUInteger{0U}, [](NSUInteger sum, const Threadgroup_memory& item) { return sum + item.length; });
    const NSUInteger max_threads = kernel.pipeline.maxTotalThreadsPerThreadgroup;
    const NSUInteger device_max = harness_.device().maxThreadsPerThreadgroup.width;
    const Air_counts base_air = air_of(kernel.entry);
    const Air_counts stitched_air =
        kernel.stitched ? std::ranges::fold_left(kernel.stitched->steps, base_air, [this](Air_counts held, const std::string& step) { return sum_air(held, air_of(step)); }) : base_air;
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
        .air = stitched_air,
    };
}

auto Pipeline_inspector::inspect_draw(const Compiled_draw& draw) -> Pipeline_metrics {
    const std::string cache_key = std::format("r:{}+{}", draw.vertex_entry, draw.fragment_entry);
    const auto cached = binary_cache_.find(cache_key);
    const Binary_sizes sizes = cached != binary_cache_.end() ? cached->second : binary_cache_.emplace(cache_key, serialize_render_sizes(harness_, draw)).first->second;
    const NSUInteger max_threads = draw.pipeline.maxTotalThreadsPerThreadgroup;
    const NSUInteger device_max = harness_.device().maxThreadsPerThreadgroup.width;
    return Pipeline_metrics{
        .occupancy_ratio = device_max > 0U ? static_cast<double>(max_threads) / static_cast<double>(device_max) : 0.0,
        .max_threads_per_threadgroup = max_threads,
        .simd_width = draw.pipeline.meshThreadExecutionWidth,
        .threadgroup_bytes = 0U,
        .tile_bytes = draw.pipeline.imageblockSampleLength,
        .allocated_bytes = draw.pipeline.allocatedSize,
        .archive_bytes = sizes.archive_bytes,
        .binary_bytes = sizes.binary_bytes,
        .code_bytes = sizes.code_bytes,
        .air = sum_air(air_of(draw.vertex_entry), air_of(draw.fragment_entry)),
    };
}

auto Pipeline_inspector::inspect_graph(std::span<const std::variant<Kernel, Fill, Copy, Compiled_render>> commands) -> Pipeline_metrics {
    std::vector<std::string> seen{};
    const auto merged = [](Pipeline_metrics acc, const Pipeline_metrics& item) {
        const bool first = acc.max_threads_per_threadgroup == 0U;
        return Pipeline_metrics{
            .occupancy_ratio = first ? item.occupancy_ratio : std::min(acc.occupancy_ratio, item.occupancy_ratio),
            .max_threads_per_threadgroup = first ? item.max_threads_per_threadgroup : std::min(acc.max_threads_per_threadgroup, item.max_threads_per_threadgroup),
            .simd_width = first ? item.simd_width : std::min(acc.simd_width, item.simd_width),
            .threadgroup_bytes = std::max(acc.threadgroup_bytes, item.threadgroup_bytes),
            .tile_bytes = std::max(acc.tile_bytes, item.tile_bytes),
            .allocated_bytes = acc.allocated_bytes + item.allocated_bytes,
            .archive_bytes = acc.archive_bytes + item.archive_bytes,
            .binary_bytes = acc.binary_bytes + item.binary_bytes,
            .code_bytes = acc.code_bytes + item.code_bytes,
            .air = sum_air(acc.air, item.air),
        };
    };
    return std::ranges::fold_left(commands, Pipeline_metrics{}, [&](Pipeline_metrics held, const auto& command) {
        const Overloaded inspect{
            [&](const Kernel& kernel) {
                const std::string tag = std::format("c:{}|{}", kernel.entry, kernel.stitched ? kernel.stitched->steps.size() : 0UZ);
                return std::ranges::contains(seen, tag) ? held : (seen.push_back(tag), merged(held, inspect_kernel(kernel)));
            },
            [&](const Compiled_render& render) {
                return std::ranges::fold_left(render.draws, held, [&](Pipeline_metrics inner, const Compiled_draw& draw) {
                    const std::string tag = std::format("r:{}+{}", draw.vertex_entry, draw.fragment_entry);
                    return std::ranges::contains(seen, tag) ? inner : (seen.push_back(tag), merged(inner, inspect_draw(draw)));
                });
            },
            [&](const auto&) { return held; },
        };
        return command.visit(inspect);
    });
}

auto Pipeline_inspector::measure_compile(const Dispatch& dispatch, const std::function<std::chrono::steady_clock::time_point()>& clock, std::uint32_t cold_salt) const
    -> std::expected<Compile_metrics, Compute_error> {
    @autoreleasepool {
        const id<MTLDevice> device = harness_.device();
        const id<MTLLibrary> library = harness_.library();
        MTL4PipelineDataSetSerializerDescriptor* const ser_desc = [MTL4PipelineDataSetSerializerDescriptor new];
        ser_desc.configuration = MTL4PipelineDataSetSerializerConfigurationCaptureBinaries;
        const id<MTL4PipelineDataSetSerializer> serializer = [device newPipelineDataSetSerializerWithDescriptor:ser_desc];
        MTL4CompilerDescriptor* const cold_comp_desc = [MTL4CompilerDescriptor new];
        cold_comp_desc.pipelineDataSetSerializer = serializer;
        NSError* cold_comp_error = nil;
        const id<MTL4Compiler> cold_compiler = [device newCompilerWithDescriptor:cold_comp_desc error:&cold_comp_error];
        const auto make_error = [](std::string message, NSError* err) -> std::unexpected<Compute_error> {
            const char* detail = err.localizedDescription.UTF8String;
            return std::unexpected{Compute_error{.kind = Compute_failure::pipeline, .detail = detail == nullptr ? std::move(message) : std::format("{}: {}", message, detail)}};
        };
        return cold_compiler == nil ? std::expected<Compile_metrics, Compute_error>{make_error("Cannot create cold MTL4Compiler", cold_comp_error)}
                                    : [&]() -> std::expected<Compile_metrics, Compute_error> {
            auto salted_constants = dispatch.constants;
            std::ranges::for_each(
                cold_salt != 0U && !salted_constants.empty() ? std::optional{cold_salt} : std::nullopt, [&salted_constants](std::uint32_t salt) { salted_constants.front().value = salt; });
            MTL4ComputePipelineDescriptor* const descriptor = make_compute_descriptor(library, dispatch.entry, salted_constants, dispatch.stitched);
            const auto cold_start = clock();
            NSError* cold_error = nil;
            const id<MTLComputePipelineState> cold_pso = [cold_compiler newComputePipelineStateWithDescriptor:descriptor compilerTaskOptions:nil error:&cold_error];
            const double cold_ns = std::chrono::duration<double, std::nano>{clock() - cold_start}.count();
            return cold_pso == nil ? std::expected<Compile_metrics, Compute_error>{make_error(std::format("Cold compile failed for {}", dispatch.entry), cold_error)}
                                   : [&]() -> std::expected<Compile_metrics, Compute_error> {
                NSURL* const archive_url = unique_archive_url(std::format("archive_{}", dispatch.entry));
                NSError* flush_error = nil;
                const BOOL flushed = [serializer serializeAsArchiveAndFlushToURL:archive_url error:&flush_error];
                NSData* const archive_data = flushed == YES ? [NSData dataWithContentsOfURL:archive_url] : nil;
                const Binary_sizes sizes =
                    archive_data == nil ? Binary_sizes{} : parse_metal_archive_sizes(std::span<const std::byte>{static_cast<const std::byte*>(archive_data.bytes), archive_data.length});
                NSError* load_error = nil;
                const id<MTL4Archive> archive = flushed == YES ? [device newArchiveWithURL:archive_url error:&load_error] : nil;
                NSError* warm_comp_error = nil;
                const id<MTL4Compiler> warm_compiler = [device newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&warm_comp_error];
                MTL4CompilerTaskOptions* const task_options = [MTL4CompilerTaskOptions new];
                task_options.lookupArchives = archive != nil ? @[ archive ] : @[];
                const auto archive_start = clock();
                NSError* archive_compile_error = nil;
                const id<MTLComputePipelineState> archive_pso =
                    warm_compiler != nil ? [warm_compiler newComputePipelineStateWithDescriptor:descriptor compilerTaskOptions:task_options error:&archive_compile_error] : nil;
                const double archive_ns = std::chrono::duration<double, std::nano>{clock() - archive_start}.count();
                [[NSFileManager defaultManager] removeItemAtURL:archive_url error:nil];

                struct Binary_archive_result {
                    std::uint64_t bytes{};
                    double lookup_ns{};
                };
                const Binary_archive_result bin_result = dispatch.stitched ? Binary_archive_result{} : [&]() -> Binary_archive_result {
                    const id<MTLFunction> legacy_fn = [library newFunctionWithName:ns_string(dispatch.entry)];
                    return legacy_fn == nil ? Binary_archive_result{} : [&]() -> Binary_archive_result {
                        NSURL* const bin_url = unique_archive_url(std::format("binarchive_{}", dispatch.entry));
                        NSError* bin_create_error = nil;
                        const id<MTLBinaryArchive> bin_archive = [device newBinaryArchiveWithDescriptor:[MTLBinaryArchiveDescriptor new] error:&bin_create_error];
                        MTLComputePipelineDescriptor* const legacy_desc = [MTLComputePipelineDescriptor new];
                        legacy_desc.computeFunction = static_cast<id<MTLFunction> _Nonnull>(legacy_fn);
                        NSError* bin_add_error = nil;
                        const BOOL added = bin_archive != nil ? [bin_archive addComputePipelineFunctionsWithDescriptor:legacy_desc error:&bin_add_error] : NO;
                        NSError* bin_ser_error = nil;
                        const BOOL bin_flushed = added == YES ? [bin_archive serializeToURL:bin_url error:&bin_ser_error] : NO;
                        NSData* const bin_data = bin_flushed == YES ? [NSData dataWithContentsOfURL:bin_url] : nil;
                        const std::uint64_t binary_archive_bytes = bin_data != nil ? bin_data.length : 0ULL;
                        MTLBinaryArchiveDescriptor* const reload_desc = [MTLBinaryArchiveDescriptor new];
                        reload_desc.url = bin_url;
                        NSError* bin_reload_error = nil;
                        const id<MTLBinaryArchive> reloaded_bin = bin_flushed == YES ? [device newBinaryArchiveWithDescriptor:reload_desc error:&bin_reload_error] : nil;
                        legacy_desc.binaryArchives = reloaded_bin != nil ? @[ reloaded_bin ] : @[];
                        const auto bin_start = clock();
                        NSError* bin_compile_error = nil;
                        const id<MTLComputePipelineState> bin_pso =
                            reloaded_bin != nil ? [device newComputePipelineStateWithDescriptor:legacy_desc options:MTLPipelineOptionNone reflection:nil error:&bin_compile_error] : nil;
                        const double binary_archive_ns = bin_pso != nil ? std::chrono::duration<double, std::nano>{clock() - bin_start}.count() : 0.0;
                        [[NSFileManager defaultManager] removeItemAtURL:bin_url error:nil];
                        return Binary_archive_result{.bytes = binary_archive_bytes, .lookup_ns = binary_archive_ns};
                    }();
                }();

                const auto cached_start = clock();
                NSError* cached_error = nil;
                const id<MTLComputePipelineState> cached_pso = [cold_compiler newComputePipelineStateWithDescriptor:descriptor compilerTaskOptions:nil error:&cached_error];
                const double cached_ns = std::chrono::duration<double, std::nano>{clock() - cached_start}.count();

                return archive_pso == nil  ? std::expected<Compile_metrics, Compute_error>{make_error(std::format("MTL4Archive lookup compile failed for {}", dispatch.entry),
                                                 archive_compile_error != nil ? archive_compile_error
                                                 : load_error != nil          ? load_error
                                                                              : flush_error)}
                       : cached_pso == nil ? std::expected<Compile_metrics, Compute_error>{make_error(std::format("Cached compile failed for {}", dispatch.entry), cached_error)}
                                           : std::expected<Compile_metrics, Compute_error>{Compile_metrics{
                                                 .cold_ns = cold_ns,
                                                 .archive_ns = archive_ns,
                                                 .binary_archive_ns = bin_result.lookup_ns,
                                                 .cached_ns = cached_ns,
                                                 .archive_bytes = sizes.archive_bytes,
                                                 .binary_archive_bytes = bin_result.bytes,
                                                 .binary_bytes = sizes.binary_bytes,
                                                 .code_bytes = sizes.code_bytes,
                                             }};
            }();
        }();
    }
}

}
