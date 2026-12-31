#pragma once

#include <CoreFoundation/CFBase.h>

// --- [OPERATIONS] ----------------------------------------------------------------------

#define SPI_PROPERTY(type, name) __attribute__((swift_name("getter:" #type "." #name "(self:)")))

#define SPI_WEAK_IMPORT(result, name, symbol, ...) [[clang::weak_import, gnu::nothrow]] result name(__VA_ARGS__) __asm__("_" #symbol)

#define SPI_WEAK_SYMBOL(result, name, symbol, ...) \
    SPI_WEAK_IMPORT(result, name, symbol, __VA_ARGS__) CF_REFINED_FOR_SWIFT; \
    static __typeof__(&name) _Nullable const spi_weak_##name CF_SWIFT_NAME(symbol) = &name

#define SPI_WEAK_VALUE(type, name, symbol, fallback) \
    [[gnu::nothrow]] static inline type name(void) { \
        [[clang::weak_import]] extern type const name##_import __asm__("_" #symbol); \
        return &name##_import != nullptr ? name##_import : (fallback); \
    }

#define SPI_WEAK_OBJECT(type, name, symbol, fallback) \
    [[gnu::nothrow]] static inline type name(void) { \
        [[clang::weak_import]] extern type const name##_import __asm__("_" #symbol); \
        return &name##_import != nullptr && name##_import != nullptr ? name##_import : (fallback); \
    }
