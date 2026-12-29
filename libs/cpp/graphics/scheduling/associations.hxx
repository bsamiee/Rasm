#pragma once

#ifdef __OBJC__
#import <Foundation/Foundation.h>
#import <objc/runtime.h>

#pragma clang assume_nonnull begin

@protocol GPUQueueAssociations <NSObject>
@property (nonatomic, readonly) NSMutableData* schedulingClock;
@property (nonatomic, readonly) NSMutableArray<NSMutableData*>* schedulingCachesV3;
@property (nonatomic, readonly) NSMutableData* schedulingCacheSweep;
@end

static inline NSMutableData* scheduling_storage(NSUInteger length) {
    NSMutableData* const storage = [NSMutableData new];
    storage.length = length;
    return storage;
}

static inline id scheduling_associated(id owner, SEL key, id (^open)(void)) {
    @synchronized(owner) {
        const id found = objc_getAssociatedObject(owner, key);
        const id value = found != nil ? found : open();
        objc_setAssociatedObject(owner, key, value, OBJC_ASSOCIATION_RETAIN);
        return value;
    }
}

#pragma clang assume_nonnull end
#endif
