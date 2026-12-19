# Objective-C and Objective-C++

## Objective-C message dispatch

### Selector identity and implementation ABI

When a call site sends `[sink acceptSamples:values fromLabel:label]`, the declaration supplies the argument and result types, and the runtime chooses an implementation using the receiver's dynamic class and the selector. `SEL` represents an interned selector identity. The colon count describes the selector's explicit arguments, while a method's type encoding supplies information about return and argument types. Different classes can implement one selector independently. Objective-C does not overload a selector by differing argument types. [Apple messaging guide](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ObjCRuntimeGuide/Articles/ocrtHowMessagingWorks.html), [Runtime selector reference](https://developer.apple.com/documentation/objectivec/sel).

An implementation is represented by an `IMP`. The underlying function receives hidden `self` and `_cmd` arguments before the declared arguments. The ABI determines its return and argument convention. Ordinary message syntax allows Clang to select the proper ABI entry point and ownership conventions. Calling a saved `IMP` requires the exact function type and bypasses subsequent lookup. That changes behavior if method implementations can be replaced or a different receiver class is used. Use runtime APIs for introspection or established framework integration, and typed messages for ordinary application dispatch. [Apple messaging guide](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ObjCRuntimeGuide/Articles/ocrtHowMessagingWorks.html), [Apple arm64 messenger source](https://github.com/apple-oss-distributions/objc4/blob/main/runtime/Messengers.subproj/objc-msg-arm64.s).

**Class** methods dispatch to class objects through their metaclass machinery. **Instance** methods dispatch using the instance's class. Calling `[super refresh]` uses the same receiver and starts lookup on the superclass path relative to the lexical class. Calling `[self refresh]` starts with the receiver's dynamic class, so an override can be selected. A convention such as “subclass must call super” must define when the superclass implementation runs. [Apple objects and classes](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ObjectiveC/Chapters/ocObjectsClasses.html).

Messaging `nil` gives a nil object result, and the published ABI specifies zero for particular scalar and aggregate result categories. Confirm the documented result category for a signature. A nil send can look like successful absence or a zero measurement, so give the API an explicit outcome when it must distinguish those cases. Message arguments still evaluate. For example, `[maybeSink acceptSamples:makeSamples() fromLabel:@"west"]` can call `makeSamples()` even if `maybeSink` is nil. [Apple nil messaging semantics](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ObjectiveC/Chapters/ocObjectsClasses.html).

### Dynamic resolution and forwarding

Runtime caches accelerate common method dispatch. On a miss the runtime can search class and superclass methods and give the class a chance to resolve a selector. Foundation objects can then participate in forwarding, including an alternate target or an invocation assembled from a method signature. The full forwarding path gives a proxy control over the original message and arguments. The default unresolved route reports an unrecognized selector. `NSProxy` is useful when proxy identity and introspection themselves belong to the behavior. `NSInvocation` requires the matching signature and special handling if arguments must survive beyond the call. [Apple dynamic method resolution](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ObjCRuntimeGuide/Articles/ocrtDynamicResolution.html), [Apple message forwarding](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ObjCRuntimeGuide/Articles/ocrtForwarding.html).

Follow an optional delegate call through four cases. A live delegate implementing `finishBatch` receives it. A live delegate omitting the optional method yields false from the capability query. A weak delegate that has disappeared loads nil. A forwarding proxy can route `finishBatch` successfully and still mislead clients if its `respondsToSelector:` does not describe forwarding. A capability query and a declaration of protocol conformance answer different questions. A protocol's required methods define a contract for adopters. Introspection does not prove every behavior of an arbitrary object.

`@dynamic` tells Clang that accessors will be implemented elsewhere at runtime, as in framework-supported managed properties. **Swizzling** changes method implementations at runtime for a class, so it can affect other users of those selectors, including inherited behavior. A category's collision has similar global consequences. For local observation, use a delegate, block, or explicitly composed proxy whose recipient and scope are visible. [Apple customization guide](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ProgrammingWithObjectiveC/CustomizingExistingClasses/CustomizingExistingClasses.html), [Apple runtime implementation](https://github.com/apple-oss-distributions/objc4/blob/main/runtime/objc-runtime-new.mm).

## Objective-C object architecture

| Mechanism | Contract |
|---|---|
| Class cluster | Public abstract interface chooses a private concrete representation. A subclass needs the documented primitive methods, not assumptions about cluster storage |
| Class extension | Empty category name contributes private declarations to a class's primary implementation and can redeclare a readonly property as readwrite |
| Named category | Registers additional methods on the original class. It cannot add ivars. A category property needs supplied accessors |
| Category selector collision | Loader attaches methods to one shared class. An implementation must not depend on which same-named method wins |
| `objc_setAssociatedObject` | External storage keyed by an address with an association policy. Retain or copy policies can create cycles and do not add ivars |
| `-ObjC` linker option | Loads static archive members implementing Objective-C classes or categories that a symbol-driven archive extraction could otherwise omit |
| Designated initializer | Owns superclass initialization and invariant construction. A convenience initializer delegates within its own class |
| `NS_UNAVAILABLE` | Removes a callable entry from the supported source interface, including inherited initialization paths when redeclared |
| `NS_REQUIRES_SUPER` | Expresses a superclass-call obligation in overrides and enables Clang diagnostics where analyzed |
| `instancetype` | Related result typing improves handling of class factories and initialization across subclass receivers |
| `__kindof` | Permits covariance-like use of subclass instances under a static family constraint. It does not prove the concrete class |
| Lightweight generics | Type arguments refine a compile-time object API. Objective-C runtime metadata identifies the underlying class. Element type arguments are erased |
| `__covariant` and `__contravariant` | Govern substitution in parameterized Objective-C object types. Read/write collections require tighter assumptions than read-only views |
| `NS_ASSUME_NONNULL_BEGIN` | Audited region supplies default nullability for eligible declarations. Nested pointer levels and exceptional nullable cases need their own qualifiers |
| `NS_TYPED_EXTENSIBLE_ENUM` | SDK annotation can refine foreign import of a constant family while preserving its Objective-C representation |
| `objc_direct` | Clang routes eligible calls directly and omits a runtime method entry. Override, forwarding, and selector-discovery designs require normal dispatch |
| Key-value coding | Foundation resolves named accessors and fallback ivars through documented search rules. A string key is a runtime API contract |
| Key-value observing | Notification protocol over eligible properties. Override or manual notification must preserve paired changes and valid observation lifetimes |
| `NSFastEnumeration` | Enumerator supplies batches under a mutation-detection contract. Batch objects and mutation storage must remain valid as documented |
| `objectForKeyedSubscript:` | Keyed read is a message. Mutable assignment invokes the corresponding setter and inherits its nil and copy semantics |
| Indexed subscripting | Bracket syntax sends indexed getter or setter messages. It preserves collection bounds behavior and can raise on invalid indices |

Class clusters demonstrate a more general API seam than subclassing a mutable facade with boxed state. A single immutable series can represent packed data, a slice backed by retained storage, and a sparse zero series through private classes. A consumer can request a documented primitive such as count or range enumeration. A concrete subclass supplies that primitive according to its storage and preserves bounds and copy behavior. When a client needs direct memory, name it as a separate capability and expose an owning object or a synchronous scoped access operation. A pointer returned from a method has no implicit ownership relationship to its Objective-C receiver. [Apple class clusters](https://developer.apple.com/library/archive/documentation/General/Conceptual/CocoaEncyclopedia/ClassClusters/ClassClusters.html), [Class extensions and categories](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ProgrammingWithObjectiveC/CustomizingExistingClasses/CustomizingExistingClasses.html), [Static archives and categories](https://developer.apple.com/library/archive/qa/qa1490/_index.html), [Clang attributes](https://clang.llvm.org/docs/AttributeReference.html), [Apple key-value coding](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/KeyValueCoding/BasicPrinciples.html).

KVC and KVO encode names outside the type checker. A public array property does not imply that mutating a separately retained `NSMutableArray` will send changes for that property. Immutable snapshots and explicit versioned change messages make the emission boundary a value decision. Frameworks that require KVC can use their mutation proxies and document the key-path contract. A runtime observation mechanism cannot infer the intended atomicity of a batch of related properties. [Apple KVO compliance](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/KeyValueObserving/Articles/KVOCompliance.html), [Apple collection accessors](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/KeyValueCoding/AccessingCollectionProperties.html).

## ARC ownership and transfer

| Mechanism | Contract |
|---|---|
| `__strong` | Owning slot. Assignments replace ownership of the previous value |
| `__weak` | Zeroing weak slot. A load can obtain the object before its final destruction or observe nil |
| `__unsafe_unretained` | Nonowning pointer without zeroing. Storage can outlive the referenced object |
| `__autoreleasing` | Qualifier used for autoreleasing storage, including ordinary Objective-C object out-parameters |
| Pass-by-writeback | Clang can adapt the address of a strong local to a temporary autoreleasing argument and write back |
| Retained `+1` result | Caller receives ownership. ARC interprets the method family or explicit convention attributes |
| Unretained `+0` result | Caller receives a usable result according to the call convention and retains it when ownership is needed |
| `alloc`, `new`, `copy`, `mutableCopy` families | Selector spelling carries default ownership semantics. Rename with method-family behavior in mind |
| `init` family | Consumes the incoming owned receiver under ARC's initializer rules and can replace it |
| `ns_returns_retained` | Explicit Clang ownership convention supplies a retained result when ordinary naming is insufficient |
| `ns_consumed` | Declares transfer of an owned Objective-C parameter into the callee |
| `objc_method_family` | Specifies or overrides a family when spelling would otherwise determine semantics |
| `@autoreleasepool` | Bounds release of autoreleased objects on the executing thread. Strong ownership can extend their lifetime past the pool |
| `objc_precise_lifetime` | Keeps a strong local's lifetime through its defining scope. ARC can otherwise release an imprecise-lifetime variable after its last use |
| `__bridge` | Converts compatible pointer representations without transferring ownership |
| `__bridge_retained` | Exports an owned reference into a non-ARC pointer representation, requiring a matching release |
| `__bridge_transfer` | Transfers a retained non-ARC reference into ARC ownership |
| Toll-free bridging | Type-specific compatibility between certain Foundation and Core Foundation object types independent of cast ownership |
| Core Foundation Create/Copy | Returns an owned reference under the published convention and needs a balancing release or transfer |
| Core Foundation Get | Returns a borrowed reference under the convention. Retain if its owner can expire or replace it |
| ARC exception cleanup | Clang's ARC exception cleanup defaults differ between Objective-C and Objective-C++. Explicit flags and platform ABI govern the result |

```objectivec
#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>

NSString *copyLabel(CFStringRef source) {
    return CFBridgingRelease(CFStringCreateCopy(kCFAllocatorDefault, source));
}

CFStringRef createLabelToken(NSString *source) CF_RETURNS_RETAINED;
CFStringRef createLabelToken(NSString *source) {
    return (__bridge_retained CFStringRef)source;
}
```

`CFStringCreateCopy` produces a retained reference even when its implementation can reuse an immutable object. `CFBridgingRelease` consumes that obligation and gives the result to ARC. `createLabelToken` sends one ownership obligation in the other direction. Pass a borrowed token through `__bridge` only while the supplier keeps its referenced object alive. A bridge cast does not convert arbitrary representations, and passing a `void *` through a C callback bypasses ARC handling unless the foreign context's dispose path explicitly balances the transfer. [Clang ARC specification](https://clang.llvm.org/docs/AutomaticReferenceCounting.html), [Core Foundation ownership](https://developer.apple.com/library/archive/documentation/CoreFoundation/Conceptual/CFMemoryMgmt/Concepts/Ownership.html).

A borrowed native pointer obtained from a temporary Cocoa object needs special attention. In `const void *bytes = data.bytes;`, ARC tracks subsequent uses of `data`, not general provenance derived from every interior pointer. Follow the API's interior-pointer annotation and lifetime rules. For queued work, capture immutable `NSData` itself and derive its byte pointer on the worker in an ownership scope, or copy into an owning native buffer before enqueue. A no-copy initializer changes which party releases the storage. Its deallocator has its own threading and lifetime contract. [Clang ARC interior pointers](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#interior-pointers), [Foundation NSData](https://developer.apple.com/documentation/foundation/nsdata).

A property declared `atomic` can mediate individual accessor operations without preserving a multistep invariant. A weak pointer can be safely loaded under the runtime's weak semantics while the delegate's state remains confined to a particular queue. Take one strong local before checking `respondsToSelector:` and invoking the delegate. Two independent weak loads can observe different lifetimes. `copy` on a collection establishes a snapshot of the container according to its implementation, while its element objects can remain shared and mutable. [Clang ARC ownership semantics](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#semantics), [Apple declared properties](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ObjectiveC/Chapters/ocProperties.html).

## Blocks, queues, and operation state

| Mechanism | Contract |
|---|---|
| Block literal | Closure with an invocation signature and compiler-generated environment |
| Global block | Captures no automatic storage requiring a copied environment |
| Stack block | Initial block environment can refer to the defining stack until copied for escape |
| Heap block | Copy of escaping block with capture-specific copy and dispose behavior |
| `__block` storage | Shared by-reference cell whose forwarding pointer allows migration to heap storage |
| `NS_NOESCAPE` | Clang contract for a block argument that the callee does not let escape the call |
| `copy` block property | Expresses owned escaping callable semantics in a Cocoa interface |
| Implicit `self` capture | Access to an ivar through a block captures its owning object unless explicit capture structure avoids it |
| Zeroing weak promotion | Load weak target into one strong local during delivery. The target remains alive for uses of that local |
| Notification block observer | Notification center retains the observer registration. Explicit token removal defines observation lifetime |
| Serial dispatch queue | Orders submitted blocks relative to that queue. Direct synchronous dispatch to the same queue can deadlock |
| Barrier work | Exclusive phase on a suitable private concurrent queue. It does not grant exclusivity across unrelated access paths |
| Dispatch source | Coalesces events according to its type and lifecycle. Cancellation and final resource release have separate delivery semantics |
| Target queue | Defines execution hierarchy and can funnel work from multiple queues into a serialization domain |
| Autorelease frequency | Queue configuration or explicit pools govern bounded temporary-object retention during long work |

A block under ARC strongly captures referenced Objective-C objects by default. `__block` changes storage identity, not the ownership qualifier. A cycle `owner → stored block → owner` survives if no edge is removed. A temporary capture by one enqueued block keeps its object alive until disposal and need not be a cycle. Weak capture solves the ownership issue only when losing the receiver is an allowed completion outcome. [Clang blocks language specification](https://clang.llvm.org/docs/BlockLanguageSpec.html), [Blocks ABI](https://clang.llvm.org/docs/Block-ABI-Apple.html), [ARC and blocks](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#blocks).

The following one-shot relay has a precise race result. Initialization sets a private serial queue and copies the provided handler before publication. Both completion and cancellation enter the same serial queue. The first queued operation to take or clear the handler wins. Delivery of a claimed handler is asynchronous and proceeds even if a subsequent cancel runs before the callback reaches the main queue.

```objectivec
#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>

@interface ReadingDelivery : NSObject
- (instancetype)initWithHandler:(void (^)(NSData *))handler;
- (void)complete:(NSData *)data;
- (void)cancel;
@end

@implementation ReadingDelivery {
    dispatch_queue_t _state;
    void (^_handler)(NSData *);
}

- (instancetype)initWithHandler:(void (^)(NSData *))handler {
    self = [super init];
    if (self) {
        _state = dispatch_queue_create("reading.delivery", DISPATCH_QUEUE_SERIAL);
        _handler = [handler copy];
    }
    return self;
}

- (void)complete:(NSData *)data {
    NSData *snapshot = [data copy];
    dispatch_async(_state, ^{
        void (^handler)(NSData *) = self->_handler;
        self->_handler = nil;
        if (handler) {
            dispatch_async(dispatch_get_main_queue(), ^{ handler(snapshot); });
        }
    });
}

- (void)cancel {
    dispatch_async(_state, ^{ self->_handler = nil; });
}
@end
```

`complete:` copies input before it crosses the queue boundary. The caller must keep a mutable input stable during that copy. Each enqueued state operation captures the delivery object. The main-queue block captures the handler and snapshot independently of it. Clearing `_handler` before calling the recipient prevents a reentrant call from delivering a second result. The relay is at-most-once and can finish silently after cancellation. Exactly-once completion including cancellation needs an explicit cancellation outcome and must deliver it through the same claim. Entry `init` should be made unavailable in a public declaration that requires construction through `initWithHandler:`. [Apple dispatch queues](https://developer.apple.com/library/archive/documentation/General/Conceptual/ConcurrencyProgrammingGuide/OperationQueues/OperationQueues.html).

A block invoked from Objective-C++ can capture a C++ value. Its copy and dispose helpers respect the C++ object's construction and destruction requirements. A block copied for escape is an incompatible vehicle for a direct move-only by-value capture in ordinary block capture semantics. Use a suitable shared owner when the block must copy, or transfer native ownership into a separate operation object and let the block refer to that owner. A block pointer, a C function pointer with a context, a C++ lambda closure type, and `std::move_only_function` have different representations. Adapt them explicitly at the boundary. [Clang blocks captured variables](https://clang.llvm.org/docs/BlockLanguageSpec.html#variables-and-blocks), [Blocks copy and dispose helpers](https://clang.llvm.org/docs/Block-ABI-Apple.html).

## Block algebras and internal iteration

A typed **block algebra** exposes two transitions, accept and stop. Adapt Foundation’s stop flag once at the producer. Synchronous block composition preserves the stop guarantee. Detached work inside a callback can outlive both the call and its cancellation storage.

```objectivec
#import <Foundation/Foundation.h>

typedef BOOL (^ReadingSink)(NSNumber *);
typedef NSNumber * _Nullable (^ReadingDecode)(NSData *);

static BOOL enumerateReadings(NSArray<NSData *> *frames,
                              NS_NOESCAPE ReadingDecode decode,
                              NS_NOESCAPE ReadingSink sink) {
    __block BOOL acceptedAll = YES;
    [frames enumerateObjectsUsingBlock:^(NSData *frame, __unused NSUInteger index, BOOL *stop) {
        NSNumber *value = decode(frame);
        if (value && !sink(value)) {
            acceptedAll = NO;
            *stop = YES;
        }
    }];
    return acceptedAll;
}
```

This producer assumes the selected Foundation enumeration is synchronous and nonconcurrent. Switching to concurrent enumeration changes the stop and mutation contract. The `BOOL *stop` argument belongs to the current callback's lifetime. A stored continuation must have an independent operation state and cannot retain that pointer. A block composition can wrap the sink to aggregate progress, bound accepted results, or transform values without adding state to the producer. For an asynchronous producer, model credit, cancellation, and terminal delivery separately. [Clang block specification](https://clang.llvm.org/docs/BlockLanguageSpec.html), [Foundation NSArray](https://developer.apple.com/documentation/foundation/nsarray).

## Objective-C++ data and error boundaries

A PCM analyzer can borrow an immutable Foundation buffer only for the synchronous native traversal. It has three outcomes for input state: zero samples produces valid empty statistics, partial frames produce a typed error, and full frames produce a summary. Sample variance exists only for two or more samples. The Objective-C interface exposes the distinction without exporting C++ layout, allocator choice, or exceptions.

```objectivec
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface WaveStatistics : NSObject
@property(nonatomic, readonly) NSUInteger count;
@property(nonatomic, readonly, nullable) NSNumber *mean;
@property(nonatomic, readonly, nullable) NSNumber *sampleVariance;

- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
+ (nullable instancetype)statisticsForPCM16LE:(NSData *)data
                                        error:(NSError * _Nullable * _Nullable)error;
@end

NS_ASSUME_NONNULL_END
```

The implementation below belongs in a `.mm` translation unit with the interface visible. Raw signed 16-bit little-endian samples are decoded without requiring alignment, typed native storage, or host endianness. The bounded PCM input keeps floating-point increments finite. The two-population merge carries enough information to combine summaries of disjoint partitions.

```objectivecpp
#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <span>

namespace {

struct Moments {
    std::size_t count{};
    double mean{};
    double m2{};
};

enum class FrameError { incomplete };

constexpr auto merge(Moments left, Moments right) noexcept -> Moments {
    if (left.count == 0) {
        return right;
    }
    if (right.count == 0) {
        return left;
    }
    const auto count = left.count + right.count;
    const auto delta = right.mean - left.mean;
    const auto fraction = static_cast<double>(right.count) / static_cast<double>(count);
    return {
        count,
        left.mean + delta * fraction,
        left.m2 + right.m2 + delta * delta * static_cast<double>(left.count) * fraction
    };
}

constexpr auto sample_at(std::span<const std::byte> bytes, std::size_t index) noexcept -> double {
    const auto offset = index * 2;
    const auto word = std::to_integer<unsigned>(bytes[offset])
                    | (std::to_integer<unsigned>(bytes[offset + 1]) << 8);
    return static_cast<std::int16_t>(word);
}

auto summarize(std::span<const std::byte> bytes) noexcept -> std::expected<Moments, FrameError> {
    if (bytes.size() % 2 != 0) {
        return std::unexpected{FrameError::incomplete};
    }
    const auto frames = std::views::iota(std::size_t{0}, bytes.size() / 2)
        | std::views::transform([bytes](std::size_t index) noexcept {
              return Moments{1, sample_at(bytes, index), 0};
          });
    return std::ranges::fold_left(frames, Moments{}, merge);
}

}

@interface WaveStatistics ()
- (instancetype)initWithCount:(NSUInteger)count
                          mean:(NSNumber * _Nullable)mean
                      variance:(NSNumber * _Nullable)variance;
@end

@implementation WaveStatistics

- (instancetype)initWithCount:(NSUInteger)count
                          mean:(NSNumber *)mean
                      variance:(NSNumber *)variance {
    self = [super init];
    if (self) {
        _count = count;
        _mean = mean;
        _sampleVariance = variance;
    }
    return self;
}

+ (instancetype)statisticsForPCM16LE:(NSData *)data error:(NSError **)error {
    __attribute__((objc_precise_lifetime)) NSData *snapshot = [data copy];
    const auto bytes = std::span{
        static_cast<const std::byte *>(snapshot.bytes), snapshot.length
    };
    const auto summary = summarize(bytes);
    if (!summary) {
        if (error) {
            *error = [NSError errorWithDomain:@"WaveStatistics.PCM"
                                         code:1
                                     userInfo:@{NSLocalizedDescriptionKey :
                                                    @"Incomplete 16-bit PCM frame"}];
        }
        return nil;
    }
    return [[self alloc] initWithCount:summary->count
                                mean:summary->count ? @(summary->mean) : nil
                            variance:summary->count > 1
                                ? @(summary->m2 / static_cast<double>(summary->count - 1))
                                : nil];
}
@end
```

The input bytes `FE FF 00 00 02 00` decode to `[-2, 0, 2]`. The first merge yields `{2, -1, 2}`. Merging the last sample yields `{3, 0, 8}` in exact arithmetic, with sample variance 4. The native evaluation can leave a mean residual near zero because the right partition has weight one third. A final stray byte yields a nil result and fills the optional error slot. Empty input succeeds with `count == 0` and absent moments on the Foundation object. A real variance of zero stays boxed as zero. The bridge generates no interim collection and keeps the immutable owner alive. Concurrent mutation during the initial copy remains outside the method's contract. The numeric merge is associative in exact arithmetic. Floating-point regrouping can change the result, so deterministic parallelization fixes both partition boundaries and merge order. The count addition is bounded if all summaries come from disjoint subsets of one span. A reusable cross-buffer merge must enforce its own total-count bound. [Integer conversion rules](https://eel.is/c++draft/conv.integral), [C++ fold](https://eel.is/c++draft/alg.fold), [Clang ARC precise lifetime](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#precise-lifetime-semantics), [Apple error objects](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ErrorHandlingCocoa/CreateCustomizeNSError/CreateCustomizeNSError.html).

The Cocoa success sentinel is the returned object. Reading `NSError **` as the success indicator is incorrect because existing error storage can retain a previous error. `NSError` carries expected problems. A C++ exception boundary needs an explicit translation strategy if C++ callees can throw. `noexcept` terminates on an escaping C++ exception and does not convert it. Objective-C exceptions such as programmer errors require their own `@try` language and runtime rules. A mixed-language library must specify which exception classes, if any, are expected to cross each boundary. [Apple error handling](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ErrorHandlingCocoa/ErrorHandling/ErrorHandling.html), [Clang ARC exception behavior](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#exceptions).

| Interop mechanism | Consequence |
|---|---|
| Objective-C++ `.mm` | One translation unit can instantiate C++ templates and send Objective-C messages |
| Opaque C handle | C/C++ clients receive a pointer identity with paired factory and destruction functions |
| `extern "C"` | Applies C language linkage where specified. It does not make C++ objects, exceptions, or ownership conventions portable |
| Header-compatible facade | A pure Objective-C header can be imported by `.m` and `.mm` clients, while native state resides in implementation-only declarations |
| ARC-managed C++ member | Clang emits special-member work for qualifying Objective-C pointer members. Copy and destruction can retain and release |
| `__strong` and `__weak` in aggregates | Nontrivial ownership semantics affect initialization, copying, and destruction. Raw byte relocation is unsafe |
| Context and dispose callback | Foreign registration stores context under an explicit ownership and unregister contract |
| Allocator pairing | Release storage in the compatible allocator or module that owns its convention |
| Exception firewall | Public call reports a typed or status error and owns cleanup according to the foreign caller's contract |
| Objective-C method type encoding | Runtime description can support invocation. It is not a general C++ RTTI or ownership schema |
| `@available` | Guards runtime use of APIs according to platform availability metadata. Compile-time declarations still require an adequate SDK |
| Weak import | Symbol availability can vary by deployment. Calling a missing weakly linked function requires its documented availability guard |
| Objective-C runtime selection | ARC, blocks, dispatch intrinsics, and Foundation are separate capabilities. A different runtime does not provide Apple's SDK automatically |

## Clang attributes and ABI selection

| Form | Contract and scope |
|---|---|
| `-fobjc-arc` | Enables ARC semantics for Objective-C retainable pointer types on supported runtimes |
| `-fblocks` | Enables blocks language extension where needed. Runtime and target still determine available block operations |
| `-fobjc-runtime=` | Selects the Objective-C runtime ABI family and version. It does not supply frameworks |
| `-fobjc-arc-exceptions` | Governs ARC cleanup behavior during exception unwinding where supported |
| `[[clang::noescape]]` | Expresses a nonescaping argument. Lifetime analyses can diagnose some contradictory uses |
| `objc_direct_members` | Defaults eligible methods in the annotated Objective-C declarations to direct calls under Clang rules |
| `objc_subclassing_restricted` | Constrains subclassing of an Objective-C class when the representation or API assumes a closed hierarchy |
| `objc_boxable` | Enables boxed syntax for eligible trivially copyable record types through Foundation conventions |
| `__builtin_available` | Clang's C-family availability condition. Objective-C has the corresponding `@available` syntax |

Direct dispatch depends on the statically resolved declaration. Adding a method with the same name through a category cannot replace a direct implementation at compiled call sites. Module imports must carry the same availability and ownership metadata as the underlying declaration. [Clang attribute reference](https://clang.llvm.org/docs/AttributeReference.html) · [Automatic reference counting](https://clang.llvm.org/docs/AutomaticReferenceCounting.html) · [Block ABI](https://clang.llvm.org/docs/Block-ABI-Apple.html)
