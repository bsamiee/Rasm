# [OBJECTIVE_CPP]

Covers Objective-C++26 sources under ARC, Swift concurrency audit headers, `@objc @implementation`, C++ ivar teardown order, and runtime lookup.

## [01]-[FUNCTIONS]

Objective-C++ entries open `@autoreleasepool` around `boundary`, so unwinding drains the pool, and pass errors out as `+1` `CFErrorRef`:

```objcpp
template <typename Work>
auto pooled(Work work) noexcept -> document_status {
    @autoreleasepool {
        return boundary(std::move(work));
    }
}

extern "C" auto document_create(const char* path, document** out, CFErrorRef* error) noexcept -> document_status {
    return pooled([&] {
        NSError* failure = nil;
        NSURL* const url = [NSURL fileURLWithFileSystemRepresentation:path isDirectory:NO relativeToURL:nil];
        NSData* const data = [NSData dataWithContentsOfURL:url options:NSDataReadingMappedIfSafe error:&failure];
        *error = (__bridge_retained CFErrorRef)(data == nil ? failure : nil);
        return require(data != nil, document_status_unreadable).transform([&] { *out = std::make_unique<document>(data).release(); });
    });
}
```

- `__bridge_retained` gives the caller a reference to release, as an `NSError*` written out drains with the pool
- Objects autoreleased on a .NET thread or `std::jthread` without an enclosing `@autoreleasepool` live until thread exit
- `OBJC_DEBUG_MISSING_POOLS=YES` logs autoreleases outside active pools
- `<AutoreleasePoolSupport>true</AutoreleasePoolSupport>` drains a pool after each .NET thread pool work item

## [02]-[BLOCKS]

Blocks capture C++ references and raw `this` pointers without moving ownership, so async dispatches holding move-only state route through `dispatch_async_f`:

```cpp
template <std::invocable Work>
auto run_on(dispatch_queue_t queue, Work work) -> void {
    dispatch_async_f(queue, std::make_unique<Work>(std::move(work)).release(), [](void* context) {
        std::invoke(std::move(*std::unique_ptr<Work>{static_cast<Work*>(context)}));
    });
}
```

- `run_on` compiles in `.cpp` units and takes move-only lambdas, which blocks refuse to copy
- `__block` and `std::shared_ptr` captures keep the posting thread as an owner, risking destruction on the posting thread instead of the worker

## [03]-[EXCEPTIONS]

Objective-C and C++ exceptions share one zero-cost unwind mechanism under 64-bit Darwin ABIs:
- `catch (...)` and `@catch (...)` intercept exceptions thrown from either language
- `catch (const std::exception&)` misses Objective-C exceptions, while `catch (NSException*)`, `catch (id)`, and `@catch (id)` miss C++ exceptions

## [04]-[DYNAMIC_LOOKUP]

Private classes and symbols absent from public SDK headers bind via `objc_runtime_visible` or weak-imported lowercase C declarations:

```objcpp
__attribute__((objc_runtime_visible))
@interface RemoteRenderer : NSObject
+ (instancetype)shared;
- (float)scaleForWidth:(float)width;
@end

extern "C" bool remote_symbol_probe() __asm__("_RemotePrivateProbe") __attribute__((weak_import));

auto renderer_scale(float width) noexcept -> float {
    return [RemoteRenderer instancesRespondToSelector:@selector(scaleForWidth:)] ? [[RemoteRenderer shared] scaleForWidth:width] : 1.0F;
}

auto probe() noexcept -> bool { return remote_symbol_probe != nullptr && remote_symbol_probe(); }
```

- `objc_runtime_visible` looks the class up at run time, and messages to an absent class return `NO`, `0`, or `nil`
- `weak_import` functions link with `-Wl,-U,_<symbol>` when no linked library defines them, and read as `nullptr` when absent
- Declared `@interface` or `@protocol` selectors pass floats in the registers the method reads, and a variadic `objc_msgSend` cast passes garbage

## [05]-[SWIFT_CONCURRENCY_AUDIT]

Objective-C headers imported by Swift 6 wrap declarations in `NS_HEADER_AUDIT_BEGIN(nullability, sendability)` so Swift enforces Sendability and actor isolation:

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
|  [02]   | `NS_SWIFT_SENDABLE`                               | Marks immutable Objective-C class or block parameter `Sendable`              |
|  [03]   | `NS_SWIFT_NONSENDABLE`                            | Explicitly marks an audited type non-`Sendable`                              |
|  [04]   | `NS_SWIFT_MAIN_ACTOR`                             | Isolates Objective-C class, protocol, or method to `@MainActor`              |
|  [05]   | `NS_SWIFT_ASYNC(idx)`                             | Imports completion-handler method as `async` at parameter `idx`              |
|  [06]   | `NS_SWIFT_ASYNC_NOTHROW`                          | Prevents error bridging on `async` completion methods                        |
|  [07]   | `NS_SWIFT_ASYNC_THROWS_ON_FALSE(idx)`             | Throws when `BOOL` parameter `idx` is `NO` (`NS_SWIFT_ASYNC_THROWS_ON_TRUE`) |

- Without `sendability` in `NS_HEADER_AUDIT_BEGIN`, Swift falls back to `@preconcurrency` heuristics, masking data races under strict checking
- Completion blocks passed across actors require `NS_SWIFT_SENDABLE` inside the block declarator `(void (^ NS_SWIFT_SENDABLE)(...))`

## [06]-[OBJC_IMPLEMENTATION_AND_TEARDOWN]

Swift can implement a class an Objective-C header declares, and classes holding C++ ivars follow the runtime's teardown order:
- `@objc @implementation extension <Class>` in Swift implements a header's `@interface` or category, so Objective-C++ callers keep the header
- Objective-C++ runs `-dealloc` body code first and invokes `.cxx_destruct` afterward to destroy C++ ivars and release strong ObjC ivars
- C++ ivar destructors read their own members alone, as `self` and its Objective-C ivars are already released
- Destroy C++ observers explicitly in `-dealloc` before `.cxx_destruct` when background threads hold unretained pointers
- Multi-plug-in Objective-C++ dylibs sharing one host register runtime-unique responder classes via `objc_allocateClassPair` + UUID suffix
