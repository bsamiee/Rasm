# [OBJECTIVE_CPP]

Covers Objective-C++ under ARC behind a C interface.

## [01]-[ENTRIES]

Sources refuse to compile without ARC, hold objects in strong fields of a C++ aggregate, and open each pool outside the entry's `try`, as a C++ exception leaving `@autoreleasepool` skips its drain:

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

extern "C" DocumentStatus document_open(const char* path, Document** document, CFErrorRef* error) noexcept;

DocumentStatus document_open(const char* path, Document** document, CFErrorRef* error) noexcept {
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
```

- Sources compiled without `-fobjc-arc` build with no warning and leak each object, and `__has_feature(objc_arc)` alone tells
- `*error` holds one reference the caller ends, and `__bridge_retained` gives it, where an `NSError**` written inside a pool is freed at its end
- Threads .NET or `std::thread` starts have no pool, and each entry allocating objects encloses them in one
- `OBJC_DEBUG_MISSING_POOLS=YES` prints each object autoreleased without a pool
- Compiles report neither bridge nor pool defect under `-Weverything`:

| [INDEX] | [FORM]                                               | [RESULT]                            | [REPORTED_BY]                 |
| :-----: | :--------------------------------------------------- | :---------------------------------- | :---------------------------- |
|  [01]   | `return (__bridge void*)[Item new]`                  | Deallocated before its caller reads | AddressSanitizer              |
|  [02]   | `*error = [NSError ...]` inside `@autoreleasepool`   | Freed at the pool's end             | `--analyze`, AutoreleaseWrite |
|  [03]   | `performSelector:` of a method returning a reference | Leak                                | `-Warc-performSelector-leaks` |
|  [04]   | `objc_msgSend` cast to a variadic function type      | Wrong `float` argument              | Same warning as a right cast  |
|  [05]   | `*error` write through a null pointer                | Crash                               | `--analyze`, CFError          |

## [02]-[BLOCKS]

Blocks capture a reference parameter as a reference and a member through a raw `this`, and a run after either ends reads freed memory with no warning. Work passes to a queue as one owner its run ends:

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

- `run_on` compiles in `.cpp` and takes move-only work, where a block copies each capture and refuses a move-only one
- `__block` and `std::shared_ptr` captures leave the posting thread an owner, and work it holds ends off its queue's thread when the queue runs first
- Blocks an Objective-C method takes capture locals holding copies, each declared before the block

## [03]-[EXCEPTIONS]

Objective-C and C++ exceptions unwind one stack, and each handler takes its own kinds:

| [INDEX] | [HANDLER]                            | [CPP]  | [OBJECTIVE_C] |
| :-----: | :----------------------------------- | :----- | :------------ |
|  [01]   | `catch (...)`                        | Caught | Caught        |
|  [02]   | `catch (NSException*)`, `catch (id)` | Passes | Caught        |
|  [03]   | `catch (const std::exception&)`      | Caught | Passes        |
|  [04]   | `@catch (id)`                        | Passes | Caught        |
|  [05]   | `@catch (...)`                       | Caught | Caught        |

- Destructors run for both kinds

## [04]-[DYNAMIC_LOOKUP]

Classes missing from public headers or from a lower deployment target resolve at run time through a declared interface:

```objcpp
#import <Foundation/Foundation.h>

__attribute__((objc_runtime_visible))
@interface RemoteRenderer : NSObject
+ (instancetype)shared;
- (float)scaleForWidth:(float)width;
@end

static float scale(float width) {
    if ([RemoteRenderer class] == Nil || ![RemoteRenderer instancesRespondToSelector:@selector(scaleForWidth:)]) {
        return 1;
    }
    return [[RemoteRenderer shared] scaleForWidth:width];
}
```

- `objc_runtime_visible` makes a class reference a lookup by name that answers `Nil`, where a plain `@interface` fails to link
- Declared methods give each send its argument types, which neither `performSelector:` nor a variadic cast has
- Selectors of an object whose class is unknown go in a `@protocol`, and `respondsToSelector:` precedes a cast to `NSObject<Name>*`
- Functions of a later release sit inside `__builtin_available`, and the compiler makes each one its header annotates a weak import
- `weak_import` on a declaration of a library's own makes an absent function's address null and an absent class `Nil`, where a strong reference stops the launch
- `-Wunguarded-availability-new` is on by default and reports APIs annotated for a later release than the deployment target
