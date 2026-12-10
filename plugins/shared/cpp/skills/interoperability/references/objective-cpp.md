# [OBJECTIVE_CPP]

Covers Objective-C++26 sources under ARC, Swift concurrency audit headers, `@objc @implementation`, C++ ivar teardown order, and runtime lookup.

## [01]-[FUNCTIONS]

Objective-C++ entries open `@autoreleasepool` around `boundary`, so unwinding drains the pool, and pass errors out as `+1` `CFErrorRef`:

```objcpp
template <std::invocable Work>
auto pooled(Work&& work) noexcept -> document_status {
    @autoreleasepool {
        return boundary(std::forward<Work>(work));
    }
}

extern "C" auto document_create(const char* path, document** out, CFErrorRef* error) noexcept -> document_status {
    return pooled([&] {
        if (error != nullptr) {
            *error = nullptr;
        }
        return require(path != nullptr && out != nullptr, document_status_invalid_argument).and_then([&] {
            NSError* failure = nil;
            NSURL* const url = [NSURL fileURLWithFileSystemRepresentation:path isDirectory:NO relativeToURL:nil];
            NSData* const data = [NSData dataWithContentsOfURL:url options:NSDataReadingMappedIfSafe error:&failure];
            if (error != nullptr && data == nil) {
                *error = (__bridge_retained CFErrorRef)failure;
            }
            return require(data != nil, document_status_unreadable).transform([&] { *out = std::make_unique<document>(data).release(); });
        });
    });
}
```

- `__bridge_retained` gives the caller a reference to release, as an `NSError*` written out drains with the pool
- Apple SDKs require an active autorelease pool on threads calling APIs that autorelease objects, or memory can leak
- `OBJC_DEBUG_MISSING_POOLS=YES` logs autoreleases outside active pools
- `<AutoreleasePoolSupport>true</AutoreleasePoolSupport>` drains a pool after each .NET thread pool work item

## [02]-[BLOCKS]

Blocks capture C++ references and raw `this` pointers without moving ownership, so async dispatches holding move-only state route through `dispatch_async_f`:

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

- `run_on` compiles in `.cpp` and takes move-only lambdas, as copied blocks require copyable C++ captures
- `contain` applies the owning library's exception policy at the dispatch callback
- `__block` and `std::shared_ptr` captures can retain owners on either thread, so they do not guarantee destruction on the worker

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
    RemoteRenderer* const renderer = [RemoteRenderer respondsToSelector:@selector(shared)] ? [RemoteRenderer shared] : nil;
    return [renderer respondsToSelector:@selector(scaleForWidth:)] ? [renderer scaleForWidth:width] : 1.0F;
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
- C++ ivar destructors read their own members alone; ARC leaves their ordering relative to other ivars unspecified
- Stop and join observer work before ivar destruction, without explicitly invoking an ivar destructor that will run again
- Multi-plug-in Objective-C++ dylibs sharing one host register runtime-unique responder classes via `objc_allocateClassPair` + UUID suffix
