#pragma once

#include "kernel.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

#define INSTANTIATE_STITCHABLE(name, form, ...) INSTANTIATE(name, stitchable, form, __VA_ARGS__)

#define INSTANTIATE_KERNEL(name, form, ...) INSTANTIATE(name, kernel, form, __VA_ARGS__)

#define INSTANTIATE_STAGE(name, stage, form, ...) INSTANTIATE(name, stage, form, __VA_ARGS__)
