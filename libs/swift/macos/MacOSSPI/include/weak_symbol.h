#pragma once

#include <CoreFoundation/CFBase.h>

// --- [OPERATIONS] ----------------------------------------------------------------------

#define SPI_WEAK_IMPORT(result, name, symbol, ...) [[clang::weak_import, gnu::nothrow]] result name(__VA_ARGS__) __asm__("_" #symbol)

#define SPI_WEAK_SYMBOL(result, name, symbol, ...) \
    SPI_WEAK_IMPORT(result, name, symbol, __VA_ARGS__) CF_REFINED_FOR_SWIFT; \
    static __typeof__(&name) _Nullable const spi_weak_##name CF_SWIFT_NAME(symbol) = &name
