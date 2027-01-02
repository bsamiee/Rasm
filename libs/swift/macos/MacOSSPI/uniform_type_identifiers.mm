#include "uniform_type_identifiers.h"

#include <optional>

#include <CoreFoundation/CFBase.h>
#import <Foundation/NSObject.h>
#import <Foundation/NSString.h>
#import <UniformTypeIdentifiers/UTType.h>
#include <objc/objc.h>

#include "runtime.hxx"

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

__attribute__((objc_non_runtime_protocol))
@protocol SPITypeRecord<NSObject>
@optional
- (nullable NSString*)_IS_symbolName;
- (nullable NSString*)_IS_symbolNameForVariantKey:(NSString*)variant;
- (nullable id<SPITypeRecord>)_IS_symbolProvidingRecord;
- (nullable id<SPITypeRecord>)_IS_symbolProvidingRecordWithVariantKey:(NSString*)variant allowNonVariantMatch:(BOOL)allows;
@end

__attribute__((objc_non_runtime_protocol))
@protocol SPIUniformType<NSObject>
@optional
- (nullable id<SPITypeRecord>)_typeRecord;
@end

// --- [OPERATIONS] ----------------------------------------------------------------------

extern "C" NSString* _Nullable ut_type_symbol_name(UTType* const type, NSString* const _Nullable variant, const bool allows_non_variant_match) noexcept {
    return spi::contain(nil, [&] {
        const auto record = spi::reply(type, @selector(_typeRecord), [](const id<SPIUniformType> owner) { return [owner _typeRecord]; });
        const auto key = variant != nil ? std::optional<NSString*>{variant} : std::nullopt;
        const auto named = [&](const id<SPITypeRecord> source) {
            const auto find = [&](const id<SPITypeRecord> owner) { return [owner _IS_symbolProvidingRecordWithVariantKey:*key allowNonVariantMatch:allows_non_variant_match]; };
            return spi::reply<NSString*, BOOL>(source, @selector(_IS_symbolProvidingRecordWithVariantKey:allowNonVariantMatch:), find).and_then([&](const id<SPITypeRecord> provider) {
                return spi::reply<NSString*>(provider, @selector(_IS_symbolNameForVariantKey:), [&](const id<SPITypeRecord> owner) { return [owner _IS_symbolNameForVariantKey:*key]; });
            });
        };
        const auto plain = [](const id<SPITypeRecord> source) {
            return spi::reply(source, @selector(_IS_symbolProvidingRecord), [](const id<SPITypeRecord> owner) {
                return [owner _IS_symbolProvidingRecord];
            }).and_then([](const id<SPITypeRecord> provider) { return spi::reply(provider, @selector(_IS_symbolName), [](const id<SPITypeRecord> owner) { return [owner _IS_symbolName]; }); });
        };
        return (key ? record.and_then(named) : record.and_then(plain)).transform(spi::checked<NSString>).value_or(nil);
    });
}

#pragma clang assume_nonnull end
