#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"

#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct scheduling_plan scheduling_plan;

// --- [RESOURCES]

typedef enum __attribute__((enum_extensibility(open))) scheduling_format : uint32_t {
    scheduling_format_any
    MEANING("A buffer, a texture whose format the caller chooses, or a previous one its reader takes in any format. Every other value is that of MTLPixelFormat, those without a name "
            "here included") = 0,
    scheduling_format_r8_unorm = 10,
    scheduling_format_r16_unorm = 20,
    scheduling_format_r16_uint = 23,
    scheduling_format_r16_float = 25,
    scheduling_format_r32_uint = 53,
    scheduling_format_r32_float = 55,
    scheduling_format_rg16_float = 65,
    scheduling_format_rgba8_unorm = 70,
    scheduling_format_rg11b10_float = 92,
    scheduling_format_rg32_uint = 103,
    scheduling_format_rg32_float = 105,
    scheduling_format_rgba16_unorm = 110,
    scheduling_format_rgba16_float = 115,
    scheduling_format_rgba32_uint = 123,
    scheduling_format_rgba32_float = 125,
    scheduling_format_depth32_float = 252
} scheduling_format;

typedef enum __attribute__((enum_extensibility(closed))) scheduling_resource_kind : uint32_t {
    scheduling_resource_kind_plane,
    scheduling_resource_kind_planes MEANING("Array of planes, extent[2] of them"),
    scheduling_resource_kind_volume,
    scheduling_resource_kind_buffer
} scheduling_resource_kind;

typedef enum __attribute__((enum_extensibility(closed))) scheduling_source : uint32_t {
    scheduling_source_scratch MEANING("Made for this run and free after its last reader"),
    scheduling_source_caller MEANING("Supplied by the caller for its role"),
    scheduling_source_prepared MEANING("Made by its own plan and kept while its identity stays, apart from the frames that read it"),
    scheduling_source_previous MEANING("What the next resource of its pair held after the frame before"),
    scheduling_source_next MEANING("Kept after this frame as the previous resource of its pair")
} scheduling_source;

typedef struct scheduling_region {
    uint32_t origin[3];
    uint32_t extent[3];
} scheduling_region;

typedef struct scheduling_resource {
    scheduling_resource_kind kind;
    scheduling_source source;
    scheduling_format format;
    uint32_t role MEANING("What it holds, by the operation's enumeration, for one the caller supplies or reads. A caller reads a kept one from the stream that owns it");
    uint32_t extent MEANING("Width, height, and depth or planes. 0 for a previous resource of any size, which its reader measures")[3];
    uint32_t levels MEANING("Mip levels, 0 or 1 for a full-size image alone");
    uint64_t bytes MEANING("Length of a buffer");
    uint64_t identity MEANING("For a prepared resource, digest of every setting that decides what it holds. For a kept pair, digest of what its reader needs of an earlier state, as its format, "
                              "seed and size. A pair whose identity changed starts again");
    const scheduling_plan* _Nullable made MEANING("Prepared resources in one parent with the same nonnull child plan are its outputs. Supply each by caller role and run the child once");
    uint32_t zeroed MEANING("1 for a buffer that starts as zeros, as a counter does");
    uint32_t pair MEANING("Number of the pair for one kept between frames");
    uint32_t step
        MEANING("Pixels of the finished picture that one texel spans along a side, at its first level. 0 counts as 1, and UINT32_MAX says that all of it stands in every window, as a table or a small "
                "copy of the whole picture does, so that no read of it widens one");
    uint32_t earlier MEANING("For a kept pair that forgets: pictures that decide its state to a step of its format, counted back from the one that wrote it, which is 1. 0 where the passes tell, and "
                             "UINT32_MAX where this picture writes the state before it on unchanged");
    const scheduling_region* _Nullable COUNTED_BY(region_count) regions
        MEANING("Nonempty boxes within a placement sparse volume, in texels. A positive count requires the list. Zero backs the whole volume");
    size_t region_count;
} scheduling_resource;

// --- [PASSES]

typedef enum __attribute__((enum_extensibility(closed))) scheduling_access : uint32_t {
    scheduling_access_read,
    scheduling_access_written,
    scheduling_access_updated MEANING("Written over what it held")
} scheduling_access;

typedef enum __attribute__((enum_extensibility(closed))) scheduling_argument_kind : uint32_t {
    scheduling_argument_kind_texture,
    scheduling_argument_kind_buffer,
    scheduling_argument_kind_record MEANING("Bytes of the plan at a buffer slot"),
    scheduling_argument_kind_handle MEANING("Texture named inside the record at the same slot, its resource ID written there at offset"),
    scheduling_argument_kind_memory MEANING("Threadgroup memory of size bytes")
} scheduling_argument_kind;

typedef enum __attribute__((enum_extensibility(closed))) scheduling_stage : uint32_t {
    scheduling_stage_main MEANING("The kernel, or the fragment function of a draw"),
    scheduling_stage_vertex MEANING("The vertex or mesh function"),
    scheduling_stage_object
} scheduling_stage;

typedef struct scheduling_argument {
    scheduling_argument_kind kind;
    uint32_t slot;
    uint32_t resource MEANING("Place among the resources, counted from 1. 0 leaves an optional slot empty");
    scheduling_access access;
    uint32_t level MEANING("One mip level, counted from 1. 0 for all of them");
    uint32_t plane MEANING("One plane or depth slice, counted from 1. 0 for all of them");
    scheduling_stage stage;
    uint16_t reach
        MEANING("Texels around the matching place, along each axis, that decide the result of a thread, counted from 1 at the level it names, or at the first. 0 for all of the resource")[2];
    uint64_t offset;
    uint64_t size;
    const void* _Nullable bytes;
} scheduling_argument;

typedef enum __attribute__((enum_extensibility(closed))) scheduling_constant_type : uint32_t {
    scheduling_constant_type_float = 3,
    scheduling_constant_type_int = 29,
    scheduling_constant_type_uint = 33,
    scheduling_constant_type_bool = 53
} scheduling_constant_type;

typedef struct scheduling_constant {
    uint32_t index;
    uint32_t value MEANING("Bits of the value");
    scheduling_constant_type type;
} scheduling_constant;

typedef enum __attribute__((enum_extensibility(closed))) scheduling_unit : uint32_t {
    scheduling_unit_threads,
    scheduling_unit_groups,
    scheduling_unit_simdgroups MEANING("One SIMD group each, as wide as the pipeline states")
} scheduling_unit;

typedef enum __attribute__((flag_enum)) scheduling_axis_flags : uint32_t {
    scheduling_axis_flags_none = 0U,
    scheduling_axis_flags_x = 1U << 0U,
    scheduling_axis_flags_y = 1U << 1U,
    scheduling_axis_flags_z = 1U << 2U,
    scheduling_axis_flags_all = 7U
} scheduling_axis_flags;

// --- [DRAWS]

typedef enum __attribute__((enum_extensibility(closed))) scheduling_primitive : uint32_t {
    scheduling_primitive_point,
    scheduling_primitive_line,
    scheduling_primitive_line_strip,
    scheduling_primitive_triangle,
    scheduling_primitive_triangle_strip,
    scheduling_primitive_mesh MEANING("The grid counts mesh groups, or object groups where an object function is named")
} scheduling_primitive;

typedef enum __attribute__((enum_extensibility(closed))) scheduling_blend : uint32_t {
    scheduling_blend_replaced,
    scheduling_blend_over MEANING("Premultiplied color over what lies there"),
    scheduling_blend_added,
    scheduling_blend_multiplied
} scheduling_blend;

typedef enum __attribute__((enum_extensibility(closed))) scheduling_comparison : uint32_t {
    scheduling_comparison_less = 1,
    scheduling_comparison_equal = 2,
    scheduling_comparison_less_equal = 3,
    scheduling_comparison_greater = 4,
    scheduling_comparison_not_equal = 5,
    scheduling_comparison_greater_equal = 6,
    scheduling_comparison_always = 7
} scheduling_comparison;

typedef struct scheduling_target {
    uint32_t resource;
    uint32_t level MEANING("One mip level, counted from 1. 0 for the first");
    uint32_t plane MEANING("One plane or depth slice, counted from 1. 0 for the first");
    uint32_t reserved;
    scheduling_access access MEANING("Updated draws over what it held, written starts from clear, read tests a depth target, and leaves a color target bound with what it holds");
    scheduling_blend blend;
    packed_float4 clear;
} scheduling_target;

typedef struct scheduling_draw {
    const char* vertex MEANING("Vertex or mesh function");
    const char* _Nullable object;
    const scheduling_target* _Nullable COUNTED_BY(target_count) targets
        MEANING("Color targets in order. Neighboring draws into the same targets, the later ones updating them, run in one render pass, so a target nothing else reads needs no memory of its own");
    size_t target_count;
    const scheduling_target* _Nullable depth;
    scheduling_primitive primitive;
    scheduling_comparison comparison;
} scheduling_draw;

// --- [PLAN]

typedef struct scheduling_function {
    const char* name;
    const scheduling_constant* _Nullable COUNTED_BY(constant_count) constants MEANING("Values for this function alone, the last at each index");
    size_t constant_count;
} scheduling_function;

typedef struct scheduling_chain {
    const char* name MEANING("Function the kernel calls, made of the steps");
    const scheduling_function* _Nullable COUNTED_BY(step_count) steps MEANING("Stitchable functions in the order they run, each taking the value of the one before");
    size_t step_count;
    const char* _Nullable advance MEANING("Function that moves the last input to the record of the next step, null where all steps read one record");
    uint32_t inputs MEANING("Inputs of the function: the value, what every step shares, and the record");
    uint32_t reserved;
} scheduling_chain;

typedef struct scheduling_pass {
    const char* function MEANING("Kernel, or the fragment function of a draw");
    const char* _Nonnull const* _Nullable COUNTED_BY(linked_count) linked MEANING("Functions linked into it, which it calls by their own names");
    size_t linked_count;
    const scheduling_chain* _Nullable chain MEANING("Function made of steps, linked into it as well");
    const scheduling_constant* _Nullable COUNTED_BY(constant_count) constants;
    size_t constant_count;
    const scheduling_argument* _Nullable COUNTED_BY(argument_count) arguments MEANING("What each slot binds. Lifetimes and barriers follow from their accesses");
    size_t argument_count;
    const scheduling_draw* _Nullable draw MEANING("Null for a kernel");
    uint32_t grid MEANING("Threads or groups along each axis, or the vertices and instances of a draw")[3];
    uint32_t origin MEANING("First thread, for a pass that covers one part of a picture. The first vertex and the first instance of a draw")[3];
    scheduling_unit unit;
    uint32_t group MEANING("Threads of a group, 0 where the pipeline decides. Whole groups that leave it to the pipeline get one row of as many threads as it allows")[3];
    scheduling_axis_flags cut
        MEANING("Axes along which the kernel can move its origin. A part that cannot split further runs alone when it exceeds the command target. A part predicted to exceed the timeout is refused");
    uint32_t counted MEANING("Buffer of indirect dispatch or draw arguments, counted from 1. An indirect dispatch states its maximum grid above and runs whole. 0 uses the stated grid directly");
    uint64_t counted_offset;
    float weight MEANING("Work of one thread against the plainest use of the same function, by taps, sources or steps. 0 counts as 1");
    uint32_t block MEANING("Texels along a side that it decides together from a common corner. 0 counts as 1");
} scheduling_pass;

struct scheduling_plan {
    const scheduling_resource* _Nullable COUNTED_BY(resource_count) resources;
    size_t resource_count;
    const scheduling_pass* _Nullable COUNTED_BY(pass_count) passes MEANING("In order. Passes with no resource in common can overlap");
    size_t pass_count;
    uint64_t shape MEANING("Digest of all but identities and the bytes of the records. A frame of the same shape needs the same pipelines, lifetimes and memory");
    uint32_t reach MEANING("Pixels around a window of the finished picture that decide its content, along each axis, counted from 1. 0 where all of the picture does")[2];
    uint32_t step MEANING("Pixels a window starts on a multiple of");
    uint32_t earlier MEANING("Pictures that decide this one, counted back from it: 1 where it decides itself, 2 where the one before counts too, 0 where all of them do. It holds for a request with "
                             "every pair kept and for "
                             "the settings of this picture alone, so scheduling_first_frame asks each earlier picture for its own");
    uint64_t carried MEANING("Pairs whose state this picture writes on unchanged, a bit for each pair number. The last picture that changed one decides it, and earlier leaves them out");
};

// --- [REQUEST]

typedef struct scheduling_request {
    uint32_t width MEANING("Pixels of the finished picture");
    uint32_t height;
    uint64_t kept MEANING("Pairs whose state from the frame before exists, a bit for each pair number. 0 at a cut. A pair whose identity changed has none");
    uint64_t held MEANING("Roles the caller has filled, a bit for each value of the operation's enumeration. Work that only leads to them is left out");
    uint64_t wanted MEANING("Roles the caller reads, a bit each, and only their work is stated. 0 for the finished picture");
} scheduling_request;

typedef struct scheduling_refusal {
    const char* _Nullable control MEANING("Place of the refused value in the operation's record, as text of the library that refuses. Null where memory ran out");
    double value;
    double least;
    double most;
    uint32_t row MEANING("Row of the array the control names, counted from 1. 0 where it names no array");
    uint32_t reserved;
} scheduling_refusal;

#define SCHEDULING_OUTPUT const scheduling_request *_Nonnull request, void *_Nullable SIZED_BY(size) storage, size_t size, scheduling_refusal *_Nullable refusal

typedef size_t (*scheduling_planner MEANING("Answers the bytes a plan takes, and 0 where it refuses. Storage that holds them gets the plan at its start, with every list, record and name it leads to, "
                                            "so the plan outlives the library that wrote it. "
                                            "Equal requests write equal bytes into storage at one address, which is a multiple of 16"))(const void* record, SCHEDULING_OUTPUT);

typedef uint32_t (*scheduling_frame_reader MEANING("Answers earlier of the plan of a frame, asked with every pair kept, and writes its carried where it has any. A jump asks back to the first "
                                                   "frame while a pair is carried, so a caller keeps the answers of settings that stand still"))(void* context, uint64_t frame, uint64_t* carried);

typedef void (*scheduling_tile_writer)(void* context, size_t x, size_t y, size_t z, size_t width, size_t offset);

static_assert(sizeof(scheduling_resource) == 88U && sizeof(scheduling_argument) == 56U && sizeof(scheduling_constant) == 12U && sizeof(scheduling_target) == 40U);
static_assert(sizeof(scheduling_draw) == 48U && sizeof(scheduling_function) == 24U && sizeof(scheduling_chain) == 40U && sizeof(scheduling_pass) == 136U && sizeof(scheduling_plan) == 64U
              && sizeof(scheduling_request) == 32U && sizeof(scheduling_refusal) == 40U);

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]]
MEANING("Visit disjoint rows synchronously in z, y, x order. Coordinates and offsets are in tiles. Return the tile count or zero for an empty cover or failure. Discard any rows on failure") size_t
scheduling_tiles(
    const scheduling_region* _Nullable COUNTED_BY(count) regions, size_t count, size_t width, size_t height, size_t depth, scheduling_tile_writer write, void* __attribute__((noescape)) context);

[[gnu::nothrow]]
MEANING("Frame from which a stream runs, with no state before it, to show a frame as it looks after every one before it. held is the last frame whose state the caller has, 0 for none, and "
        "is the answer where a stream goes on from there") uint64_t
scheduling_first_frame(uint64_t frame, uint64_t held, scheduling_frame_reader earlier, void* __attribute__((noescape)) context);

#pragma clang assume_nonnull end

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif
