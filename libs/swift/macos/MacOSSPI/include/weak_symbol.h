#pragma once

#include <CoreFoundation/CFBase.h>

// --- [OPERATIONS] ----------------------------------------------------------------------

#define SPI_WEAK_IMPORT(result, name, symbol, ...) [[clang::weak_import, gnu::nothrow]] result name(__VA_ARGS__) __asm__("_" #symbol)

#define SPI_WEAK_SYMBOL(result, name, symbol, ...) \
    SPI_WEAK_IMPORT(result, name, symbol, __VA_ARGS__) CF_REFINED_FOR_SWIFT; \
    static __typeof__(&name) _Nullable const spi_weak_##name CF_SWIFT_NAME(symbol) = &name

#define SPI_WEAK_VALUE(type, name, symbol, fallback) \
    [[gnu::nothrow]] static inline type name(void) { \
        [[clang::weak_import]] extern type const symbol; \
        return &symbol != nullptr ? symbol : fallback; \
    }

#define SPI_WEAK_OBJECT(type, name, symbol, fallback) \
    [[gnu::nothrow]] static inline type name(void) { \
        [[clang::weak_import]] extern type _Nullable const symbol; \
        type _Nullable const value = &symbol != nullptr ? symbol : nullptr; \
        return value != nullptr ? value : fallback; \
    }
