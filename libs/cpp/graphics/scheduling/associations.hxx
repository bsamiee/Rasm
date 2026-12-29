#pragma once

#import <CoreFoundation/CFBase.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>

#pragma clang assume_nonnull begin

@protocol GPUQueueAssociations <NSObject>
@property (nonatomic, readonly) NSMutableData* schedulingClock;
@property (nonatomic, readonly) NSMutableArray<NSMutableData*>* schedulingCachesV3;
@property (nonatomic, readonly) NSMutableData* schedulingCacheSweep;
@end

CF_EXTERN_C_BEGIN

static inline NSMutableData* scheduling_storage(NSUInteger length) {
    NSMutableData* const storage = [NSMutableData new];
    storage.length = length;
    return storage;
}

static inline id scheduling_associated(id owner, SEL key, id(NS_NOESCAPE ^ open)(void)) {
    @synchronized(owner) {
        const id found = objc_getAssociatedObject(owner, key);
        const id value = found != nil ? found : open();
        objc_setAssociatedObject(owner, key, value, OBJC_ASSOCIATION_RETAIN);
        return value;
    }
}

CF_EXTERN_C_END

#pragma clang assume_nonnull end
