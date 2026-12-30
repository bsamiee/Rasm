#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __OBJC__
#import <Metal/Metal.h>
#endif

#include "data/parameters/parameter.h"
#include "graphics/scheduling/pace.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/queue.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct REFERENCE graphics_shaders graphics_shaders;

typedef struct REFERENCE graphics_stream graphics_stream;

// --- [OPERATIONS_OF_A_CALL]

typedef struct graphics_resource {
    METAL_OBJECT(MTLResource)
    _Nullable object MEANING("Texture or buffer the operation reads or fills. Where it is null for a role the request wants, the library makes it and leaves it here, retained for the caller");
    uint64_t offset MEANING("First byte of a buffer");
    uint64_t version MEANING("Raised by the caller when what the object holds changes. 0 where that is not known, so what is prepared from it is made each time");
    uint32_t passed MEANING("Number, counted from 1, of a picture one operation fills and any later one of the same call reads, made for that call. 0 for the object above");
    scheduling_format format MEANING("Format of a passed picture whose plan leaves it to the caller");
} graphics_resource;

typedef struct graphics_operation {
    scheduling_planner _Nullable planner MEANING("Function that states the passes, as imaging_film_plan. Null where record is a finished scheduling_plan");
    const void* record MEANING("Settings the planner reads");
    const graphics_shaders* _Nullable shaders MEANING("Where the functions the passes name are looked for before those of this library, null for those alone");
    scheduling_request request MEANING("What the planner is asked. The library sets kept from the stream");
    graphics_resource* _Nullable resources MEANING("One for each role, at the value its enumeration gives it");
    size_t resource_count;
    METAL_OBJECT(MTLResource) _Nonnull const* _Nullable reached MEANING("Textures and buffers the passes read through an ID or an address inside a buffer, which no role names");
    size_t reached_count;
    graphics_stream* _Nullable stream MEANING("Frames this operation follows, null where it stands alone");
} graphics_operation;

typedef struct graphics_kept {
    METAL_OBJECT(MTLResource) object MEANING("Texture or buffer that holds it, which shaders can read and write");
    uint64_t bytes MEANING("Length of a buffer as its plan states it, 0 for a texture");
    uint64_t identity MEANING("Digest of what the next frame needs of it, equal in every process");
    uint32_t pair MEANING("Number of its pair in the plan");
    uint32_t role MEANING("What it holds, by the enumeration of the operation, 0 where no caller reads it");
} graphics_kept;

typedef struct graphics_submission {
    scheduling_pace pace MEANING("A field of 0 takes that of the shared pace");
    const uint32_t* _Nullable cancelled MEANING("Read between commands. Any thread sets it to other than 0 to leave out the rest");
    double* _Nullable share MEANING("Set between commands to the share of the work done");
} graphics_submission;

typedef struct graphics_fault {
    uint32_t operation MEANING("Operation of the call, counted from 1. 0 where none is at fault");
    uint32_t role MEANING("Role of that operation, counted from 1. 0 where none is at fault");
    uint32_t row MEANING("Row of the array the refused control lies in, counted from 1. 0 where it lies in none");
    uint32_t limited MEANING("1 where a control was refused for its value, which the three below state");
    double value;
    double least;
    double most;
} graphics_fault;

// --- [PRESETS]

typedef struct graphics_preset {
    const char* record MEANING("Type of the record, as field_ornament");
    const char* name;
    const char* title MEANING("What a person reads");
    const char* _Nullable source MEANING("Where its values come from");
    const void* value MEANING("The record, whose lists live as long as the library");
    size_t size;
} graphics_preset;

static_assert(sizeof(graphics_resource) == 32U && sizeof(graphics_submission) == 32U && sizeof(graphics_fault) == 40U && sizeof(graphics_preset) == 48U && sizeof(graphics_kept) == 32U);

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Answers done for a caller built against these headers and unsupported for any other") scheduling_status graphics_interface_verify(uint64_t digest);

[[gnu::nothrow]] MEANING("Reads what is at fault from the NSError of any library opened on a queue. Its failure reason names the refused control") graphics_fault graphics_error_read(
    const void* error);

[[gnu::nothrow]] MEANING("Looks shipped for a type of record, in the order their document states them, or of every type for null. Returns their count. Needs no session") size_t graphics_presets_read(
    const char* _Nullable record, const graphics_preset* _Nullable* _Nonnull presets);

// --- [SESSION]

[[gnu::nothrow]] MEANING("Opens the library on a queue the caller owns. Libraries opened on one queue share its order and its clock. It usually keeps an eighth of the memory the caller allows as it "
                         "opens, and no more than that share of the working set the device recommends") scheduling_status
graphics_session_open(METAL_OBJECT(MTL4CommandQueue) queue, const scheduling_opening* _Nullable opening, graphics_session* _Nullable* _Nonnull session, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Compiles every pipeline, prepares resources with versioned sources and times new passes on blank pictures. Where a group cannot run alone it asks the planner for smaller "
                         "pictures first. An indivisible part above the command target runs alone. A prediction above the shared timeout returns unsupported with the kernel name. seconds receives "
                         "the estimated GPU time") scheduling_status
graphics_session_prepare(graphics_session* session, const graphics_operation* _Nullable operations, size_t count, double* _Nullable seconds, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Runs the operations in order and waits for the GPU. No preparation call is needed. Where a group cannot run alone the session first measures smaller plans on blank pictures "
                         "or runs a fixed pass alone. An indivisible part above the command target runs alone. A measurement that puts it above the timeout returns unsupported with the kernel name. "
                         "Failure restarts the streams") scheduling_status
graphics_session_run(graphics_session* session, const graphics_operation* _Nullable operations, size_t count, const graphics_submission* _Nullable submission, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Writes the operations into the commands of the caller, after what they hold. It never waits for a run on another thread. retained receives one object to release once the "
                         "last buffer has ended, after a failure too, or null for Metal 3 command buffers, which release it themselves. Recording submits no trials. With next an indivisible part can "
                         "take a buffer of its own. "
                         "Unmeasured work or work that exceeds one buffer without next returns unsupported and leaves the buffer unchanged. After any other failure the buffer can hold a part of the "
                         "work and is not to be committed") scheduling_status
graphics_session_record(
    graphics_session* session, const graphics_operation* _Nullable operations, size_t count, scheduling_commands* commands, void* _Nullable* _Nullable retained, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Time and peak memory recorded by the session") scheduling_usage graphics_session_usage_read(const graphics_session* session);

[[gnu::nothrow]] MEANING("Streams, shaders and pictures made with the session stay valid") void graphics_session_destroy(graphics_session* _Nullable session);

// --- [SHADERS]

[[gnu::nothrow]] MEANING("Reads a compiled shader library of the caller, whose functions its own plans name") scheduling_status graphics_shaders_create(
    graphics_session* session, const scheduling_shaders* source, graphics_shaders* _Nullable* _Nonnull shaders, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Releases the compiled shader library") void graphics_shaders_destroy(graphics_shaders* _Nullable shaders);

// --- [STREAMS]

[[gnu::nothrow]] MEANING("Holds what operations keep from frame to frame. One thread at a time uses it, and its frames are committed in the order they were recorded. Null where memory ran out")
graphics_stream* _Nullable graphics_stream_create();

[[gnu::nothrow]] MEANING("Forgets the frames before, as at a cut or after a recorded frame that was never committed") void graphics_stream_clear(graphics_stream* stream);

[[gnu::nothrow]] MEANING("Texture or buffer the last frame left for a role, which the stream owns and the frame after next writes again. Null where it keeps "
                         "none") void* _Nullable graphics_stream_resource_read(const graphics_stream* stream, uint32_t role);

[[gnu::nothrow]]
MEANING("Reads what the last frame left for the next one, a row for each pair, into at most capacity places. Answers how many there are. The stream owns each object, and the frame after next "
        "writes it again") size_t
graphics_stream_kept_read(const graphics_stream* stream, graphics_kept* _Nullable kept, size_t capacity);

[[gnu::nothrow]]
MEANING("Resumes from any saved frame, in this process or another. The stream retains each object and writes it again at the frame after next. A pair whose identity differs from the next "
        "plan starts again. Failure leaves the stream unchanged") scheduling_status
graphics_stream_kept_write(graphics_stream* stream, const graphics_kept* _Nullable kept, size_t count, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Releases the stream and the frame resources it holds") void graphics_stream_destroy(graphics_stream* _Nullable stream);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
