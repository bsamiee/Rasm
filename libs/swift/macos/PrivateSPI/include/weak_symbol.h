#pragma once

// --- [OPERATIONS] ----------------------------------------------------------------------

#define RASM_SPI(result, name, ...) \
    [[clang::weak_import, gnu::nothrow]] __attribute__((swift_private)) result name(__VA_ARGS__); \
    static __typeof__(&name) _Nullable const rasm_spi_##name __attribute__((swift_name(#name))) = &name
