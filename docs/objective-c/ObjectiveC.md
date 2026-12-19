# Objective-C and Objective-C++

## Message dispatch and implementation ABI

A selector identifies a message independently of its types. `@selector(readSegment:error:)` names two fixed argument positions. A declaration supplies the return type, parameter types, variadic status, and ARC conventions. Two unrelated classes can implement the same selector with incompatible signatures. A declaration on a concrete receiver or `id<SegmentReader>` gives Clang a signature. Erasing the receiver to `id` can send the same selector using a signature inferred from visible method declarations. A selector, method type encoding, and ownership convention are distinct pieces of information. [Clang ARC language model](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#general), [Apple messaging guide](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ObjCRuntimeGuide/Articles/ocrtHowMessagingWorks.html).

The messenger resolves an implementation from the receiver's dynamic class and selector, with the class's method cache as its fast path. Class messages target class objects and search metaclasses. `[super publish]` keeps the original receiver and starts lookup at the lexical superclass. A subsequent `[self substep]` inside that implementation resumes dynamic lookup from the receiver's class. The lookup origin therefore changes for one send, even when several methods collaborate on the same receiver. [Apple objects and classes](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ObjectiveC/Chapters/ocObjectsClasses.html), [Apple arm64 messenger source](https://github.com/apple-oss-distributions/objc4/blob/main/runtime/Messengers.subproj/objc-msg-arm64.s).

A C call through an `IMP` requires a function type with `self`, `_cmd`, the declared parameters, and the correct result convention. For a struct-valued method, arm64 and x86-64 can use different return conventions. For an owned result or consumed parameter, the ARC annotations on the function type must match the method. Capturing an `IMP` also fixes the selected implementation and bypasses later lookup, replacement, forwarding, and nil-receiver behavior. A lookup cached for one class is insufficient for a different dynamic class. Use normal message syntax when the call depends on any of these semantics. [Clang ARC consumed and retained conventions](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#retainable-object-pointers-as-operands-and-arguments), [Apple runtime implementation](https://github.com/apple-oss-distributions/objc4/blob/main/runtime/objc-runtime-new.mm).

A nil send still evaluates its arguments. Object results are nil and documented scalar results are zero. For aggregates, the target ABI and generated caller matter. The arm64 messenger's nil branch clears return registers and leaves indirect result storage to the caller's generated code. An API that treats zero as a valid measurement needs a separate absence outcome. `[maybeReader readSegment:nextRange() error:&error]` can advance the range source and leave the error slot untouched when the receiver is nil. [Apple nil messaging rules](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ObjectiveC/Chapters/ocObjectsClasses.html), [Apple arm64 nil path](https://github.com/apple-oss-distributions/objc4/blob/main/runtime/Messengers.subproj/objc-msg-arm64.s).

### Resolution, forwarding, and introspection

Dynamic resolution can install an implementation through `+resolveInstanceMethod:` or `+resolveClassMethod:`. For a class method, the installation belongs to the metaclass. An introspection operation such as `respondsToSelector:` can itself trigger resolution. `@dynamic` suppresses accessor synthesis and tells Clang an implementation will be supplied separately. The class or framework still has to provide the implementation. [Dynamic method resolution](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ObjCRuntimeGuide/Articles/ocrtDynamicResolution.html), [Apple customization guide](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ProgrammingWithObjectiveC/CustomizingExistingClasses/CustomizingExistingClasses.html).

After resolution, an `NSObject` forwarding policy can redirect an unresolved message with `forwardingTargetForSelector:`. Full forwarding pairs `methodSignatureForSelector:` with `forwardInvocation:` so Foundation can form the call using the declared ABI. An `NSProxy` subclass can make forwarding its primary behavior. Its selector support and protocol introspection should represent the proxy's chosen contract. Advertising every capability of a target can accidentally expose selectors outside that contract. Falling through the superclass implementation retains the unrecognized-selector behavior. [Apple runtime forwarding](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ObjCRuntimeGuide/Articles/ocrtForwarding.html), [NSProxy](https://developer.apple.com/documentation/foundation/nsproxy).

A proxy for `-readSegment:error:` can reserve that selector, return the immutable target's signature for it, and synchronously invoke that target. All three decisions, signature lookup, `respondsToSelector:`, and invocation, can use the same selector and target policy. A mutable routing table needs a stable signature per routed selector across those calls. Otherwise the signature can describe one target while forwarding invokes another with incompatible argument layout. An `NSInvocation` describes fixed arguments and excludes variadic calls and union arguments. `retainArguments` retains object arguments and the target and copies documented C strings and blocks. A caller's `NSError **`, buffer pointer, or other borrowed address can still expire when the original send completes. Retaining an invocation is therefore insufficient for turning arbitrary synchronous messages into asynchronous operations. [Using NSInvocation](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/DistrObjects/Tasks/invocations.html), [NSInvocation retainArguments](https://developer.apple.com/documentation/foundation/nsinvocation/retainarguments).

A required protocol method is a source-level obligation. An optional delegate method requires a selector-support decision. A weak delegate can disappear between two independent loads, so promote it once to a strong local and query and invoke through that local. Protocol conformance, presence of a runtime method entry, and the ability to handle a forwarded send are separate predicates. Clang's `objc_non_runtime_protocol` supports a protocol used exclusively for static checking. Its metadata is absent from runtime lookup and `@protocol(ProtocolName)` is unavailable for it. [Clang weak loads](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#semantics), [Clang non-runtime protocols](https://clang.llvm.org/docs/AttributeReference.html#objc-non-runtime-protocol).

### Direct methods, categories, and replacement

`objc_direct` gives a statically resolved send a direct, hidden implementation symbol within the linkage unit. The method has no dynamic method-list entry, cannot satisfy a protocol requirement, and cannot participate in overriding or forwarding. A nil send still produces the zero result specified for direct methods, and a direct class send still performs class initialization. A property can declare `direct` for its implicit accessors, while `objc_direct_members` supplies the eligible default for a class interface, extension, or implementation. Dynamic hooks such as KVC and KVO need discoverable accessors. [Clang direct method attributes](https://clang.llvm.org/docs/AttributeReference.html#objc-direct).

A class extension contributes declarations to the class's primary implementation. It can refine a readonly property to readwrite for private use. A named category adds methods to the original class and cannot add ivars. A category property needs an implementation of its accessors. A static archive can contain a category with no referenced ordinary symbol, so `-ObjC` tells the Apple linker to extract members implementing Objective-C classes or categories. Category selector collisions and swizzling both alter shared dispatch. In particular, changing the implementation of a `Method` obtained by searching a subclass can change an inherited method owned by a superclass. Delegation or composition keeps extension behavior local to the configured objects. [Apple class extensions and categories](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ProgrammingWithObjectiveC/CustomizingExistingClasses/CustomizingExistingClasses.html), [Apple static archive category linking](https://developer.apple.com/library/archive/qa/qa1490/_index.html), [Apple runtime method lookup and replacement](https://github.com/apple-oss-distributions/objc4/blob/main/runtime/objc-runtime-new.mm).

Associated objects provide external storage under an address key and policy. A distinct stable key address separates independent clients. Retain and copy policies can add ownership cycles, and the assign policy leaves a nonzeroing association. Clear an individual association by setting its value to nil. Removing every association also discards other clients' state. [Apple associative references](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ObjectiveC/Chapters/ocAssociativeReferences.html), [objc_removeAssociatedObjects](https://developer.apple.com/documentation/objectivec/objc_removeassociatedobjects%28_%3A%29).

## Representation, construction, and static contracts

A class cluster gives an immutable logical value one API and several private storage classes. A sample series can hold packed samples, a retained slice, concatenated segments, or an implicit zero run. Keep the primitives representation-neutral. Count, checked range access, and ordered enumeration of logical runs work across all four classes. A primitive that returns one contiguous pointer would force concatenations and zero runs to materialize. Scope a native access block to one available run, or publish an explicit conversion that returns an owning contiguous buffer. [Apple class clusters](https://developer.apple.com/library/archive/documentation/General/Conceptual/CocoaEncyclopedia/ClassClusters/ClassClusters.html), [NSData range enumeration](https://developer.apple.com/documentation/foundation/nsdata/enumeratebytes(_:)?language=objc).

A slice can reduce nested offsets to one interval over a retained root, and concatenation can discard empty operands and coalesce adjacent runs. Keep cumulative lengths representable and use subtraction when checking an unsigned range. Recursively chaining a linear number of concatenations creates linear random access and recursion depth even when construction stays cheap. Cached subtree lengths and balanced concatenation change those costs without changing the public value. Equality and hashing follow logical contents. A small slice that retains a large backing object can justify an explicit compacting operation independently of its equality or identity. [Apple class cluster design](https://developer.apple.com/library/archive/documentation/General/Conceptual/CocoaEncyclopedia/ClassClusters/ClassClusters.html), [Foundation equality contract](https://developer.apple.com/documentation/objectivec/nsobjectprotocol/1418795-isequal).

Use a designated initializer to establish a concrete class's invariants once. `NS_DESIGNATED_INITIALIZER` tells Clang which initializer has to delegate upward, and convenience initializers delegate within their own class. A cluster factory can select private representations, whereas a normal inheritable factory with an `instancetype` result promises related-result typing at the call site. A factory that always returns a sibling concrete object cannot fulfill that promise for arbitrary subclass receivers. Use `NS_UNAVAILABLE` for unsupported inherited construction paths and `objc_subclassing_restricted` on a concrete class that requires a closed hierarchy. `NS_REQUIRES_SUPER` diagnoses a missing superclass call in an override, while ordering and state assumptions belong in the method contract. [Clang initializer and subclassing attributes](https://clang.llvm.org/docs/AttributeReference.html), [Apple adopting modern Objective-C](https://developer.apple.com/library/archive/releasenotes/ObjectiveC/ModernizationObjC/).

A readonly property is an accessor interface. Immutable value semantics require the backing state and logical elements to remain stable. Foundation container copying is ordinarily shallow with respect to elements. Copying a mutable container isolates its membership from later edits, while shared mutable elements can still change logical equality or recorded events. KVC uses runtime keys and a documented accessor and ivar search order. KVO wraps eligible changes and has distinct accessors and mutation proxies for to-many relationships. Direct edits to a shared mutable array bypass notification through its containing property, and independent notifications expose intermediate states. An immutable snapshot and one replacement message make the observation unit explicit. [Apple KVC accessor search](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/KeyValueCoding/SearchImplementation.html), [Apple collection accessors](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/KeyValueCoding/AccessingCollectionProperties.html), [Apple KVO compliance](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/KeyValueObserving/Articles/KVOCompliance.html).

| Declaration | Contract at the boundary |
|---|---|
| `id<Readable, NSCopying>` | Interface requirements across classes. Runtime conformance records adoption. A forwarded send still needs a compatible implementation |
| `__kindof SampleNode *` | Allows a subtype of the bounded family where context determines the desired type. A concrete subtype still needs independent evidence |
| `Series<Sample *>` | Lightweight generic arguments specialize declarations at compile time and erase from class identity at runtime |
| `__covariant` or `__contravariant` parameters | A producer can widen its result type and a consumer can narrow the type of accepted arguments. Unrestricted read and write through one parameter requires invariance for sound substitution |
| `NS_ASSUME_NONNULL_BEGIN` | Supplies default nullability in eligible declarations. Annotate each relevant pointer level and spell out exceptional nullable paths |
| `NS_TYPED_EXTENSIBLE_ENUM` | Defines a typed constant family for import while retaining the underlying Objective-C representation. Extensibility permits values beyond the declared constants |
| `NS_ERROR_ENUM` | Associates an error-code enum with a domain for source tooling and import. The Objective-C runtime represents the domain and code through `NSError` |

Clang can diagnose type and nullability mismatches, but erased container types cannot certify elements decoded from a property list, archives, or otherwise untyped input. An `NSArray<Sample *> *` declaration gives element access a static `Sample *` type regardless of the objects currently stored. A decoder should create the typed collection after establishing its element contract. When a public header must be consumed by both `.m` and `.mm`, keep its pointer layers and ownership annotations identical in both language modes. [Clang Objective-C language extensions](https://clang.llvm.org/docs/LanguageExtensions.html#objective-c-features), [Clang nullability attributes](https://clang.llvm.org/docs/AttributeReference.html#nullability-attributes), [Clang API Notes](https://clang.llvm.org/docs/APINotes.html).

## Expression grammar and typed subscripting

`@selector` is a selector expression, `@protocol` refers to runtime protocol metadata, and `@encode` produces a C string describing a type encoding. An `@encode` string can describe an invocation's data layout without expressing lightweight generic arguments, nullability, or the ownership behavior of a call. Objective-C++ can change some encoding precision via `-fobjc-encode-cxx-class-template-spec`. The encoding remains a runtime type description and cannot stand in for C++ layout, RTTI, or lifetime rules. [Apple type encodings](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ObjCRuntimeGuide/Articles/ocrtTypeEncodings.html), [Clang command-line reference](https://clang.llvm.org/docs/ClangCommandLineReference.html#cmdoption-clang-fobjc-encode-cxx-class-template-spec).

`@(value)` selects boxing from the expression type. An enum uses its underlying integral type, so boxing after conversion can change which numeric factory and representation apply. A C string expression requires a live, null-terminated UTF-8 string. `objc_boxable` allows eligible record values to use Foundation's `NSValue` boxing. Use it for value records with an agreed encoding and layout. Boxing copies the record representation. Embedded pointer fields retain their original lifetime and address-space constraints. Container literals require nonnil members and copy dictionary keys through the collection contract. Use an explicit sentinel where absent, empty, and present values must survive interchange. [Clang Objective-C literals and boxed expressions](https://clang.llvm.org/docs/ObjectiveCLiterals.html), [NSValue](https://developer.apple.com/documentation/foundation/nsvalue).

Subscript classification uses the static operand type. For the same object, `series[4]` sends `objectAtIndexedSubscript:`, while `series[@4]` sends `objectForKeyedSubscript:`. An API may give the integral offset and the boxed key distinct meanings. A simple assignment uses `setObject:atIndexedSubscript:` or `setObject:forKeyedSubscript:`. In a custom class, those setters define the operation. `NSMutableDictionary` uses nil to remove a key, A read from `NSArray` requires an index below `count`. The current `NSMutableArray` setter accepts `count` to append, while a larger index raises `NSRangeException`. Use each class's accessor contract for bounds and nil behavior. Objective-C++ can classify a C++ index by an appropriate single conversion to an integral or Objective-C object-pointer type. Give distinct index wrappers explicit conversions if the chosen interpretation should be visible at the call site. An object subscript is a message-backed lvalue with no address or bindable C++ reference. Compound assignment cannot fuse the getter and setter into an atomic update. [Clang object subscripting](https://clang.llvm.org/docs/ObjectiveCLiterals.html#object-subscripting), [NSMutableDictionary keyed setter](https://developer.apple.com/documentation/foundation/nsmutabledictionary/setobject(_:forkeyedsubscript:)), [NSMutableArray indexed setter](https://developer.apple.com/documentation/foundation/nsmutablearray/setobject%3Aatindexedsubscript%3A).

Dot syntax similarly names an accessor send. `receiver.state = next` invokes a setter, which can implement copying, notification, or synchronization. Direct ivar access bypasses those operations. A nominal type with both subscript kinds and independent accessor dispatch can offer ergonomic reads while restricting updates to a named operation that preserves the relationship between views. [Apple declared properties](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ObjectiveC/Chapters/ocProperties.html).

## Compositional plans and typed block consumers

### Field witnesses and multiple interpretations

A filter over physical measurements has two consumers. A storage adapter needs the columns to load, and an evaluator needs the rule that reads their values. A field witness pairs the logical projection with its physical dependency, so a threshold can derive both interpretations. The compiled filter below stores the product of those interpretations. Composition accumulates dependencies and builds a short-circuit predicate in one operation.

```objectivec
#import <Foundation/Foundation.h>

typedef NS_OPTIONS(uint8_t, FrameColumns) {
    FrameColumnRMS = 1 << 0,
    FrameColumnPeak = 1 << 1,
    FrameColumnClipped = 1 << 2,
};

typedef struct {
    double rms;
    double peak;
    BOOL clipped;
} SignalFrame;

typedef BOOL (^FramePredicate)(SignalFrame);

typedef struct {
    FrameColumns columns;
    double (^read)(SignalFrame);
} FrameField;

typedef struct {
    FrameColumns columns;
    FramePredicate accepts;
} FrameFilter;

static FrameFilter atLeast(FrameField field, double threshold) {
    return (FrameFilter){
        .columns = field.columns,
        .accepts = ^BOOL(SignalFrame frame) { return field.read(frame) >= threshold; },
    };
}

static FrameFilter allOf(FrameFilter left, FrameFilter right) {
    return (FrameFilter){
        .columns = left.columns | right.columns,
        .accepts = ^BOOL(SignalFrame frame) {
            return left.accepts(frame) && right.accepts(frame);
        },
    };
}

static FrameFilter eitherOf(FrameFilter left, FrameFilter right) {
    return (FrameFilter){
        .columns = left.columns | right.columns,
        .accepts = ^BOOL(SignalFrame frame) {
            return left.accepts(frame) || right.accepts(frame);
        },
    };
}

static FrameFilter monitoringFilter(double peakLimit, double rmsLimit) {
    const FrameField peak = {FrameColumnPeak, ^double(SignalFrame frame) { return frame.peak; }};
    const FrameField rms = {FrameColumnRMS, ^double(SignalFrame frame) { return frame.rms; }};
    const FrameFilter unclipped = {
        FrameColumnClipped, ^BOOL(SignalFrame frame) { return !frame.clipped; },
    };
    return allOf(unclipped, eitherOf(atLeast(peak, peakLimit), atLeast(rms, rmsLimit)));
}
```

The reader plans for all three columns. Evaluation reads neither amplitude for a clipped frame, and skips RMS when peak suffices. Union describes a conservative dependency before evaluation. The predicate's short-circuit behavior describes an individual row. Construction derives both from the same witnesses. Keep field construction internal to prevent attaching a projection to an unrelated column. Define comparison semantics for NaN at the threshold operation, since `>=` rejects a NaN input and an added negation could accept it.

Block-backed compounds suit in-process execution and derivative metadata. Captures hide the shape of the originating expression. If the plan must be serialized, normalized, compared structurally, or lowered to another execution engine, keep a closed sum of leaf and combination records. Give a range leaf a field identity and bounds, and give a binary node its operands. Interpret that tree into the product above. Now the plan can retain information such as interval inclusion, operand order, and a two-valued or three-valued comparison policy that recovering from an opaque block would lose. If rewrites reorder operands, they require a pure, total predicate and a compatible comparison policy. Typed records and blocks compose as values here, and ARC manages block fields as nontrivial aggregate members. [Clang block variables](https://clang.llvm.org/docs/BlockLanguageSpec.html#variables-and-blocks), [Clang ARC aggregate semantics](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#ownership-qualified-fields-of-structs-and-unions).

### Push composition and termination

A producer can transfer typed values and distinguish exhausting input, a consumer-requested stop, and a malformed element. A filter wraps the consumer once and permits the producer to preserve its own termination and traversal rules. The adapter below consumes an ordered array of immutable data objects. The decoder must populate the requested columns before reporting success. Both the selection rule and the consumer supply their column requirements, so storage can skip independent fields that neither will read.

```objectivec
typedef NS_CLOSED_ENUM(uint8_t, FrameFlow) {
    FrameContinue,
    FrameStop,
};

typedef NS_CLOSED_ENUM(uint8_t, FrameEnd) {
    FrameExhausted,
    FrameStopped,
    FrameMalformed,
};

typedef FrameFlow (^FrameSink)(SignalFrame);
typedef FrameEnd (^FrameSource)(NS_NOESCAPE FrameSink sink);
typedef BOOL (^FrameDecode)(NSData *, FrameColumns, SignalFrame *);

typedef struct {
    FrameColumns columns;
    FrameSink consume;
} FrameConsumer;

static FrameSource decodedFrames(NSArray<NSData *> *input, FrameColumns columns,
                                 FrameDecode decode) {
    NSArray<NSData *> *snapshot = [input copy];
    return ^FrameEnd(NS_NOESCAPE FrameSink sink) {
        __block FrameEnd end = FrameExhausted;
        [snapshot enumerateObjectsUsingBlock:^(NSData *bytes, __unused NSUInteger index, BOOL *stop) {
            SignalFrame frame = {0};
            end = !decode(bytes, columns, &frame) ? FrameMalformed
                : sink(frame) == FrameStop ? FrameStopped : FrameExhausted;
            if (end != FrameExhausted) {
                *stop = YES;
            }
        }];
        return end;
    };
}

static FrameSource selectedFrames(FrameSource source, FramePredicate accepts) {
    return ^FrameEnd(NS_NOESCAPE FrameSink sink) {
        return source(^FrameFlow(SignalFrame frame) {
            return accepts(frame) ? sink(frame) : FrameContinue;
        });
    };
}

static FrameEnd deliverFrames(NSArray<NSData *> *input, FrameDecode decode,
                              FrameFilter filter, FrameConsumer consumer) {
    return selectedFrames(decodedFrames(input, filter.columns | consumer.columns, decode),
                          filter.accepts)(consumer.consume);
}
```

The predicate sees each successfully decoded frame once, and only accepted frames reach the consumer. A stop ends both decoding and predicate evaluation. The consumer may read only its declared columns. A malformed frame remains distinct from an ordinary filtered value. A bounded adapter of its own needs to translate the stop it induced into its advertised completion result, while preserving a stop initiated by the downstream sink. The array's membership is snapshotted and its elements must remain immutable. Returning the producer makes it an owned escaping block. The per-invocation consumer remains nonescaping, and Foundation's `BOOL *stop` belongs to the current callback. Switching to concurrent enumeration changes callback overlap and permits already scheduled work to race with a stop. [Clang noescape attribute](https://clang.llvm.org/docs/AttributeReference.html#noescape), [NSArray enumeration](https://developer.apple.com/documentation/foundation/nsarray/enumerateobjects(_:)), [NSArray enumeration options](https://developer.apple.com/documentation/foundation/nsarray/enumerateobjects(options:using:)).

A pull interface exposes different powers. `NSFastEnumeration` offers repeated batches through `countByEnumeratingWithState:objects:count:`. Its state identifies an item buffer and a mutation marker, whose storage must stay valid while iteration uses it. A collection can return its own array or fill the supplied storage. ARC uses unsafe-unretained elements for fast-enumeration storage and preserves the enumerated collection for the loop. The mutation marker detects a violated traversal contract and provides no synchronization. It also cannot detect arbitrary semantic mutations of elements. Choose ordered block enumeration when reducers need positions or explicit stop reasons, and fast enumeration when client-controlled interruption with the collection's object iteration suffices. [Apple fast enumeration](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ObjectiveC/Chapters/ocFastEnumeration.html), [Clang ARC fast enumeration](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#fast-enumeration-iteration-variables).

## ARC ownership, borrowing, and storage

ARC manages retainable object pointer types and block pointers. A slot's qualifier governs its storage and access, while a function or method's ownership convention governs transfer. `__strong` owns its referent, `__weak` is zeroing and loads a temporarily retained value, and `__unsafe_unretained` leaves lifetime to the caller without zeroing. `__autoreleasing` is used for autoreleasing storage, including conventional out-parameters. A property can add accessor behavior such as copying an assigned object. An atomic accessor can coordinate an individual read or write while the referent and any multi-property invariant need their own synchronization. [Clang ARC ownership qualification and semantics](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#ownership-qualification), [Apple declared properties](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ObjectiveC/Chapters/ocProperties.html).

Method families derive from the first selector piece and its camel-case boundary as well as the signature. `newSeries` belongs to the `new` family, while `newspaper` does not. The `alloc`, `new`, `copy`, and `mutableCopy` families return at +1. A conventional object result returns at +0. An `init` method consumes its owned receiver and returns an owned object that can differ from the original or be nil. `objc_method_family(none)`, `ns_returns_retained`, `ns_returns_not_retained`, and `ns_consumed` express specific exceptions or transfers. The caller and callee must agree even when the method is dynamically dispatched. Changing a selector or dropping attributes from an imported declaration can change generated ownership operations with no change to the pointer representation. [Clang method families](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#method-families), [Clang ownership conventions](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#retainable-object-pointers-as-operands-and-arguments).

Pass-by-writeback permits `&error` from a qualifying local `NSError *__strong` variable at a call expecting an autoreleasing out-parameter. Clang uses temporary autoreleasing storage and copies the result back. `NSError * _Nullable __autoreleasing * _Nullable` describes the object, the slot's ownership, and the possibility that the caller supplies no slot. Changing an ordinary error parameter into a callback-owned output slot also changes its lifetime and requires a different API. Read the Cocoa method's result sentinel before reading the error. The error slot may contain an earlier value on success. [Clang pass-by-writeback](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#passing-to-an-out-parameter-by-writeback), [Apple error handling](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ErrorHandlingCocoa/CreateCustomizeNSError/CreateCustomizeNSError.html).

### Toll-free representations and explicit transfers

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

The Core Foundation Create and Copy conventions confer ownership even when the implementation reuses an immutable value. `CFBridgingRelease` is the transfer into ARC. `__bridge_retained` exports a +1 obligation to a caller outside ARC, and `__bridge` reinterprets a compatible pointer without transferring ownership. Core Foundation Get results are generally borrowed from the supplier. A documented toll-free pair supplies representation compatibility independently of the ownership cast. A retained `void *` callback context needs a matching release in the foreign registration's dispose operation, after its protocol guarantees that callbacks have stopped using the context. An unregister operation that only requests cancellation does not establish that point. [Clang bridge casts and audited C interfaces](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#bridged-casts), [Core Foundation ownership](https://developer.apple.com/library/archive/documentation/CoreFoundation/Conceptual/CFMemoryMgmt/Concepts/Ownership.html), [Apple toll-free bridging](https://developer.apple.com/library/archive/documentation/General/Conceptual/CocoaEncyclopedia/Toll-FreeBridgin/Toll-FreeBridgin.html).

### Interior pointers and native aggregate lifetimes

ARC can end an automatic strong local's imprecise lifetime after its last use. `objc_precise_lifetime` keeps the variable's ownership through the defining scope. `NS_RETURNS_INNER_POINTER` describes an accessor whose nonretainable result points into the receiver. Clang extends the receiver's lifetime to at least the earlier of the final derived-pointer use in the calling function and the innermost autorelease pool's end. The rule excludes uses after the calling function returns and treats a receiver loaded directly from a precise strong local separately. It never makes mutable storage stable across mutations. Use an owner and explicit borrow scope for an escaping slice. When queuing native work, capture immutable `NSData` and obtain its `bytes` on the worker, or transfer a native buffer owner. A no-copy initializer transfers or shares the allocation through the documented deallocator, which can execute wherever the object's last release occurs unless the API specifies stronger affinity. [Clang precise lifetime and interior pointers](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#interior-pointers), [NSData no-copy initialization](https://developer.apple.com/documentation/foundation/nsdata/init(bytesnocopy:length:deallocator:)).

An ARC-qualified aggregate can carry owning or weak slots without a wrapper object. In Objective-C, Clang classifies operations on C records with such fields as nontrivial. An owning member can make corresponding C union operations illegal. In Objective-C++ the fields participate like C++ members with nontrivial construction, copying, moving, and destruction. For example, `std::vector<id>` uses the template inference rule that supplies `__strong`. The result is a vector of owning entries. `memcpy` over live owning slots can duplicate ownership records without retaining the objects. Moving weak slots as bytes also breaks address-based weak registration. ARC and non-ARC code that share an aggregate declaration must satisfy the specification's compatibility and transfer rules across the call boundary. [Clang aggregate operations and compatibility](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#ownership-qualified-fields-of-structs-and-unions), [Clang template argument inference](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#template-arguments).

`@autoreleasepool` bounds autoreleased objects on the executing thread. A strong reference can cross that boundary, and dispatch queue autorelease frequency can bound temporary work per item when configured. Ordinary ARC cleanup for strong locals during exception unwinding defaults off in Objective-C and on in Objective-C++. `-fobjc-arc-exceptions` and its negative form set that behavior explicitly. Weak cleanup follows its separate rules. [Clang autorelease pools and exceptions](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#exceptions), [Dispatch autorelease frequency](https://developer.apple.com/documentation/dispatch/dispatchqueue/autoreleasefrequency).

## Blocks, asynchronous delivery, and cancellation

A block pointer combines an invocation signature with a compiler-managed environment. Depending on use, the representation can have global, stack, or heap storage. Copy and dispose helpers implement the captured fields' ownership and destruction. A block captures an automatic value at construction. `__block` gives nested closures a shared by-reference cell that can migrate to the heap through its forwarding pointer. The cell's ownership qualifier still governs its referent. A block that reads an instance ivar implicitly captures `self`. A copied block property documents an escaping owner, and `NS_NOESCAPE` declares the opposite contract at an individual parameter. Neither form makes the captured state immutable or synchronizes invocation. [Clang blocks specification](https://clang.llvm.org/docs/BlockLanguageSpec.html), [Apple Blocks ABI](https://clang.llvm.org/docs/Block-ABI-Apple.html), [Clang ARC blocks](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#blocks).

An enqueued block can hold an object until its last invocation and release without forming a cycle. A stored handler that owns its own retaining object creates a cycle unless the terminal operation removes an edge. Weak capture suits a result that can be dropped when the target disappears. When delivery is mandatory, retain the handler or a separate operation owner until a chosen terminal event breaks the ownership graph. Notification center block observers similarly need an explicit token owner and removal. [Foundation block observer contract](https://developer.apple.com/documentation/foundation/notificationcenter/addobserver(forname:object:queue:using:)), [Clang ARC blocks](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#blocks).

The relay below gives one private serial queue authority to claim its handler. Both completion and cancellation submit to that queue. The first serialized action claims or clears the handler. Once claimed, its main-queue delivery proceeds even when cancellation arrives before the callback runs.

```objectivec
#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^ReadingHandler)(NSData *);

@interface ReadingDelivery : NSObject
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
- (instancetype)initWithHandler:(ReadingHandler)handler NS_DESIGNATED_INITIALIZER;
- (void)complete:(NSData *)data;
- (void)cancel;
@end

@implementation ReadingDelivery {
    dispatch_queue_t _state;
    ReadingHandler _Nullable _handler;
}

- (instancetype)initWithHandler:(ReadingHandler)handler {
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
        ReadingHandler _Nullable handler = self->_handler;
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

NS_ASSUME_NONNULL_END
```

Copying data precedes state-queue submission, so a mutable input must stay stable during that copy. Two overlapping calls are ordered by submission even if the copying caller entered first. Clearing the handler before scheduling delivery allows a reentrant recipient to complete or cancel without causing a second delivery. The state-queue block captures the relay. The main-queue block captures only the handler and snapshot. A handler that captures its relay can keep both alive while waiting for a terminal action. The published semantics are at-most-once, with silence on cancellation. An exactly-once variant has an explicit cancelled outcome and enqueues it after winning the same claim. [Apple dispatch queue guide](https://developer.apple.com/library/archive/documentation/General/Conceptual/ConcurrencyProgrammingGuide/OperationQueues/OperationQueues.html).

A target queue can serialize work submitted through multiple child queues into a common execution domain. Synchronous redispatch into the same serial domain can deadlock even when the immediate queue names differ. Barriers provide an exclusive phase on a suitable private concurrent queue for work submitted through it. Independently accessing the state bypasses that ordering. A dispatch source can coalesce events. Its cancellation suppresses new handler invocations, while its cancellation handler runs after in-progress work and release of the underlying handle by the system. A tracked descriptor can be closed there without racing its event handler and descriptor reuse. [Concurrent Programming with GCD](https://developer.apple.com/videos/play/wwdc2016/720/), [Dispatch source cancellation handler](https://developer.apple.com/documentation/dispatch/dispatch_source_set_cancel_handler_f).

An Objective-C++ block can capture a C++ value and emit constructor and destructor helpers. Ordinary by-value capture needs a copyable value and cannot directly hold a move-only object. A copyable shared owner can refer to movable native state, while a dedicated operation object can hold exclusive state under its own protocol. Objective-C++ permits a compatible C++ lambda to convert implicitly to a block pointer. The compiler wraps a copy of the closure in a block, so move-only captures remain a barrier. Immediate conversion can avoid heap copying when the resulting block has literal lifetime. A C function pointer with context and a `std::move_only_function` still require a representation-specific adapter with the correct registration lifetime. [Clang block captures](https://clang.llvm.org/docs/BlockLanguageSpec.html#variables-and-blocks), [Blocks copy and dispose helpers](https://clang.llvm.org/docs/Block-ABI-Apple.html), [Clang lambda and block interoperability](https://clang.llvm.org/docs/LanguageExtensions.html#interoperability-with-c-11-lambdas).

## Objective-C++ byte ranges and numeric outcomes

A public Objective-C interface can describe a native result without exporting C++ layout, exceptions, or allocator choice. A PCM analyzer has independent distinctions for valid empty input, rejected byte framing, and a defined estimate. Mean is absent for zero samples. Sample variance is absent for fewer than two samples. Both can be present with a value of zero.

```objectivec
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSErrorDomain const WaveStatisticsErrorDomain;
typedef NS_ERROR_ENUM(WaveStatisticsErrorDomain, WaveStatisticsError) {
    WaveStatisticsErrorIncompleteFrame = 1,
};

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

The implementation belongs in a `.mm` translation unit with the interface visible and C++23 library support. A byte span leaves storage, provenance, and extent at the boundary. Explicit little-endian assembly avoids typed loads that assume alignment, aliasing permission, or host endianness. Welford-style moments retain enough information to combine independently summarized sample partitions.

```objectivecpp
#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <span>

NSErrorDomain const WaveStatisticsErrorDomain = @"WaveStatisticsErrorDomain";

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
        left.m2 + right.m2 + delta * delta * static_cast<double>(left.count) * fraction,
    };
}

constexpr auto sampleAt(std::span<const std::byte> bytes, std::size_t index) noexcept -> double {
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
              return Moments{1, sampleAt(bytes, index), 0};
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
                          mean:(NSNumber * _Nullable)mean
                      variance:(NSNumber * _Nullable)variance {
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
            *error = [NSError errorWithDomain:WaveStatisticsErrorDomain
                                          code:WaveStatisticsErrorIncompleteFrame
                                      userInfo:@{NSLocalizedDescriptionKey : @"Incomplete 16-bit PCM frame"}];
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

The bytes `FE FF 00 00 02 00` represent samples `[-2, 0, 2]`. The first merge yields `{2, -1, 2}`. Merging the last sample gives `{3, 0, 8}` in exact arithmetic, with sample variance 4. Floating-point execution can leave a mean near zero because the last partition has weight one third. The fold's empty moment supplies its identity, and the facade boxes statistics once after native evaluation. A trailing byte yields a typed refusal before traversal. The total count fits when combining disjoint subsets of a single span. An independently reusable cross-buffer merge needs an explicit total-count bound. Fixed partition boundaries and reduction order preserve reproducibility when floating-point merges are parallelized. [C++ integral conversions](https://eel.is/c++draft/conv.integral), [C++ fold semantics](https://eel.is/c++draft/alg.fold), [Clang ARC precise lifetime](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#precise-lifetime-semantics).

For segmented storage, Foundation byte-range enumeration or a dispatch data region iterator can avoid flattening a buffer. An individual region can end between the two bytes of a sample. A sequential segmented interpreter carries one pending low byte across the next boundary and reports an incomplete frame only at end of input. A partitionable interpreter instead aligns splits to frame boundaries or includes boundary fragments in its summaries. Applying the contiguous fold independently to arbitrary regions loses that state and rejects some valid inputs. [NSData byte-range enumeration](https://developer.apple.com/documentation/foundation/nsdata/enumeratebytes(_:)?language=objc), [dispatch_data_apply](https://developer.apple.com/documentation/dispatch/dispatch_data_apply).

The Objective-C result sentinel communicates expected decode failure. C++ `noexcept` terminates on a C++ exception that escapes, so an exported function with fallible native callees needs explicit exception translation within its boundary. Objective-C `NSException` has `@try` and `@catch` semantics and commonly denotes a separate programmer error. In a mixed call, specify which exceptions may propagate across each language and linkage boundary. For independently built C clients, an opaque handle with C linkage, documented borrow extents, and paired create and destroy functions hides native state. Linkage alone supplies no portable layout, unwind, ownership, or cross-module allocation contract. [Apple error handling](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ErrorHandlingCocoa/ErrorHandling/ErrorHandling.html), [Clang ARC exception behavior](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#exceptions), [C++ language linkage](https://eel.is/c++draft/dcl.link).

## Compiler, SDK, and deployment support

The published Apple release on 19 December 2026 is Xcode 27.3 build 27C47 with the 27.3 platform SDKs. Apple's 27.4 platform betas were announced on 15 December. Use the 27.4 platform betas as runtime targets and the released Xcode SDKs as the source of declarations. Xcode 27's release notes separately document Apple Clang API Notes support for annotating C++ operators declared in classes. Upstream LLVM 23.1.8 is the latest published LLVM release at this date, and Clang 24 is represented by in-progress notes. Apple Clang and upstream Clang follow separate feature histories. [Xcode 27.3 release](https://developer.apple.com/news/releases/release-20261214h), [Xcode 27.3 SDK list](https://developer.apple.com/documentation/xcode-release-notes/xcode-27_3-release-notes), [Apple 27.4 platform betas](https://developer.apple.com/news/get-ready-with-latest-beta-27-4/), [Apple Clang release notes](https://developer.apple.com/documentation/xcode-release-notes/xcode-27-release-notes), [LLVM 23.1.8 release](https://github.com/llvm/llvm-project/releases/tag/llvmorg-23.1.8), [Clang 24 development notes](https://clang.llvm.org/docs/ReleaseNotes.html).

Upstream Clang 23 documents compile-time emission of eligible Foundation number, array, and dictionary literals on runtimes with the corresponding constant classes. A collection with a computed member can still need a runtime factory. A C static initializer needs an expression accepted as constant by that language mode and target. Objective-C++ can accept an initializer using dynamic initialization, so successful compilation there alone establishes neither constant emission nor source compatibility with `.m`. `-fno-objc-constant-literals` disables the feature, and `-fno-constant-nsnumber-literals`, `-fno-constant-nsarray-literals`, and `-fno-constant-nsdictionary-literals` permit separate control. The feature probe is `__has_feature(objc_constant_literals)`. Literal identity remains an implementation choice. [Clang 23 Objective-C changes](https://releases.llvm.org/23.1.0/tools/clang/docs/ReleaseNotes.html#objective-c-language-changes), [Clang target runtime support](https://github.com/llvm/llvm-project/blob/llvmorg-23.1.8/clang/include/clang/Basic/ObjCRuntime.h), [Clang literal caveats](https://clang.llvm.org/docs/ObjectiveCLiterals.html#caveats), [Clang literal feature probes](https://clang.llvm.org/docs/LanguageExtensions.html#object-literals-and-subscripting).

Clang 23 also corrected `__has_feature(modules)`, which now indicates the module-map semantics activated with `-fmodules`. Selecting `-std=c++20` or newer in a `.mm` file supplies a C++ language mode. It no longer makes that probe true by itself. `@import Foundation` uses a Clang module map, and C++ named module import follows different rules. A Clang module carries declarations, attributes, and importer metadata. API Notes can attach metadata without editing the headers. `NS_SWIFT_ASYNC` can identify a completion block for an async import, `NS_SWIFT_SENDABLE` describes imported sendability, and `NS_SWIFT_SENDING` marks transfer in the Swift type system. The Objective-C implementation still defines which queue runs a callback and which storage it retains. A completion imported as an async method requires exactly one completion on each terminal path covered by its contract. [Clang 23 module probe change](https://releases.llvm.org/23.1.0/tools/clang/docs/ReleaseNotes.html#potentially-breaking-changes), [Clang modules](https://clang.llvm.org/docs/Modules.html), [Clang API Notes](https://clang.llvm.org/docs/APINotes.html), [Clang Swift interoperability attributes](https://clang.llvm.org/docs/AttributeReference.html#swift-attributes), [Swift async import proposal](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0297-concurrency-objc.md).

| Control | Selection and consequence |
|---|---|
| `-fobjc-arc`, `-fobjc-weak`, `-fblocks` | Select language features whose operation also needs appropriate target runtime entry points. `__has_feature(objc_arc)`, `__has_feature(objc_arc_weak)`, and `__has_feature(blocks)` describe the active compilation |
| `-fobjc-runtime=` | Selects a runtime family and version. Foundation, Core Foundation, and libdispatch are separate dependencies |
| `-fobjc-msgsend-selector-stubs`, `-fobjc-msgsend-class-selector-stubs` | Change eligible Darwin message call lowering. Upstream driver defaults depend on target architecture and linker support. The resulting stubs still perform dynamic dispatch |
| `-fobjc-direct-precondition-thunk` | Opt-in upstream NeXT-family lowering for direct calls that can require nil and class-initialization preconditions. The thunk changes where those preconditions execute |
| `-std=c++2d` or `-std=gnu++2d` | Upstream Clang 23 experimental C++ draft modes usable in the Objective-C++ frontend. A mode flag supplies neither missing compiler features nor a newer standard library |
| `-fbounds-safety` | Published Apple Clang C extension. `__counted_by` measures elements and `__sized_by` measures bytes. Use the language-mode and target support of the actual compiler |
| `-fexperimental-bounds-safety` | Upstream experimental frontend flag. Mainline field annotations cover a smaller domain than the full external and wide-pointer model |

`__has_attribute` probes attribute syntax and `__has_feature` probes compiler features. An SDK availability declaration expresses introduction and deprecation per platform, while the deployment target influences weak linking, warnings, and runtime selection. `if (@available(macOS 27.0, iOS 27.0, *))` or the C-family `__builtin_available` permits use of a declared API on supported running systems. The compiler still needs a declaration in its SDK or another imported header. A weakly linked function can still be absent on an older deployment and must follow its documented call guard. For native standard-library features, use the applicable feature-test macro and the actual library's deployment requirements separately from the frontend's dialect. [Clang feature probes](https://clang.llvm.org/docs/LanguageExtensions.html#feature-checking-macros), [Clang availability attributes](https://clang.llvm.org/docs/AttributeReference.html#availability), [Apple symbol availability](https://developer.apple.com/documentation/swift/marking-api-availability-in-objective-c), [Clang flag reference](https://clang.llvm.org/docs/ClangCommandLineReference.html), [Darwin driver selector-stub defaults](https://clang.llvm.org/doxygen/Darwin_8cpp_source.html), [Apple C bounds checking](https://developer.apple.com/documentation/xcode/enabling-enhanced-security-for-your-app), [Upstream bounds-safety status](https://clang.llvm.org/docs/BoundsSafety/index.html#upstream-status).

Clang 24 development also changes tool traversal of Objective-C exception handlers. A `RecursiveASTVisitor` now visits the exception parameter declaration inside an `@catch`. Analyses backed by the visitor can begin to report declaration-level findings on unchanged source. This is an AST traversal fix in development and leaves runtime exception handling unchanged. [Clang 24 Objective-C tooling notes](https://clang.llvm.org/docs/ReleaseNotes.html#objective-c-specific-potentially-breaking-changes).
