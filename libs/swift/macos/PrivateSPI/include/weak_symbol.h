#pragma once

// --- [OPERATIONS] ----------------------------------------------------------------------

#define SPI_WEAK_FUNCTION(result, name, ...) \
    [[clang::weak_import, gnu::nothrow]] __attribute__((swift_private)) result name(__VA_ARGS__); \
    static __typeof__(&(name)) _Nullable const spi_weak_##name __attribute__((swift_name(#name))) = &(name)
