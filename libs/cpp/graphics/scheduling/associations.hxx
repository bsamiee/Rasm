#pragma once

#include <CoreFoundation/CFBase.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

@protocol GPUQueueAssociations <NSObject>
@property (nonatomic, readonly) NSMutableData* schedulingClock;
@property (nonatomic, readonly) NSMutableArray<NSMutableData*>* schedulingCachesV3;
@property (nonatomic, readonly) NSMutableData* schedulingCacheSweep;
@property (nonatomic, readonly) NSMutableDictionary<NSString*, NSNumber*>* schedulingFunctionConstants;
@end

// --- [OPERATIONS] ----------------------------------------------------------------------

CF_EXTERN_C_BEGIN

static inline NSMutableData* scheduling_storage(NSUInteger length) {
    NSMutableData* const storage = [NSMutableData new];
    storage.length = length;
    return storage;
}

static inline id scheduling_associated(id owner, SEL key, id(NS_NOESCAPE ^ open)(void)) {
    const auto attach = [&] {
        @synchronized(owner) {
            const id raced = objc_getAssociatedObject(owner, key);
            const auto create = [&] {
                const id value = open();
                objc_setAssociatedObject(owner, key, value, OBJC_ASSOCIATION_RETAIN);
                return value;
            };
            return raced != nil ? raced : create();
        }
    };
    const id found = objc_getAssociatedObject(owner, key);
    return found != nil ? found : attach();
}

CF_EXTERN_C_END

#pragma clang assume_nonnull end
