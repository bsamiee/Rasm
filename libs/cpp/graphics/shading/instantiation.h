#pragma once

// --- [ENTRY_POINTS] --------------------------------------------------------------------

#define INSTANTIATE_STITCHABLE(name, form, ...) template [[host_name(name)]] [[stitchable]] decltype(form<__VA_ARGS__>) form<__VA_ARGS__>

#define INSTANTIATE_KERNEL(name, form, ...) template [[host_name(name)]] [[kernel]] decltype(form<__VA_ARGS__>) form<__VA_ARGS__>

#define INSTANTIATE_STAGE(name, stage, form, ...) template [[host_name(name)]] [[stage]] decltype(form<__VA_ARGS__>) form<__VA_ARGS__>
