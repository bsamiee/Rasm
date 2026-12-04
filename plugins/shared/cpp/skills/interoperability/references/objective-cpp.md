# [OBJECTIVE_CPP]

Covers Objective-C++ sources under ARC behind a C API.

## [01]-[FUNCTIONS]

Sources stop compiling without ARC through `#error`, hold objects in strong fields of C++ aggregates, and open each pool outside the function's `try`, as a C++ exception leaving `@autoreleasepool` skips its drain:

```objcpp
#import <Foundation/Foundation.h>

#include <cstdint>
#include <memory>

#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

enum DocumentStatus : std::uint32_t { DocumentStatusSuccess, DocumentStatusUnreadable, DocumentStatusFailed };

struct Document {
    NSData* contents;
};

extern "C" DocumentStatus document_create(const char* path, Document** document, CFErrorRef* error) noexcept;
extern "C" void document_release(Document* document) noexcept;

DocumentStatus document_create(const char* path, Document** document, CFErrorRef* error) noexcept {
    *document = nullptr;
    @autoreleasepool {
        try {
            NSError* failure = nil;
            NSURL* url = [NSURL fileURLWithFileSystemRepresentation:path isDirectory:NO relativeToURL:nil];
            NSData* contents = [NSData dataWithContentsOfURL:url options:NSDataReadingMappedIfSafe error:&failure];
            if (contents == nil) {
                if (error != nullptr) {
                    *error = (__bridge_retained CFErrorRef)failure;
                }
                return DocumentStatusUnreadable;
            }
            *document = std::make_unique<Document>(contents).release();
            return DocumentStatusSuccess;
        } catch (...) {
            return DocumentStatusFailed;
        }
    }
}

void document_release(Document* document) noexcept { delete document; }
```

- Sources compiled without `-fobjc-arc` build with no warning, and their strong fields retain nothing
- `__bridge_retained` gives `*error` one reference the caller releases, as an `NSError*` out parameter written inside a pool is freed at its end
- `return (__bridge void*)[Item new]` frees the object before its caller reads it, with no report from `-Weverything` or `--analyze`
- Objects autoreleased on a .NET thread or `std::thread` with no pool live until the thread exits, so each function allocating objects holds a pool
- `OBJC_DEBUG_MISSING_POOLS=YES` prints each object autoreleased without a pool
- `<AutoreleasePoolSupport>true</AutoreleasePoolSupport>` drains a pool per .NET thread pool work item, and none on the main thread

## [02]-[BLOCKS]

Blocks capture a C++ reference parameter as a reference and a member through a raw `this`, and a block running after the referenced object ends reads freed memory with no warning. Work passes to a queue as one owner its run ends:

```cpp
#include <dispatch/dispatch.h>

#include <concepts>
#include <memory>
#include <utility>

template <std::move_constructible Work>
    requires std::invocable<Work&>
void run_on(dispatch_queue_t queue, Work work) {
    auto owned = std::make_unique<Work>(std::move(work));
    dispatch_async_f(queue, owned.release(), [](void* context) {
        const std::unique_ptr<Work> held{static_cast<Work*>(context)};
        (*held)();
    });
}
```

- `run_on` compiles in `.cpp` and takes move-only work, which a block refuses as it copies each capture
- `__block` and `std::shared_ptr` captures leave the posting thread an owner, so captured work can end on the posting thread
- Blocks an Objective-C method takes capture locals holding copies, each declared before the block

## [03]-[EXCEPTIONS]

Objective-C and C++ exceptions unwind one stack, and destructors run for exceptions of each language:
- `catch (...)` and `@catch (...)` take both kinds
- `catch (const std::exception&)` passes Objective-C exceptions, and `catch (NSException*)`, `catch (id)`, and `@catch (id)` pass C++ ones

## [04]-[DYNAMIC_LOOKUP]

Classes missing from public headers resolve at run time through a declared interface:

```objcpp
#import <Foundation/Foundation.h>

__attribute__((objc_runtime_visible))
@interface RemoteRenderer : NSObject
+ (instancetype)shared;
- (float)scaleForWidth:(float)width;
@end

extern "C" float renderer_scale(float width) noexcept;

float renderer_scale(float width) noexcept {
    if ([RemoteRenderer class] == Nil || ![RemoteRenderer instancesRespondToSelector:@selector(scaleForWidth:)]) {
        return 1;
    }
    return [[RemoteRenderer shared] scaleForWidth:width];
}
```

- `objc_runtime_visible` makes each class reference a lookup by name answering `Nil`, where a plain `@interface` of an absent class fails to link
- Declared methods give each send its argument types, as `objc_msgSend` cast to a variadic function type passes `float` wrong with no warning
- Selectors of an object whose class is unknown go in a `@protocol`, and `respondsToSelector:` precedes a cast to `NSObject<Name>*`
