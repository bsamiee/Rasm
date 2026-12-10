# [OBJECTIVE_CPP]

Covers Objective-C++26 sources under ARC, Swift concurrency audit headers, `@objc @implementation`, C++ ivar teardown order, and runtime lookup.

## [01]-[FUNCTIONS]

Objective-C++ boundaries open `@autoreleasepool` outside `boundary()`'s `try` block, hold Foundation objects inside strong C++ fields, and bridge errors outward as `+1` `CFErrorRef`:

```objcpp
template <typename Work>
auto autorelease_boundary(Work work) noexcept -> document_status {
    @autoreleasepool {
        try { return std::move(work)().error_or(document_status_ok); }
        catch (...) { return document_status_failed; }
    }
}
```

```objcpp
extern "C" auto document_create(const char* path, document** out, CFErrorRef* error) noexcept -> document_status {
    return (out == nullptr || path == nullptr) ? document_status_failed : autorelease_boundary([&]() -> std::expected<void, document_status> {
        *out = nullptr;
        NSError* failure = nil;
        NSURL* const url = [NSURL fileURLWithFileSystemRepresentation:path isDirectory:NO relativeToURL:nil];
        NSData* const data = [NSData dataWithContentsOfURL:url options:NSDataReadingMappedIfSafe error:&failure];
        if (data == nil) {
            if (error != nullptr) *error = (__bridge_retained CFErrorRef)failure;
            return std::unexpected{document_status_unreadable};
        }
        *out = std::make_unique<document>(data).release();
        return {};
    });
}
```

- Sources compiled without `-fobjc-arc` emit no warning while strong fields leak or dangle, keeping the `#if !__has_feature(objc_arc)` guard mandatory
- `__bridge_retained` grants `*error` a `+1` reference released by the caller, because an `NSError*` out parameter drains with the pool
- Objects autoreleased on a .NET thread or `std::jthread` without an enclosing `@autoreleasepool` live until thread exit
- `OBJC_DEBUG_MISSING_POOLS=YES` logs autoreleases outside active pools; `<AutoreleasePoolSupport>true</AutoreleasePoolSupport>` drains .NET threads

## [02]-[BLOCKS]

Blocks capture C++ references and raw `this` pointers without moving ownership, so async dispatches holding move-only state route through `dispatch_async_f`:

```cpp
template <std::move_constructible Work>
    requires std::invocable<Work&>
auto run_on(dispatch_queue_t queue, Work work) -> void {
    auto owned = std::make_unique<Work>(std::move(work));
    dispatch_async_f(queue, owned.release(), [](void* context) {
        const std::unique_ptr<Work> held{static_cast<Work*>(context)};
        (*held)();
    });
}
```

- `run_on` compiles in pure `.cpp` units and accepts move-only lambdas rejected by block capture copies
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

extern "C" bool remote_symbol_probe(void) __asm__("_RemotePrivateProbe") __attribute__((weak_import));

auto renderer_scale(float width) noexcept -> float {
    const bool ready = (&remote_symbol_probe != nullptr && remote_symbol_probe())
        && [RemoteRenderer class] != Nil && [RemoteRenderer instancesRespondToSelector:@selector(scaleForWidth:)];
    return ready ? [[RemoteRenderer shared] scaleForWidth:width] : 1.0f;
}
```

- `objc_runtime_visible` resolves class names dynamically as `Nil` when absent without triggering `dyld` missing-symbol aborts
- `__asm__("_SymbolName") __attribute__((weak_import))` wraps private C functions behind lowercase declarations checked via `&sym != nullptr`
- Typed `@interface` or `@protocol` selectors keep ABI register passing intact, whereas variadic `objc_msgSend` casts corrupt float arguments silently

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
      completionHandler:(void (^ NS_SWIFT_SENDABLE)(BOOL updated, NSError* _Nullable error))completion
    NS_SWIFT_ASYNC(2) NS_SWIFT_ASYNC_THROWS_ON_FALSE(1);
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

Objective-C++ files implementing Swift-declared Objective-C interfaces and holding C++ ivars obey strict runtime initialization and teardown ordering:
- `@objc @implementation` inside `.mm` implements a Swift-declared `@objc` interface or category, emitting runtime metadata directly
- Objective-C++ runs `-dealloc` body code first and invokes `.cxx_destruct` afterward to destroy C++ ivars and release strong ObjC ivars
- C++ ivar destructors must never message `self`, read sibling ObjC ivars, or notify observers that retain `self`
- Destroy C++ observers explicitly in `-dealloc` before `.cxx_destruct` when background threads hold unretained pointers
- Multi-plug-in Objective-C++ dylibs sharing one host register runtime-unique responder classes via `objc_allocateClassPair` + UUID suffix
