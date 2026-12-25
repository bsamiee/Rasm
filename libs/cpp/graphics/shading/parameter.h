#pragma once

// --- [VALUES] --------------------------------------------------------------------------

#define PARAMETER(unit, least, most, meaning) [[clang::annotate("parameter", unit, least, most, meaning)]]
#define USUAL(least, most) [[clang::annotate("usual", least, most)]]
#define MEANING(text) [[clang::annotate("meaning", text)]]

#ifdef __METAL_VERSION__
#define PRESET constant
#else
#define PRESET static const
#endif
