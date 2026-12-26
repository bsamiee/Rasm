# [OBJECTIVE_CPP]

Covers Objective-C++ boundaries under ARC.

## [01]-[FUNCTIONS]

Open an autorelease pool on entry from threads that lack one. Catch exceptions inside the pool so return drains it. Declare the owned error slot in the C header's linkage block:

```c
[[gnu::nothrow]] document_status document_create(
    const char* _Nonnull path, document* _Nullable* _Nonnull out, CFErrorRef _Nullable* _Nullable error CF_RETURNS_RETAINED);
[[gnu::nothrow]] void document_destroy(document* _Nonnull handle);
```

`document_create` takes a file system path and a writable output slot. Only success transfers a document to the caller, who releases it with `document_destroy`. Only `document_status_unreadable` writes the optional error slot, transferring a +1 reference when Foundation supplies an error and writing null otherwise.

```objcpp
struct document {
    NSData* data;
};

extern "C" auto document_destroy(document* handle) noexcept -> void { delete handle; }

extern "C" auto document_create(const char* path, document** out, CFErrorRef* error) noexcept -> document_status {
    @autoreleasepool {
        try {
            NSError* failure = nil;
            NSURL* const url = [NSURL fileURLWithFileSystemRepresentation:path isDirectory:NO relativeToURL:nil];
            NSData* const data = [NSData dataWithContentsOfURL:url options:NSDataReadingMappedIfSafe error:&failure];
            return require(data != nil, document_status_unreadable)
                .transform([&] { *out = std::make_unique<document>(data).release(); })
                .transform_error([&](document_status status) {
                    const auto reported = error != nullptr ? std::optional<CFErrorRef&>{*error} : std::nullopt;
                    std::ranges::for_each(reported, [&](CFErrorRef& slot) { slot = (__bridge_retained CFErrorRef)failure; });
                    return status;
                })
                .error_or(document_status_success);
        } catch (const std::bad_alloc&) {
            return document_status_out_of_memory;
        } catch (...) {
            return document_status_failed;
        }
    }
}
```

- ARC keeps the document's strong `data` field alive past the pool drain. Release a non-null transferred error with `CFRelease` or return it to ARC with `CFBridgingRelease`
- Apply `CF_RETURNS_RETAINED` to a function returning an owned Core Foundation object or to the parameter receiving it
- Open inner pools around high-volume traversals when autoreleased temporaries accumulate between drains
- `OBJC_DEBUG_MISSING_POOLS=YES` logs autoreleases outside active pools
- On macOS, .NET's `<AutoreleasePoolSupport>true</AutoreleasePoolSupport>` drains a pool after each thread pool work item

## [02]-[BLOCKS]

Copying a block copies C++ value captures. Reference captures and raw `this` pointers borrow their objects. Transfer move-only work to `dispatch_async_f`.

```cpp
template <std::destructible Work>
    requires std::is_nothrow_invocable_v<Work> && std::same_as<std::invoke_result_t<Work>, void>
auto run_on(dispatch_queue_t queue, Work work) -> void {
    dispatch_async_f(queue, std::make_unique<Work>(std::move(work)).release(), [](void* context) noexcept {
        auto held = std::unique_ptr<Work>{static_cast<Work*>(context)};
        std::invoke(std::move(*held));
    });
}
```

- Reclaim submitted storage at callback entry in the worker. Objective-C work in the callback needs a pool when the queue supplies none
- Allocation can throw before submission. Submitted work handles its own failures without unwinding through Dispatch
- When a lambda forms an escaping block, trace each capture through both scopes and give the block ownership where a borrow would expire
- `__block` and `std::shared_ptr` captures can retain owners on either thread, so they do not guarantee destruction on the worker

## [03]-[EXCEPTIONS]

Objective-C and C++ exceptions share an unwinder on 64-bit Darwin. Separate exception classes with `@catch (NSException*)` and C++ typed catch clauses. Both `catch (...)` and `@catch (...)` can catch either language's exceptions. Keep `-fobjc-arc-exceptions` enabled when recovering. Use `NSError` for routine Cocoa failures.

## [04]-[DYNAMIC_LOOKUP]

Use the host's declared API for optional symbols. Weak-import linked SDK symbols and test availability before use. `objc_runtime_visible` supports host classes published through the Objective-C runtime without a linkable class symbol.

```objcpp
__attribute__((objc_runtime_visible))
@interface RemoteRenderer : NSObject
+ (nullable instancetype)shared;
- (float)scaleForWidth:(float)width;
@end

auto renderer_scale(float width) -> float {
    RemoteRenderer* const renderer = [RemoteRenderer respondsToSelector:@selector(shared)] ? [RemoteRenderer shared] : nil;
    return [renderer respondsToSelector:@selector(scaleForWidth:)] ? [renderer scaleForWidth:width] : 1.0F;
}
```

- Check for class and selector availability, and use a typed method declaration so the compiler emits the correct Objective-C calling convention
- Check the address of a weak-imported C function for null before calling it

## [05]-[SWIFT_CONCURRENCY_AUDIT]

Audit nullability and actor isolation in Objective-C headers imported by Swift. Mark values and blocks sendable only when their implementations satisfy the contract.

```objcpp
NS_HEADER_AUDIT_BEGIN(nullability, sendability)

NS_SWIFT_SENDABLE
@interface GFXRenderSnapshot : NSObject
@property (readonly, nonatomic) uint64_t generation;
- (instancetype)initWithGeneration:(uint64_t)generation;
@end

NS_SWIFT_MAIN_ACTOR
@interface GFXPanelController : NSObject
- (void)refreshSnapshot:(GFXRenderSnapshot*)snapshot
      completionHandler:(void (^NS_SWIFT_SENDABLE)(BOOL updated, NSError* _Nullable error))completion NS_SWIFT_ASYNC(2)
                            NS_SWIFT_ASYNC_THROWS_ON_FALSE(1);
@end

NS_HEADER_AUDIT_END(nullability, sendability)
```

| [INDEX] | [ANNOTATION]                                      | [EFFECT_IN_SWIFT]                                                            |
| :-----: | :------------------------------------------------ | :--------------------------------------------------------------------------- |
|  [01]   | `NS_HEADER_AUDIT_BEGIN(nullability, sendability)` | Defaults parameters nonnull and types `@_nonSendable`                        |
|  [02]   | `NS_SWIFT_SENDABLE`                               | Projects a class as `@unchecked Sendable` or a block as `@Sendable`          |
|  [03]   | `NS_SWIFT_NONSENDABLE`                            | Explicitly marks an audited type non-`Sendable`                              |
|  [04]   | `NS_SWIFT_MAIN_ACTOR`                             | Isolates Objective-C class, protocol, or method to `@MainActor`              |
|  [05]   | `NS_SWIFT_ASYNC(idx)`                             | Imports completion-handler method as `async` at parameter `idx`              |
|  [06]   | `NS_SWIFT_ASYNC_NOTHROW`                          | Prevents error bridging on `async` completion methods                        |
|  [07]   | `NS_SWIFT_ASYNC_THROWS_ON_FALSE(idx)`             | Throws when `BOOL` parameter `idx` is `NO` (`NS_SWIFT_ASYNC_THROWS_ON_TRUE`) |

- Put `NS_SWIFT_SENDABLE` inside a completion block declarator when the block can cross actors
- Invoke an async-imported completion exactly once on every path, including cancellation

## [06]-[OBJC_IMPLEMENTATION_AND_TEARDOWN]

Swift can implement a class an Objective-C header declares, and classes holding C++ ivars follow the runtime's teardown order:
- `@objc @implementation extension <Class>` in Swift implements a header's `@interface` or category, so Objective-C++ callers keep the header
- Objective-C++ runs `-dealloc` body code first and invokes `.cxx_destruct` afterward to destroy C++ ivars and release strong ObjC ivars
- Keep each ivar's destructor independent of other ivars, since ARC gives no ordering guarantee among them
- Stop and join observer work before ivar destruction. The runtime invokes C++ ivar destructors automatically
- Join observer work from an owner outside its threads, as the last release can run inside a callback and a thread cannot join itself
- Give Objective-C classes unique runtime names across plug-ins sharing a process, including classes created with `objc_allocateClassPair`
