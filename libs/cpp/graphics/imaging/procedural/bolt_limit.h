#pragma once

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Bolt_limit { bolt_limit_forks = 3, bolt_limit_levels = 5 } Bolt_limit;

static_assert(bolt_limit_forks <= bolt_limit_levels);
