#pragma once

// --- [OPERATIONS] ----------------------------------------------------------------------

#define SPI_WEAK_POINTER(name, imported) static __typeof__(&(name)) _Nullable const spi_weak_##name __attribute__((swift_name(imported))) = &(name)

#define SPI_WEAK_FUNCTION(result, name, ...) \
    [[clang::weak_import, gnu::nothrow]] __attribute__((swift_private)) result name(__VA_ARGS__); \
    SPI_WEAK_POINTER(name, #name)

#define SPI_WEAK_SYMBOL(result, name, symbol, ...) \
    [[clang::weak_import, gnu::nothrow]] __attribute__((swift_private)) result name(__VA_ARGS__) __asm__("_" #symbol); \
    SPI_WEAK_POINTER(name, #symbol)
