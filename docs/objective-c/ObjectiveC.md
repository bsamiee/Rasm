# [OBJECTIVE_C]

## [01]-[CLASS_CLUSTERS]

A sample series can be packed, sliced, concatenated or an implicit zero run. One internal iterator folds over logical runs. A slice changes coordinates, a concatenation composes folds, and a zero run contributes a sum in constant time. [Apple class clusters](https://developer.apple.com/library/archive/documentation/General/Conceptual/CocoaEncyclopedia/ClassClusters/ClassClusters.html).

```objectivec
#import <Foundation/Foundation.h>

@protocol SampleRun
- (double)sumInRange:(NSRange)range;
@end

@interface SampleSeries : NSObject
@property(nonatomic, readonly) NSUInteger count;
@property(nonatomic, readonly) NSDictionary<NSString *, NSString *> *metadata;
- (double)foldRange:(NSRange)range from:(double)seed
               step:(double (NS_NOESCAPE ^)(double, id<SampleRun>, NSRange))step;
@end

@interface SampleSeries (Reduction)
- (double)sumInRange:(NSRange)range;
- (NSNumber *)objectAtIndexedSubscript:(NSUInteger)index;
- (NSString * _Nullable)objectForKeyedSubscript:(NSString *)field;
@end

@implementation SampleSeries (Reduction)
- (double)sumInRange:(NSRange)range {
    return [self foldRange:range from:0 step:^double(double total, id<SampleRun> run, NSRange local) {
        return total + [run sumInRange:local];
    }];
}
- (NSNumber *)objectAtIndexedSubscript:(NSUInteger)index {
    return @([self sumInRange:NSMakeRange(index, 1)]);
}
- (NSString * _Nullable)objectForKeyedSubscript:(NSString *)field { return self.metadata[field]; }
@end

@interface ZeroRun : NSObject <SampleRun>
@end

@implementation ZeroRun
- (double)sumInRange:(NSRange)range { return 0; }
@end

static double foldConcatenation(SampleSeries *left, SampleSeries *right, NSRange range,
                                double seed,
                                double (NS_NOESCAPE ^step)(double, id<SampleRun>, NSRange)) {
    const NSUInteger cut = left.count;
    const NSUInteger begin = MIN(range.location, cut);
    const NSUInteger prefix = MIN(range.length, cut - begin);
    return [right foldRange:NSMakeRange(range.location - begin, range.length - prefix)
                       from:[left foldRange:NSMakeRange(begin, prefix) from:seed step:step]
                       step:step];
}
```

Packed runs read only their requested intervals. Suppose a packed run contains `[2, 5]` and the next run contains a million implicit zeros. Summing the interval from index 1 through the end visits packed range `{1, 1}` and zero range `{0, 1000000}`. The runs contribute 5 and 0. A pointer-only primitive would require a contiguous allocation or another access contract for the zeros. Each private class implements `foldRange:from:step:` on checked intervals. An empty interval returns the seed unchanged. The nested send computes the left result before the right fold begins. For a noncommutative example, folding `x ↦ a·x + b` for each run in order composes affine state transitions. Replacing two runs by a single summary requires the composition `(a₂a₁, a₂b₁+b₂)`. A concatenation stores both children with a representable total length and compatible metadata. `foldConcatenation` uses the cached cut to translate both child ranges. Grouping floating-point sums by run can change rounding. The indexed reduction assumes numerical sample equality. Preserving a signed zero or a NaN payload bit for bit would require a direct sample projection.

Normalize a slice of root interval `[base, base + count)` by storing its checked subrange `[base + start, base + start + length)` against the root. Establish `start <= count` and `length <= count - start` before translation, with the root interval already representable. Cached subtree lengths and balanced concatenation preserve logarithmic tree descent. Repeatedly joining to one side instead makes indexed access and recursion linear in the number of joins. A small slice can retain a large root, so an explicit compacting copy solves a storage cost independently of logical equality. Equality and hashing follow logical samples. [Apple class cluster design](https://developer.apple.com/library/archive/documentation/General/Conceptual/CocoaEncyclopedia/ClassClusters/ClassClusters.html), [Foundation equality contract](https://developer.apple.com/documentation/objectivec/nsobjectprotocol/1418795-isequal).

Static operand type selects the subscript send. `series[4]` sends `objectAtIndexedSubscript:` and requires at least five samples. `series[@4]` selects keyed access and violates this declaration's string-key contract. `series[@"unit"]` sends `objectForKeyedSubscript:` to the same receiver and reads field metadata. Assignment uses `setObject:atIndexedSubscript:` or `setObject:forKeyedSubscript:`. NSMutableDictionary removes a key assigned nil. NSMutableArray rejects nil, replaces below `count`, and appends at `count`. An Objective-C++ operand can supply a single appropriate conversion to the integral or object-pointer type. Subscripts and dot syntax send accessors. They provide no address, bindable C++ reference, or atomic read-modify-write. [Clang literals and subscripting](https://clang.llvm.org/docs/ObjectiveCLiterals.html#object-subscripting), [NSMutableDictionary keyed setter](https://developer.apple.com/documentation/foundation/nsmutabledictionary/setobject(_:forkeyedsubscript:)), [NSMutableArray indexed setter](https://developer.apple.com/documentation/foundation/nsmutablearray/setobject%3Aatindexedsubscript%3A), [Apple declared properties](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ObjectiveC/Chapters/ocProperties.html).

## [02]-[MESSAGE_DISPATCH]

Each `sumInRange:` send selects an implementation from the run's dynamic class and selector. The method cache is the fast path. `[super sumInRange:range]` keeps the receiver and starts lookup at the lexical superclass. A further send to `self` resumes dynamic lookup. A class send targets a class object and searches its metaclass. `+resolveInstanceMethod:` can install a missing instance method on the class. `+resolveClassMethod:` installs on the metaclass. [Apple messaging guide](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ObjCRuntimeGuide/Articles/ocrtHowMessagingWorks.html), [Dynamic method resolution](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ObjCRuntimeGuide/Articles/ocrtDynamicResolution.html), [Apple arm64 messenger](https://github.com/apple-oss-distributions/objc4/blob/main/runtime/Messengers.subproj/objc-msg-arm64.s).

Binding the implementation to a function pointer changes the time of dispatch. Capture from a nonnil run implementing the method, then replace the implementation. Subsequent sends see the replacement, while calling the saved pointer still reaches the previous implementation. [Apple runtime method lookup and replacement](https://github.com/apple-oss-distributions/objc4/blob/main/runtime/objc-runtime-new.mm).

```objectivec
static double sumUsingBoundImplementation(NSObject<SampleRun> *run, NSRange range) {
    SEL selector = @selector(sumInRange:);
    double (*sum)(id, SEL, NSRange) =
        (double (*)(id, SEL, NSRange))[run methodForSelector:selector];
    return sum(run, selector, range);
}
```

Protocol-qualified `id<SampleRun>` supplies parameter and result types, variadic status, and ARC conventions. A selector names argument positions independently of those facts. Calling an `IMP` requires the exact function type, including `self`, `_cmd`, and ownership annotations for a retained result or consumed parameter. An erased `id` receiver leaves Clang to infer a signature from visible declarations. A true nil send evaluates its arguments and returns nil or documented scalar zero. Aggregate results depend on ABI and generated caller behavior. Calling a bound implementation bypasses the messenger's nil handling, future lookup, and forwarding. [Clang ARC calling conventions](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#retainable-object-pointers-as-operands-and-arguments), [Apple nil messaging rules](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ObjectiveC/Chapters/ocObjectsClasses.html).

After dynamic resolution, fast forwarding can redirect an unresolved send with `forwardingTargetForSelector:`. Full forwarding pairs `methodSignatureForSelector:` with `forwardInvocation:` so Foundation can form the call. A run proxy can reserve `sumInRange:` and use one selector-to-target policy for both `respondsToSelector:` and forwarding. Give the reserved selector a stable signature from the declared contract. If a proxy instead gets an encoding from one target and forwards after a target change, a replacement that reads a `double` argument in place of `NSRange` can read a different register or stack slot. A weak delegate also needs one strong local for the support query and send. Conformance, selector support, and a runtime method-list entry represent separate facts. An introspection query can trigger resolution. A static-only `objc_non_runtime_protocol` emits no runtime protocol object. [Apple message forwarding](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ObjCRuntimeGuide/Articles/ocrtForwarding.html), [NSProxy](https://developer.apple.com/documentation/foundation/nsproxy), [Clang non-runtime protocols](https://clang.llvm.org/docs/AttributeReference.html#objc-non-runtime-protocol).

NSInvocation represents fixed arguments and excludes variadic and union arguments. Its `retainArguments` retains object arguments and the target and copies documented C strings and blocks. A borrowed `NSError **` or data pointer still expires with its original storage. A proxy that queues work needs an independently owned request and a new result channel. [Using NSInvocation](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/DistrObjects/Tasks/invocations.html), [NSInvocation retainArguments](https://developer.apple.com/documentation/foundation/nsinvocation/retainarguments).

`objc_direct` binds eligible calls within the linkage unit and emits no method-list entry. It cannot satisfy a protocol requirement or take part in overriding, forwarding, or dynamic accessor lookup. The compiler preserves the direct method's nil-result semantics and class initialization. Use `direct` for synthesized property accessors or `objc_direct_members` for eligible members. A class extension can refine readonly to readwrite in the primary implementation. `@dynamic` delegates synthesis to a runtime provider. Named categories add methods, supply their own accessors, and add no ivars. The Apple linker flag `-ObjC` extracts archive members that provide Objective-C classes or categories. A category collision or replacement of an inherited method can change dispatch for other clients. [Clang direct methods](https://clang.llvm.org/docs/AttributeReference.html#objc-direct), [Apple categories and extensions](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ProgrammingWithObjectiveC/CustomizingExistingClasses/CustomizingExistingClasses.html), [Apple static archive linking](https://developer.apple.com/library/archive/qa/qa1490/_index.html).

`objc_setAssociatedObject` adds external storage keyed by a stable address. Retain and copy policies can add ownership cycles. The assign policy leaves a nonzeroing reference. Clear a single association with nil. Removing every association also discards other clients' state. [Apple associative references](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ObjectiveC/Chapters/ocAssociativeReferences.html).

## [03]-[STATIC_CONTRACTS]

Designated initializers establish invariants and delegate to superclass initializers. Convenience initializers delegate within the class. `NS_DESIGNATED_INITIALIZER` exposes that relationship to Clang. Use `NS_UNAVAILABLE` for unsupported construction and `objc_subclassing_restricted` when a concrete result class must be closed. An inheritable factory returning `instancetype` promises related-result typing. A cluster factory returning its own private classes must honor subclass receivers or declare the cluster's base type. `NS_REQUIRES_SUPER` diagnoses an omitted superclass call. Its order belongs to the override contract. [Clang initializer and subclassing attributes](https://clang.llvm.org/docs/AttributeReference.html), [Apple modern Objective-C](https://developer.apple.com/library/archive/releasenotes/ObjectiveC/ModernizationObjC/).

Readonly properties supply getters. Immutable value semantics also require stable backing storage and elements. Copying a mutable collection isolates its membership while sharing element objects. KVC follows a runtime accessor and ivar search order. KVO observes eligible setters and exposes separate operations for to-many mutations. Direct edits to an array bypass its containing property's notification. A KVC mutable-array proxy can instead route mutations through indexed accessors. Publishing an immutable snapshot with one setter makes the observation unit explicit. [Apple KVC accessor search](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/KeyValueCoding/SearchImplementation.html), [Apple KVO compliance](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/KeyValueObserving/Articles/KVOCompliance.html).

| [INDEX] | [DECLARATION]              | [COMPILE_TIME_CONTRACT]                                                              |
| :-----: | :------------------------- | :----------------------------------------------------------------------------------- |
|  [01]   | `id<Readable, NSCopying>`  | Requires both interfaces across classes                                              |
|  [02]   | `__kindof SampleNode *`    | Allows a context-selected subtype of SampleNode                                      |
|  [03]   | `Series<Sample *>`         | Specializes element declarations and erases the argument from runtime class identity |
|  [04]   | `__covariant`              | Producer of `Sample *` can serve clients expecting `NSObject *`                      |
|  [05]   | `__contravariant`          | Consumer of `NSObject *` can serve clients restricted to `Sample *`                  |
|  [06]   | `NS_ASSUME_NONNULL_BEGIN`  | Supplies eligible defaults. Annotate exceptional values and relevant pointer levels  |
|  [07]   | `NS_TYPED_EXTENSIBLE_ENUM` | Imports a typed constant family that permits additional values                       |
|  [08]   | `NS_ERROR_ENUM`            | Associates error codes with the domain that NSError reports                          |

Read-write element parameters need invariance. An `NSArray<Sample *> *` gives reads a static `Sample *` type and supplies no runtime evidence about elements from an archive. Establish the element contract at the decoder. Preserve pointer-layer nullability and ownership in headers shared by `.m` and `.mm`. [Clang Objective-C extensions](https://clang.llvm.org/docs/LanguageExtensions.html#objective-c-features), [Clang nullability](https://clang.llvm.org/docs/AttributeReference.html#nullability-attributes).

`@selector` names a selector, `@protocol(SampleRun)` refers to runtime protocol metadata, and `@encode` returns a C string describing a type. An encoding describes argument layout for runtime consumers and omits nullability, lightweight generic arguments, and call ownership. `-fobjc-encode-cxx-class-template-spec` increases encoding precision for C++ templates. `@(value)` boxes according to the expression's type, including an enum's underlying type. C string boxing requires live, null-terminated UTF-8. `objc_boxable` lets NSValue copy a record representation, leaving embedded pointer lifetimes unchanged. Collection literals require nonnil members, so use an explicit sentinel when absence must survive interchange. [Apple type encodings](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ObjCRuntimeGuide/Articles/ocrtTypeEncodings.html), [Clang boxed expressions](https://clang.llvm.org/docs/ObjectiveCLiterals.html), [Clang encoding option](https://clang.llvm.org/docs/ClangCommandLineReference.html#cmdoption-clang-fobjc-encode-cxx-class-template-spec).

## [04]-[PREDICATES]

Frame queries specify columns for storage and predicates for decoded rows. A threshold captures the same field it declares. An ordered compound derives dependencies by union and evaluation by finding the first child that differs from the operator's identity. A `>=` threshold rejects NaN. Reordering children requires pure, total predicates with a compatible comparison policy. The Objective-C++ excerpts assume Foundation, Dispatch and the standard C++23 headers. Include the Range-v3 headers before Foundation to avoid its `Nil` macro.

```objectivecpp
enum Field : NSUInteger { clipped, peak, rms };
typedef double (^ReadField)(Field);

struct Predicate {
    NSIndexSet *fields;
    BOOL (^matches)(ReadField);
};

static Predicate compare(Field field, BOOL (^accept)(double)) {
    return {[NSIndexSet indexSetWithIndex:field],
            [^BOOL(ReadField read) { return accept(read(field)); } copy]};
}

static Predicate compound(bool identity, const std::same_as<Predicate> auto&... children) {
    NSMutableIndexSet *fields = [NSMutableIndexSet indexSet];
    ([fields addIndexes:children.fields], ...);
    NSArray<BOOL (^)(ReadField)> *ordered = @[ children.matches... ];
    return {[fields copy], [^BOOL(ReadField read) {
        const NSUInteger decisive = [ordered indexOfObjectPassingTest:
            ^BOOL(BOOL (^test)(ReadField), NSUInteger, BOOL *) {
                return static_cast<bool>(test(read)) != identity;
            }];
        return (decisive == NSNotFound) == identity;
    } copy]};
}
```

The C++ comma fold unions the field sets. Clang's [pack expansion in a collection literal](https://github.com/llvm/llvm-project/blob/main/clang/test/SemaObjCXX/literals.mm#L124-L155) forms an immutable callback array in the same order. With no children the comma fold does nothing, the array is empty, and the result is the operator's identity. `compound(true, clean, compound(false, peakPass, rmsPass))` uses `clean = compare(clipped, ^BOOL(double flag) { return flag == 0; })`. A clipped row reads neither amplitude. Passing the peak threshold skips RMS. The declared set contains clipped, peak, and RMS. Each plan explicitly copies its capturing block before returning the aggregate. Blocks hide their originating syntax, so preserve a separate typed syntax tree when the same plan must be serialized, normalized, or lowered to another evaluator. A comparison node can retain its threshold, its operand order, and a two- or three-valued comparison policy for every interpreter. [NSArray ordered predicate search](https://developer.apple.com/documentation/foundation/nsarray/indexofobject(passingtest:)), [Clang block captures](https://clang.llvm.org/docs/BlockLanguageSpec.html#variables-and-blocks).

### [04.1]-[QUERY_COMPOSITION]

In the continuation below, a source returns either a frame reader or one of its own completion reasons. Its `nextWithFields:` sends to the active decoder and advances by one frame. An array-backed decoder owns an immutable snapshot and supplies the requested columns or a malformed result. The sink accepts a projected value and can request that delivery stop. Only the driver can report that its budget expired.

```objectivecpp
enum class SourceEnd { exhausted, malformed };
struct CallerStopped {};
struct LimitReached {};
struct FrameEnd { std::variant<SourceEnd, CallerStopped, LimitReached> reason; };

@protocol FrameSource
- (std::expected<ReadField, SourceEnd>)nextWithFields:(NSIndexSet *)fields;
@end

static FrameEnd deliver(id<FrameSource> source, Predicate selection, Field projection,
                        NSInteger limit,
                        NS_NOESCAPE std::expected<void, CallerStopped> (^sink)(double)) {
    NSMutableIndexSet *columns = [selection.fields mutableCopy];
    [columns addIndex:projection];
    auto visits = ranges::views::generate([&] {
        auto frames = ranges::views::generate([&] { return [source nextWithFields:columns]; });
        const auto& next = *ranges::find_if(frames, [&](const auto& frame) {
            return !frame || selection.matches(*frame);
        });
        return next.transform_error([](SourceEnd end) { return FrameEnd{end}; })
            .and_then([&](ReadField read) {
                return sink(read(projection)).transform_error([](CallerStopped stop) {
                    return FrameEnd{stop};
                });
            });
    });
    const std::expected<void, FrameEnd> cap = std::unexpected{FrameEnd{LimitReached{}}};
    auto outcomes = ranges::views::concat(visits | ranges::views::take_exactly(limit),
                                          ranges::views::single(cap));
    return ranges::find_if(outcomes, [](const auto& visit) { return !visit; })->error();
}
```

Nonnegative limits count accepted deliveries. The inner generator caches each pull while the search identifies a match or source termination. The outer generator caches each visit while the search identifies a terminal outcome. A rejected row consumes no budget. Projection for delivery begins only after selection, using the requested column already loaded by the decoder. A caller stop on the last permitted visit wins over the appended limit result. A zero limit never pulls input, and reaching a positive limit leaves the next row unread. An error before the cap keeps its source reason. Each argument's type restricts the reasons its author can construct. For example, rejected, accepted, accepted, malformed with a budget of two runs the sink twice and leaves the malformed row unread. A second call sees `SourceEnd::malformed`. `[&]` borrows local state only because both lazy searches finish inside `deliver`. Returning the view would also export references to the block parameter and the by-value selection. [Range-v3 generator](https://github.com/ericniebler/range-v3/blob/0.12.0/include/range/v3/view/generate.hpp), [Range-v3 take_exactly](https://github.com/ericniebler/range-v3/blob/0.12.0/include/range/v3/view/take_exactly.hpp), [Range-v3 concepts](https://github.com/ericniebler/range-v3/blob/0.12.0/include/concepts/concepts.hpp), [C++ expected transformations](https://eel.is/c++draft/expected.monadic).

NSEnumerator and NSFastEnumeration offer pull and batch traversal. Fast enumeration's item buffer and mutation marker must remain valid while the current batch is used. ARC uses unsafe-unretained item storage and keeps the enumerated collection alive. A mutation marker detects invalidated traversal, while concurrency and semantic mutations of individual elements require their own contracts. Ordered block enumeration can instead expose offsets and an explicit stop slot. A Foundation callback's `BOOL *stop` belongs to that invocation. Concurrent enumeration can already have scheduled work when a stop arrives. [Apple fast enumeration](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ObjectiveC/Chapters/ocFastEnumeration.html), [Clang ARC fast enumeration](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#fast-enumeration-iteration-variables), [NSArray enumeration options](https://developer.apple.com/documentation/foundation/nsarray/enumerateobjects(options:using:)).

## [05]-[OWNERSHIP]

Slot qualifiers govern storage and access. A function or method convention governs transfer across the call. `__strong` owns its referent. A zeroing `__weak` load obtains a temporary strong reference. `__unsafe_unretained` leaves lifetime to the caller. `__autoreleasing` supports autorelease and out-parameter conventions. An atomic property can serialize individual accessor operations while its referent and cross-property invariants still need synchronization. [Clang ARC ownership qualifiers](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#ownership-qualification), [Apple declared properties](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ObjectiveC/Chapters/ocProperties.html).

Method families depend on selector spelling and signature. `newSeries` belongs to `new`, and `newspaper` uses the ordinary convention. `alloc`, `new`, `copy`, and `mutableCopy` families return at +1. An ordinary object result is +0. `init` consumes the owned receiver and returns a +1 result that may be a replacement object or nil. `objc_method_family(none)`, `ns_returns_retained`, `ns_returns_not_retained`, and `ns_consumed` declare exceptions and transfers. Changing an imported declaration's attributes can change ARC operations without changing its pointer representation. [Clang ARC method families](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#method-families).

Passing `&error` from an eligible `NSError *__strong` local to an autoreleasing out-parameter uses a temporary autoreleasing slot and writes back after the call. `NSError * _Nullable __autoreleasing * _Nullable` describes optional error value, slot ownership, and optional slot address. A caller reads the method's result sentinel first because success can leave the error unchanged. A callback storing an error after the call must own separate storage. [Clang pass-by-writeback](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#passing-to-an-out-parameter-by-writeback), [Apple error handling](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ErrorHandlingCocoa/CreateCustomizeNSError/CreateCustomizeNSError.html).

Foreign data objects can borrow immutable bytes and release their owner on disposal. With a custom destructor, Dispatch stores the supplied address and arranges disposal when its storage is no longer referenced. The raw context carries exactly one retained transfer. [Dispatch data creation](https://developer.apple.com/documentation/dispatch/dispatch_data_create).

```objectivec
#import <dispatch/dispatch.h>

static dispatch_data_t shareData(NSData *source, dispatch_queue_t disposalQueue) {
    NSData *owner = [source copy];
    void *context = (__bridge_retained void *)owner;
    return dispatch_data_create(owner.bytes, owner.length, disposalQueue, ^{
        (void)(__bridge_transfer NSData *)context;
    });
}
```

Copying the destructor block copies its C context pointer without retaining the object. The disposal call transfers the +1 back into ARC once. A subrange keeps the underlying storage alive after the original dispatch object is released. An empty request can dispose the unused context immediately through the supplied queue. An ordinary strong object capture offers a different ownership schedule. A block copy retains or copies strong fields in its capture record, and disposing the block releases them. A block that captures the `Predicate` aggregate also copies its strong fields. An Objective-C++ copy or destructor acts on ARC-qualified C++ members, so `std::vector<id>` holds owning entries. `memcpy` over live strong slots duplicates ownership without retaining. Bytewise moves of weak slots break address-based registration. In C, nontrivial ARC members can also make implicit union operations unavailable. [Dispatch data implementation](https://github.com/swiftlang/swift-corelibs-libdispatch/blob/main/src/data.c), [Apple Blocks ABI](https://clang.llvm.org/docs/Block-ABI-Apple.html), [Clang ARC aggregate semantics](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#ownership-qualified-fields-of-structs-and-unions).

Core Foundation Create and Copy results confer +1 ownership even when the API reuses a value. Get results generally borrow. `CFBridgingRelease` transfers a retained result into ARC. `__bridge` changes pointer interpretation without transfer, with documented toll-free pairs establishing representation compatibility. A request to unregister a callback can return while published callbacks still use its context. Tie the transfer back to a disposal callback that follows their final use. [Core Foundation ownership](https://developer.apple.com/library/archive/documentation/CoreFoundation/Conceptual/CFMemoryMgmt/Concepts/Ownership.html), [Apple toll-free bridging](https://developer.apple.com/library/archive/documentation/General/Conceptual/CocoaEncyclopedia/Toll-FreeBridgin/Toll-FreeBridgin.html), [Clang ARC bridge casts](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#bridged-casts).

Clang can end an imprecise automatic strong lifetime at the last use. `objc_precise_lifetime` keeps ownership through scope exit. An accessor annotated `NS_RETURNS_INNER_POINTER` extends its receiver's lifetime at least until the earlier of the caller's final derived-pointer use and the end of its innermost autorelease pool. A derived pointer escaping the caller needs its own owner. An extended lifetime preserves ownership while mutation can still invalidate the address. Capture an immutable owner for queued work and obtain its bytes on the worker. No-copy data initializers use their documented deallocator, which can run wherever final release occurs. [Clang ARC interior pointers](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#interior-pointers), [NSData no-copy initializer](https://developer.apple.com/documentation/foundation/nsdata/init(bytesnocopy:length:deallocator:)).

`@autoreleasepool` bounds autoreleased objects on the executing thread. Strong references can survive the pool, and a dispatch queue can choose per-item autorelease frequency. Strong-local cleanup during exception unwinding defaults off in Objective-C and on in Objective-C++. `-fobjc-arc-exceptions` and its negative form select cleanup explicitly. Weak cleanup follows separate rules. [Clang ARC exceptions](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#exceptions), [Dispatch autorelease frequency](https://developer.apple.com/documentation/dispatch/dispatchqueue/autoreleasefrequency).

## [06]-[BLOCKS]

Blocks pair callable signatures with captured environments. A literal can use global, stack, or heap storage. `__block` makes closures share a by-reference cell that can move to the heap through its forwarding pointer. Reading an ivar captures `self`. A copied block property owns an escaping callback. `NS_NOESCAPE` constrains a parameter's lifetime. `NS_NOESCAPE` can remove the need to copy a borrowed closure. Captured references still need a synchronization policy. Capturing a relay in its own stored block can form a cycle until a terminal event removes the relay's ownership. Notification-center block observers similarly need a token owner and removal. [Clang block variables](https://clang.llvm.org/docs/BlockLanguageSpec.html#variables-and-blocks), [Apple Blocks ABI](https://clang.llvm.org/docs/Block-ABI-Apple.html), [NotificationCenter block observer](https://developer.apple.com/documentation/foundation/notificationcenter/addobserver(forname:object:queue:using:)).

Delivery owns its recipient until the first terminal action claims it. The recipient stores a mandatory copied handler. Completion sends the claimed object a message, and cancellation merely releases the claim. A nil receiver absorbs a send without attempting a call through a missing block.

```objectivecpp
@interface ReadingRecipient : NSObject
@property(nonatomic, copy) void (^handler)(NSData *);
- (void)enqueueReading:(NSData *)reading;
@end

@implementation ReadingRecipient
- (void)enqueueReading:(NSData *)reading {
    NSData *snapshot = [reading copy];
    auto handler = self.handler;
    dispatch_async(dispatch_get_main_queue(), ^{ handler(snapshot); });
}
@end

@interface ReadingDelivery : NSObject
+ (instancetype)deliveryWithHandler:(void (^ _Nonnull)(NSData *))handler;
- (void)complete:(NSData *)reading;
- (void)cancel;
@end

@implementation ReadingDelivery {
    ReadingRecipient *_recipient;
}
+ (instancetype)deliveryWithHandler:(void (^)(NSData *))handler {
    ReadingDelivery *delivery = [self new];
    ReadingRecipient *recipient = [ReadingRecipient new];
    recipient.handler = handler;
    delivery->_recipient = recipient;
    return delivery;
}
- (ReadingRecipient * _Nullable)claim {
    @synchronized (self) {
        return std::exchange(_recipient, nullptr);
    }
}
- (void)complete:(NSData *)reading { [[self claim] enqueueReading:reading]; }
- (void)cancel { [self claim]; }
@end
```

Construction assigns `_recipient` before publication. The exchange is the linearization point. The returned strong reference outlives the synchronized scope, and the main-queue block owns only the handler and immutable snapshot. A losing completion and a winning cancellation create neither snapshot nor main-queue callback. A completion that wins the exchange delivers even if cancellation arrives before it enqueues. A reentrant callback likewise finds the slot empty. The input must remain stable during the winning copy. Swift async import requires exactly one completion per terminal path, so silent cancellation needs a synchronous or callback interface. A variant that imports as async can send the winning recipient a cancellation outcome. [Apple synchronization](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/Multithreading/ThreadSafety/ThreadSafety.html), [Swift async import proposal](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0297-concurrency-objc.md).

Target queues can give child queues a shared serial execution domain. Synchronous redispatch into that domain can deadlock across different queue names. A barrier provides an exclusive phase only for work reaching the appropriate private concurrent queue. Dispatch sources can coalesce events. A cancelled source stops new handler invocations and calls its cancellation handler after in-progress work, when the underlying descriptor can be closed safely. [Concurrency with GCD](https://developer.apple.com/videos/play/wwdc2016/720/), [Dispatch source cancellation](https://developer.apple.com/documentation/dispatch/dispatch_source_set_cancel_handler_f).

Objective-C++ block copy and dispose helpers construct and destroy captured C++ values. By-value capture needs a copyable value. A compatible lambda converts to a block by capturing a copy of the closure. A C trampoline can carry a `std::move_only_function` in an owning context. Its registration must specify whether invocation or disposal destroys that context. A copied shared owner permits retention across queues and leaves final destruction affinity unspecified. [Clang block variables](https://clang.llvm.org/docs/BlockLanguageSpec.html#variables-and-blocks), [Clang lambda-to-block conversion](https://clang.llvm.org/docs/LanguageExtensions.html#interoperability-with-c-11-lambdas).

## [07]-[PCM_REGIONS]

An empty sequence has a count, a singleton adds a mean, and two samples establish a positive denominator for sample variance. `expected` carries framing failure, the outer `optional` carries emptiness, and the inner `optional` distinguishes insufficient data from zero dispersion.

```objectivecpp
class Moments {
    std::size_t count = 1;
    double mean;
    std::optional<double> squaredDeviation;

    Moments(std::size_t size, double average, double m2) noexcept
        : count(size), mean(average), squaredDeviation(m2) {}

public:
    explicit Moments(double sample) noexcept : mean(sample) {}

    static Moments merge(Moments left, Moments right) noexcept {
        const auto count = left.count + right.count;
        const auto delta = right.mean - left.mean;
        const auto weight = static_cast<double>(right.count) / static_cast<double>(count);
        return {count, left.mean + delta * weight,
                left.squaredDeviation.value_or(0) + right.squaredDeviation.value_or(0)
                    + delta * delta * static_cast<double>(left.count) * weight};
    }

    auto estimates() const noexcept {
        return std::tuple{count, mean, squaredDeviation.transform([&](double m2) {
            return m2 / static_cast<double>(count - 1);
        })};
    }
};

static auto measurePCM(NSData *snapshot) -> std::expected<std::optional<Moments>, int> {
    switch (snapshot.length % 2) {
    case 1: return std::unexpected(EINVAL);
    }
    __block std::expected<std::vector<std::span<const std::byte>>, int> regions{std::in_place};
    [snapshot enumerateByteRangesUsingBlock:^(const void *bytes, NSRange range, BOOL *stop) {
        try {
            regions->emplace_back(static_cast<const std::byte *>(bytes), range.length);
        } catch (const std::bad_alloc&) {
            regions = std::unexpected(ENOMEM);
            *stop = YES;
        } catch (const std::length_error&) {
            regions = std::unexpected(EOVERFLOW);
            *stop = YES;
        }
    }];
    return regions.transform([](auto& spans) {
        auto bytes = spans | std::views::join;
        auto frames = std::views::zip_transform([](std::byte low, std::byte high) {
            const auto word = std::to_integer<unsigned>(low) | (std::to_integer<unsigned>(high) << 8);
            return Moments{static_cast<double>(static_cast<std::int16_t>(word))};
        }, bytes | std::views::stride(2), bytes | std::views::drop(1) | std::views::stride(2));
        return std::ranges::fold_left_first(frames, Moments::merge);
    });
}

static NSDictionary<NSString *, NSNumber *> * _Nullable
pcmStatistics(NSData *data, void (NS_NOESCAPE ^reject)(NSError *)) {
    __attribute__((objc_precise_lifetime)) NSData *snapshot = [data copy];
    return measurePCM(snapshot).transform([](const auto& summary) {
        return summary.transform([](const Moments& moments) -> NSDictionary<NSString *, NSNumber *> * {
            const auto [count, mean, variance] = moments.estimates();
            NSMutableDictionary<NSString *, NSNumber *> *result =
                [@{@"count": @(count), @"mean": @(mean)} mutableCopy];
            result[@"sampleVariance"] = variance.transform([](double x) { return @(x); })
                                                .value_or(nullptr);
            return [result copy];
        }).value_or(@{@"count": @0});
    }).transform_error([&](int code) {
        reject([NSError errorWithDomain:NSPOSIXErrorDomain code:code userInfo:nil]);
        return code;
    }).value_or(nullptr);
}
```

Joining spans skips empty regions and preserves byte order without flattening. Striding the joined sequence from logical offsets 0 and 1 pairs global offsets `(2i, 2i + 1)`, even when they belong to different regions. For fragments `[FE] [] [FF 00] [00 02 00]`, the pairs are `FE FF`, `00 00`, and `02 00`. Little-endian assembly and signed conversion yield `[-2, 0, 2]` without unaligned typed loads. Folding −2 and 0 gives count 2, mean −1, and squared deviation 2. Adding the last gives count 3, mean 0, and squared deviation 8 in exact arithmetic, hence sample variance 4. Floating-point results depend on partition and reduction order. [NSData byte-range enumeration](https://developer.apple.com/documentation/foundation/nsdata/enumeratebytes(_:)?language=objc), [C++ zip transform and stride](https://eel.is/c++draft/range.adaptors), [C++ integral conversions](https://eel.is/c++draft/conv.integral).

Odd byte counts fail before decoding. The first-element fold represents valid empty input by absence and never calls the merge with count zero. The variance closure runs only after a merge made a positive denominator possible. Nil dictionary assignment leaves that key absent. An even logical byte offset is a legal independent partition boundary. An odd physical offset needs one neighboring byte across the split, including across empty regions. Counts fit because disjoint partitions account for at most half the length of one NSData. A cross-buffer reducer needs a corresponding bound on the total. `double` also stops representing consecutive integer counts above 2⁵³. Fixed logical cuts and a fixed merge order preserve reproducibility when parallel work precedes the merge. [C++ first-element fold](https://eel.is/c++draft/alg.fold), [C++ optional transformations](https://eel.is/c++draft/optional.monadic).

NSData documents region pointers until deallocation, so the precise-lifetime snapshot owns every borrow during the native fold. Mutable input must stay stable during copying. The callback intercepts allocation and vector length failures before native unwinding could traverse Foundation. Assigning an error destroys the partial vector, the stop slot ends enumeration, and `transform` skips decoding. The facade translates the one remaining error code to `NSError`. An `NSException` remains a separate contract and propagates according to `@try` and `@catch` rules. A C++ `noexcept` boundary terminates on an escaping exception, so fallible native work needs translation inside such a boundary. Independently built C clients can use opaque handles with paired create and destroy operations and documented borrows. `extern "C"` alone supplies neither native layout nor cross-module allocation and unwind conventions. [Clang ARC precise lifetime](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#precise-lifetime-semantics), [Clang ARC exceptions](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#exceptions), [C++ language linkage](https://eel.is/c++draft/dcl.link).

## [08]-[TOOLCHAIN]

Xcode 27.3 build 27C47 supplies the released 27.3 Apple SDKs as of December 19, 2026. The 27.4 platform betas supply newer runtime targets. Upstream LLVM 23.1.8 and Clang 24 development track separate releases. The PCM example uses C++23 `zip_transform`, `stride`, and the ranges folds, implemented together in upstream libc++ 23. The FrameSource example uses Range-v3 0.12.0 `view/generate.hpp`, `view/take_exactly.hpp`, `view/concat.hpp`, `view/single.hpp` and `algorithm/find_if.hpp` under `range/v3/`, together with C++23 monadic `expected`. Check `__cpp_lib_ranges_zip`, `__cpp_lib_ranges_stride`, `__cpp_lib_ranges_fold`, and `__cpp_lib_expected` against the selected headers. A frontend draft-mode flag neither upgrades the library nor adds runtime symbols. [Xcode 27.3 SDKs](https://developer.apple.com/documentation/xcode-release-notes/xcode-27_3-release-notes), [Apple 27.4 platform betas](https://developer.apple.com/news/get-ready-with-latest-beta-27-4/), [LLVM 23.1.8](https://github.com/llvm/llvm-project/releases/tag/llvmorg-23.1.8), [libc++ C++23 status](https://libcxx.llvm.org/Status/Cxx23.html), [Range-v3 0.12.0](https://github.com/ericniebler/range-v3/releases/tag/0.12.0).

Upstream Clang 23 can emit eligible constant Foundation numbers, arrays, and dictionaries on supporting runtimes. A literal with a computed member can still require a runtime factory. C static initialization requires an expression accepted as constant by the active language mode. An Objective-C++ static initializer can instead run dynamic initialization, so successful compilation alone does not establish constant emission. Probe `__has_feature(objc_constant_literals)`. The master opt-out is `-fno-objc-constant-literals`, with controls for individual literal classes. Literal identity remains an implementation choice. [Clang 23 Objective-C changes](https://releases.llvm.org/23.1.0/tools/clang/docs/ReleaseNotes.html#objective-c-language-changes), [Clang literal feature probes](https://clang.llvm.org/docs/LanguageExtensions.html#object-literals-and-subscripting), [Clang target runtime support](https://github.com/llvm/llvm-project/blob/llvmorg-23.1.8/clang/include/clang/Basic/ObjCRuntime.h).

Clang 23's `__has_feature(modules)` reports Clang module-map semantics selected by `-fmodules`. The `-std=c++20` and newer dialects support C++ named modules independently. `@import Foundation` uses the SDK module map and importer metadata. API Notes annotate a header from outside. On an owned declaration, `swift_name`, `enum_extensibility`, `flag_enum` and `swift_attr` state the same refinements, and Swift 6.4.4 imports both forms alike. Clang 23 and Swift 6.5's Clang select one C++ function overload through `Where.Parameters`, a list of its parameter types. Swift 6.4.4's Clang rejects that key and fails the module. Xcode 27 Apple Clang can also annotate operators declared inside C++ classes, for instance to change how an overload imports. `NS_SWIFT_ASYNC`, `NS_SWIFT_SENDABLE`, and `NS_SWIFT_SENDING` describe Swift entry points and type contracts. The Objective-C implementation establishes capture ownership, callback execution context, and exactly-once behavior. [Clang module-probe change](https://releases.llvm.org/23.1.0/tools/clang/docs/ReleaseNotes.html#potentially-breaking-changes), [Clang modules](https://clang.llvm.org/docs/Modules.html), [Clang API Notes](https://clang.llvm.org/docs/APINotes.html), [Xcode 27 Apple Clang changes](https://developer.apple.com/documentation/xcode-release-notes/xcode-27-release-notes), [Clang Swift attributes](https://clang.llvm.org/docs/AttributeReference.html#swift-attributes).

| [INDEX] | [CONTROL]                               | [CONSEQUENCE]                                                                                                                                                |
| :-----: | :-------------------------------------- | :----------------------------------------------------------------------------------------------------------------------------------------------------------- |
|  [01]   | `-fobjc-arc`, `-fobjc-weak`, `-fblocks` | Select ARC, zeroing weak references, and blocks. `__has_feature(objc_arc)`, `__has_feature(objc_arc_weak)` and `__has_feature(blocks)` report active support |
|  [02]   | `-fobjc-runtime=`                       | Selects the Objective-C runtime family and version                                                                                                           |
|  [03]   | `-fobjc-msgsend-selector-stubs`         | Lowers eligible Darwin sends through selector stubs                                                                                                          |
|  [04]   | `-fobjc-msgsend-class-selector-stubs`   | Adds class-specific Darwin selector stubs                                                                                                                    |
|  [05]   | `-fobjc-direct-precondition-thunk`      | Moves nil and class initialization preconditions to thunks                                                                                                   |
|  [06]   | `-std=c++2d` or `-std=gnu++2d`          | Selects an upstream experimental C++ draft dialect for Objective-C++                                                                                         |
|  [07]   | `-fbounds-safety`                       | Selects the published Apple Clang C extension                                                                                                                |
|  [08]   | `-fexperimental-bounds-safety`          | Enables upstream experimental field annotations                                                                                                              |

Foundation, Core Foundation, and Dispatch remain distinct from the Objective-C runtime. The Apple bounds-safety attributes `__counted_by` and `__sized_by` measure elements and bytes, respectively. Upstream field annotations cover a smaller domain than the full external and wide-pointer model. [Clang driver flags](https://clang.llvm.org/docs/ClangCommandLineReference.html), [Apple C bounds checking](https://developer.apple.com/documentation/xcode/enabling-enhanced-security-for-your-app), [Upstream bounds-safety status](https://clang.llvm.org/docs/BoundsSafety/index.html#upstream-status).

Availability declarations record introduction and deprecation per platform. The deployment target affects weak linking, diagnostics, and runtime selection. Apply `@available` or `__builtin_available` to code using newer declarations and follow the guard prescribed for weak imports. The build still needs a declaration in the SDK or imported headers. `__has_attribute` reports whether Clang recognizes the attribute. Availability encodes runtime compatibility. [Clang feature probes](https://clang.llvm.org/docs/LanguageExtensions.html#feature-checking-macros), [Clang availability](https://clang.llvm.org/docs/AttributeReference.html#availability).

Clang 24 development changes AST traversal of Objective-C catch handlers. RecursiveASTVisitor now reaches the exception parameter declaration in `@catch`, so declaration-level analyses can report findings on unchanged source. Separately, C++26 `views::cache_latest` caches the last dereferenced result of a view. It can prevent a subsequent filter and consumer from invoking the same expensive transformation twice. It is an input-only view and does not turn a pure `transform` into a generator that owns source advancement. Check library status independently of frontend dialect flags. [Clang 24 development notes](https://clang.llvm.org/docs/ReleaseNotes.html#objective-c-specific-potentially-breaking-changes), [C++ cache_latest](https://eel.is/c++draft/range.cache.latest), [libc++ C++26 status](https://libcxx.llvm.org/Status/Cxx26.html).
