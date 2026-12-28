#pragma once

#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { field_places = 4, field_steps_limit = 32, field_controls_limit = 256, field_alignment = 16, field_form_constant = 41 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) field_chain_form : uint32_t {
    field_chain_form_any MEANING("Fields of every kind, each reading results of those before it"),
    field_chain_form_none MEANING("Nothing varies"),
    field_chain_form_mask MEANING("One picture whose value every control takes along a straight line, so that one read answers them all")
} field_chain_form;

typedef struct field_chain_header {
    uint32_t bytes MEANING("Length of the chain, this header included");
    uint32_t steps MEANING("Steps after this header, each reading results of those before it");
    uint32_t pictures MEANING("Picture slots its steps read, counted from 1");
    field_chain_form form MEANING("What a kernel built for this chain alone has to hold");
} field_chain_header;

typedef enum __attribute__((flag_enum)) field_step_flags : uint8_t {
    field_step_flags_none = 0U,
    field_step_flags_linked MEANING("The first two fields it reads vary with one source, so what a pixel hides of them is shared") = 1U << 0U,
    field_step_flags_placed MEANING("Its result, or one it reads, follows where the point lies in the work or its stock, so it is read again where a loss moves them") = 1U << 1U
} field_step_flags;

typedef struct field_step {
    uint32_t stride MEANING("Bytes from this step to the next");
    uint16_t type MEANING("Place of its record in the list of types the evaluator is given");
    uint8_t place MEANING("Live place its result takes, field_places where no later step reads it");
    field_step_flags flags;
    uint16_t own MEANING("Controls of its own record that follow results held in live places");
    uint16_t followers MEANING("Controls of the caller's record that follow its result");
    uint32_t result MEANING("Place of its result among those the caller reads, counted from 1, 0 where controls alone read it");
} field_step;

static_assert(sizeof(field_chain_header) == 16U && alignof(field_chain_header) == 4U);
static_assert(sizeof(field_step) == 16U && alignof(field_step) == 4U && __builtin_offsetof(field_step, flags) == 7U && __builtin_offsetof(field_step, own) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

template <uint Most, typename State, typename Step>
[[gnu::always_inline]] static inline auto fold_chain(const device uchar* const first, const uint count, const State start, const Step step) -> State {
    struct Walk {
        const device uchar* record;
        State state;
    };

    return fold(Steps<Most>(count), Walk{first, start}, [&](const uint, const Walk held) __attribute__((always_inline)) {
        return Walk{next_record(held.record), step(held.record, held.state)};
    }).state;
}

#endif
