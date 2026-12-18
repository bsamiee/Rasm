# [OBJECTIVE_CPP]

Covers Objective-C++ boundaries under ARC.

## [01]-[FUNCTIONS]

Open an autorelease pool on entry from threads that lack one. Catch exceptions inside the pool so return drains it. Transfer an owned `CFErrorRef` when a caller needs an error after pool exit.

```objcpp
extern "C" auto document_create(const char* path, document** out, CFErrorRef* error) noexcept -> document_status {
    @autoreleasepool {
        return boundary([&] {
            const auto reported = error != nullptr ? std::optional<CFErrorRef&>{*error} : std::nullopt;
            return require(path != nullptr && out != nullptr, document_status_invalid_argument).and_then([&] {
                NSError* failure = nil;
                NSURL* const url = [NSURL fileURLWithFileSystemRepresentation:path isDirectory:NO relativeToURL:nil];
                NSData* const data = [NSData dataWithContentsOfURL:url options:NSDataReadingMappedIfSafe error:&failure];
                return require(data != nil, document_status_unreadable)
                    .transform([&] { *out = std::make_unique<document>(data).release(); })
                    .transform_error([&](document_status status) {
                        return reported.transform([&](CFErrorRef& slot) { slot = (__bridge_retained CFErrorRef)failure; return status; }).value_or(status);
                    });
            });
        });
    }
}
```

- Release a `__bridge_retained` result with `CFRelease` or transfer it back to ARC with `CFBridgingRelease`
- Annotate functions returning an owned Core Foundation object with `CF_RETURNS_RETAINED`
- Open inner pools around high-volume traversals when autoreleased temporaries accumulate between drains
- `OBJC_DEBUG_MISSING_POOLS=YES` logs autoreleases outside active pools
- On macOS, .NET's `<AutoreleasePoolSupport>true</AutoreleasePoolSupport>` drains a pool after each thread pool work item

## [02]-[BLOCKS]

Copying a block copies C++ value captures. Reference captures and raw `this` pointers borrow their objects. Transfer move-only work to `dispatch_async_f`.

```cpp
template <std::invocable Work>
auto run_on(dispatch_queue_t queue, Work work) -> void {
    dispatch_async_f(queue, std::make_unique<Work>(std::move(work)).release(), [](void* context) {
        contain([&] {
            auto held = std::unique_ptr<Work>{static_cast<Work*>(context)};
            std::invoke(std::move(*held));
        });
    });
}
```

- Reclaim submitted storage at callback entry in the worker. Objective-C work in the callback needs a pool when the queue supplies none
- `contain` applies the owning library's exception policy at the dispatch callback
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
