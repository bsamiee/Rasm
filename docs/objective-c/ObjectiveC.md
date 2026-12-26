# [OBJECTIVE_C]

## [01]-[CLASS_CLUSTERS]

Join the samples `[2, 5]` to a million zeros and take four samples starting at index 1. Summing the result `[5, 0, 0, 0]` needs one packed sample and the length of the silence. Indexing alone would make a sum over the whole recording visit a million identical zeros.

In `.m`, give each representation in a [class cluster](https://developer.apple.com/library/archive/documentation/General/Conceptual/CocoaEncyclopedia/ClassClusters/ClassClusters.html) one operation that answers both requests. Ask for the first run of equal samples in a range. Indexing asks for a range of length one. A fold asks for the entire unconsumed suffix.

```objectivec
#import <Foundation/Foundation.h>
#include <stdint.h>
#include <string.h>

NS_ASSUME_NONNULL_BEGIN

@protocol PCMSamples <NSObject>
@property (nonatomic, readonly) NSUInteger count;
- (nullable NSNumber*)objectAtIndexedSubscript:(NSUInteger)index;
- (NSInteger)foldFrom:(NSInteger)seed step:(NSInteger (NS_NOESCAPE ^)(NSInteger, int16_t, NSUInteger))step;
- (NSInteger)sum;
@end

@interface PCMSeries : NSObject <PCMSamples, NSCopying>
@property (nonatomic, readonly) NSUInteger count;
+ (nullable PCMSeries*)seriesWithSamples:(const int16_t* _Nullable NS_NOESCAPE)samples count:(NSUInteger)count;
- (nullable PCMSeries*)appending:(nullable PCMSeries*)tail;
- (nullable PCMSeries*)slice:(NSRange)range;
- (nullable PCMSeries*)objectForKeyedSubscript:(nullable NSValue*)key;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end

NS_ASSUME_NONNULL_END
```

Passing `NULL` asks for silence of the given length. A supplied buffer holds `count` native `int16_t` values and stays stable through the copy. A missing tail or key fails the operation. An empty series is a valid tail.

[`NS_NOESCAPE`](https://clang.llvm.org/docs/AttributeReference.html#noescape) limits the borrow to the call. Extent is a separate promise. On a C parameter with the same contract, [`__counted_by_or_null(count)`](https://github.com/swiftlang/llvm-project/blob/a100509213461dd73038c4a6ed4af40de1fb1466/clang/lib/Headers/ptrcheck.h#L44-L68) from `<ptrcheck.h>` admits a null pointer even for a positive count. `__counted_by(count)` would rule out silence. `__sized_by` measures bytes.

`PCMSamples` requires a getter for `count`. Declaring the property again on `PCMSeries` lets Clang synthesize the getter and its `_count` ivar. A [protocol declaration alone](https://clang.llvm.org/docs/DiagnosticsReference.html#wobjc-protocol-property-synthesis) supplies neither.

Bound the count once so every prefix sum fits in `NSInteger`. Each sample has magnitude at most `−INT16_MIN`. The same bound leaves room for the packed byte length. Even silence needs the bound. An oversized silent receiver would make `capacity - _count` wrap in `appending:`.

```objectivec
static const NSUInteger capacity = NSIntegerMax / -(NSInteger)INT16_MIN;

struct Run {
    int16_t sample;
    NSUInteger length;
};

@interface PCMSeries ()
- (instancetype)initWithCount:(NSUInteger)count NS_DESIGNATED_INITIALIZER;
@end

@interface PCMSeries (Runs)
- (struct Run)firstRunInRange:(NSRange)range;
@end

@interface PCMZeroRun : PCMSeries
@end

@interface PCMPacked : PCMSeries
- (instancetype)initWithSamples:(const int16_t* NS_NOESCAPE)samples count:(NSUInteger)count NS_DESIGNATED_INITIALIZER;
- (instancetype)initWithCount:(NSUInteger)count NS_UNAVAILABLE;
@end

@interface PCMSlice : PCMSeries
- (instancetype)initWithSeries:(PCMSeries*)series range:(NSRange)range NS_DESIGNATED_INITIALIZER;
- (instancetype)initWithCount:(NSUInteger)count NS_UNAVAILABLE;
@end

@interface PCMJoin : PCMSeries
- (instancetype)initWithLeft:(PCMSeries*)left right:(PCMSeries*)right NS_DESIGNATED_INITIALIZER;
- (instancetype)initWithCount:(NSUInteger)count NS_UNAVAILABLE;
@end
```

`firstRunInRange:` takes a nonempty interval inside the receiver. It returns the value at its start and a positive number of consecutive copies within that interval. A run need not be maximal. A private category declares the primitive for sends through `PCMSeries*`. Each concrete class implements it.

A count fully describes silence. Allowing `[[PCMPacked alloc] initWithCount:1]` would leave `_data` nil. The first read would send `getBytes:range:` to nil and use an uninitialized sample. `PCMPacked` makes that initializer unavailable to callers. Its own initializer calls `[super initWithCount:count]` and copies the samples.

```objectivec
@implementation PCMSeries

+ (PCMSeries*)seriesWithSamples:(const int16_t* NS_NOESCAPE)samples count:(NSUInteger)count {
    if (count > capacity) {
        return nil;
    }
    return samples ? [[PCMPacked alloc] initWithSamples:samples count:count]
                   : [[PCMZeroRun alloc] initWithCount:count];
}

- (instancetype)initWithCount:(NSUInteger)count {
    self = [super init];
    if (self) {
        _count = count;
    }
    return self;
}

+ (BOOL)accessInstanceVariablesDirectly { return NO; }

- (id)copyWithZone:(NSZone*)zone { return self; }

- (PCMSeries*)appending:(PCMSeries*)tail {
    return tail && tail.count <= capacity - _count ? [[PCMJoin alloc] initWithLeft:self right:tail] : nil;
}

- (PCMSeries*)slice:(NSRange)range {
    return range.location <= _count && range.length <= _count - range.location
        ? [[PCMSlice alloc] initWithSeries:self range:range] : nil;
}

- (PCMSeries*)objectForKeyedSubscript:(NSValue*)key {
    return key && strcmp(key.objCType, @encode(NSRange)) == 0 ? [self slice:key.rangeValue] : nil;
}

- (NSNumber*)objectAtIndexedSubscript:(NSUInteger)index {
    return index < _count ? @([self firstRunInRange:NSMakeRange(index, 1)].sample) : nil;
}

- (NSInteger)foldFrom:(NSInteger)seed step:(NSInteger (NS_NOESCAPE ^)(NSInteger, int16_t, NSUInteger))step {
    for (NSUInteger i = 0; i < _count;) {
        const struct Run run = [self firstRunInRange:NSMakeRange(i, _count - i)];
        seed = step(seed, run.sample, run.length);
        i += run.length;
    }
    return seed;
}

- (NSInteger)sum {
    return [self foldFrom:0 step:^NSInteger(NSInteger total, int16_t sample, NSUInteger length) {
        return total + sample * (NSInteger)length;
    }];
}

- (BOOL)isEqual:(id)object {
    if (object == self) {
        return YES;
    }
    PCMSeries* other = object;
    if (![other isKindOfClass:PCMSeries.class] || other.count != _count) {
        return NO;
    }
    for (NSUInteger i = 0; i < _count;) {
        const NSRange remaining = NSMakeRange(i, _count - i);
        const struct Run a = [self firstRunInRange:remaining];
        const struct Run b = [other firstRunInRange:remaining];
        if (a.sample != b.sample) {
            return NO;
        }
        i += MIN(a.length, b.length);
    }
    return YES;
}

- (NSUInteger)hash { return _count ^ (NSUInteger)self.sum; }

@end
```

For four samples, `{4, 0}` is a valid empty slice. Index 4 and the slice `{4, 1}` are out of bounds. Even `{3, NSUIntegerMax}` would pass a test of `NSMaxRange(range) <= 4` because unsigned addition wraps the endpoint to 2. Check the start first, then compare the length with the space left.

The fold borrows its step for the call. An empty series returns the seed without requesting a run. Casting the run length before multiplying keeps a negative sample in signed arithmetic. The count bound proves that `sum` fits starting at zero. A different seed or step needs its own bound.

### [01.1]-[RUN_BOUNDARIES]

Silence answers for the whole request. Packed storage can answer one sample at a time. `getBytes:range:` copies into an aligned local without assuming that the source address permits a typed load.

```objectivec
@implementation PCMZeroRun

- (struct Run)firstRunInRange:(NSRange)range {
    return (struct Run){0, range.length};
}

@end

@implementation PCMPacked {
    NSData* _data;
}

- (instancetype)initWithSamples:(const int16_t* NS_NOESCAPE)samples count:(NSUInteger)count {
    self = [super initWithCount:count];
    if (self) {
        _data = [NSData dataWithBytes:samples length:count * sizeof(*samples)];
    }
    return self;
}

- (struct Run)firstRunInRange:(NSRange)range {
    int16_t sample;
    [_data getBytes:&sample range:NSMakeRange(range.location * sizeof(sample), sizeof(sample))];
    return (struct Run){sample, 1};
}

@end

@implementation PCMSlice {
    PCMSeries* _series;
    NSUInteger _start;
}

- (instancetype)initWithSeries:(PCMSeries*)series range:(NSRange)range {
    self = [super initWithCount:range.length];
    if (self) {
        _series = series;
        _start = range.location;
    }
    return self;
}

- (struct Run)firstRunInRange:(NSRange)range {
    return [_series firstRunInRange:NSMakeRange(_start + range.location, range.length)];
}

@end

@implementation PCMJoin {
    PCMSeries* _left;
    PCMSeries* _right;
}

- (instancetype)initWithLeft:(PCMSeries*)left right:(PCMSeries*)right {
    self = [super initWithCount:left.count + right.count];
    if (self) {
        _left = left;
        _right = right;
    }
    return self;
}

- (struct Run)firstRunInRange:(NSRange)range {
    const NSUInteger cut = _left.count;
    return range.location < cut
        ? [_left firstRunInRange:NSMakeRange(range.location, MIN(range.length, cut - range.location))]
        : [_right firstRunInRange:NSMakeRange(range.location - cut, range.length)];
}

@end
```

The join clips a left request at the cut. A request starting exactly at the cut goes to offset zero on the right. Empty children contribute no run. Inside a method, use a range key to select a window across the cut.

```objectivec
const int16_t values[] = {2, 5};
PCMSeries* head = [PCMSeries seriesWithSamples:values count:sizeof(values) / sizeof(*values)];
PCMSeries* quiet = [PCMSeries seriesWithSamples:NULL count:1'000'000];
PCMSeries* joined = [head appending:quiet];
NSValue* key = [NSValue valueWithRange:NSMakeRange(1, 4)];
PCMSeries* window = joined[key];
```

| [INDEX] | [WINDOW] | [JOIN]   | [CHILD]          | [RUN]   | [TOTAL] |
| :-----: | :------- | :------- | :--------------- | :------ | :------ |
|  [01]   | `{0, 4}` | `{1, 4}` | Packed `{1, 1}`  | `5 × 1` | 5       |
|  [02]   | `{1, 3}` | `{2, 3}` | Silence `{0, 3}` | `0 × 3` | 5       |

`window[0]` is `@5`, `window[3]` is `@0` and `window[4]` is `nil`. Compare the window with packed `[5, 0, 1, −1]`. Both have count 4 and sum 5. At index 1 the window guarantees three zeros but the packed series guarantees only one. Advancing by three would skip both mismatches and report equality. Advancing by the shorter run finds the first mismatch at index 2.

Now pack `[5, 0, 0, 0]` with the factory. Calling `[window copy]` would return the slice itself. Averaging one value per step gives 2.5 for the two runs of the slice and 1.25 for the four packed samples. Weight each value by its run length as `sum` does. Divide once in floating point to get 1.25 for either representation and leave the mean absent for empty input.

```objectivec
NSNumber* mean = window.count ? @((double)[window sum] / window.count) : nil;
```

For a result independent of storage, splitting a run must preserve `step(s, x, m + n) = step(step(s, x, m), x, n)`. Adding `x × length` satisfies the equation. Side effects that expose how often the step ran can still reveal the representation.

[Equal objects must have equal hashes](https://developer.apple.com/documentation/objectivec/nsobjectprotocol/isequal(_:)). Both representations hash to `4 ^ 5`, or 1. The permutation `[0, 5, 0, 0]` collides but fails equality at index zero. For workloads with many permutations, the order-sensitive recurrence `h ↦ 3h + sample` in unsigned arithmetic, starting at zero, gives 135 and 45 respectively. Each run applies an affine map `h ↦ ah + b`. Combining the left map then the right gives `(a₂a₁, a₂b₁ + b₂)`. Repeated squaring computes the map for a million zeros in logarithmically many steps.

The four-sample slice keeps the join alive. Here a million zeros cost only a count. If the parent held a million packed samples, repacking a long-lived excerpt could free the large buffer. Collapse nested slices by adding their checked offsets. For frequent random access, balance joins and cache child counts to keep each descent logarithmic. For a full traversal, visit children in order with a shared accumulator to avoid descending from the root for every run.

## [02]-[MESSAGE_DISPATCH]

`id<PCMSamples> samples = window;` gives Clang the declaration of `sum`, including its `NSInteger` result. `[samples sum]` finds the implementation on `PCMSeries`. The sum invokes `foldFrom:step:`, whose `firstRunInRange:` sends reach the actual slice. The selector `@selector(sum)` names the operation. The visible declaration determines how to pass arguments, receive the result and balance ownership. The receiver determines which implementation runs.

Two unrelated classes can declare `sum` with results `NSInteger` and `double`. Sending to an unqualified `id` can leave Clang with conflicting declarations. Casting the result of the send is too late. The caller may already have read the wrong register. Give the receiver a type that states the contract before the send.

[Message lookup](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ObjCRuntimeGuide/Articles/ocrtHowMessagingWorks.html) starts at the receiver's class and can hit a cached inherited method. `[super initWithCount:range.length]` keeps the same receiver and starts lookup at the superclass of the class that defines the calling method. A send to `self` inside that initializer resumes ordinary dispatch. A class message takes a class object as receiver and searches its metaclass.

Calling `integerValue` on both `window[3]` and `window[4]` gives 0. Keep the `NSNumber*` until the caller has distinguished silence from an invalid index. A [message to `nil`](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ObjectiveC/Chapters/ocObjectsClasses.html) evaluates its arguments but never enters the method. Compare `samples[0]` and `[samples sum]` with a fold using seed 7 and the addition block from `sum`.

| [INDEX] | [RECEIVER] | [COUNT]   | [FIRST] | [SUM] | [FOLD] |
| :-----: | :--------- | :-------- | :------ | :---- | :----- |
|  [01]   | `nil`      | 0         | `nil`   | 0     | 0      |
|  [02]   | Empty      | 0         | `nil`   | 0     | 7      |
|  [03]   | Silence    | 1,000,000 | `@0`    | 0     | 7      |
|  [04]   | Window     | 4         | `@5`    | 5     | 12     |

Use `samples ? @([samples sum]) : nil` to preserve absence when returning an object. Establish a live receiver before requesting a `Run` or a constructed C++ value. Even a zero-filled `Run` would have length zero and leave the fold at the same index.

### [02.1]-[BINDING_TIME]

A meter first reports a signed sample. Change it to report magnitude after obtaining its implementation pointer. Use an isolated class with exclusive access for the duration of the replacement. The method table changes for every caller that looks up this entry.

```objectivec
#import <objc/runtime.h>
#include <stdlib.h>

@interface PCMMeter : NSObject
- (NSInteger)reading:(int16_t)sample;
@end

@implementation PCMMeter
- (NSInteger)reading:(int16_t)sample { return sample; }
@end

static NSInteger magnitude(id self, SEL _cmd, int16_t sample) {
    return abs(sample);
}

static NSArray<NSNumber*>* readings(void) {
    PCMMeter* meter = [PCMMeter new];
    SEL selector = @selector(reading:);
    Method method = class_getInstanceMethod(PCMMeter.class, selector);
    NSInteger (*bound)(id, SEL, int16_t) =
        (NSInteger (*)(id, SEL, int16_t))[meter methodForSelector:selector];
    IMP previous = method_setImplementation(method, (IMP)magnitude);
    @try {
        return @[@(bound(meter, selector, -2)), @([meter reading:-2])];
    } @finally {
        method_setImplementation(method, previous);
    }
}
```

`readings()` returns `@[@(-2), @2]`. Both calls execute after replacement. The saved `IMP` still names the original function. The send looks up `reading:` and reaches `magnitude`. [`method_setImplementation`](https://developer.apple.com/documentation/objectivec/method_setimplementation(_:_:)) returns the displaced implementation. `class_getInstanceMethod` searches ancestors, so replacing a method inherited from a superclass would change that superclass's entry. Install an override on the intended subclass when it inherits the method.

Call a bound implementation with a live compatible receiver and its selector as `self` and `_cmd`. The function pointer must match the method's ABI, including result, arguments, variadic status and calling convention. Preserve [consumed arguments and retained results](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#consumed-parameters) as well. The call bypasses nil handling, forwarding and later overrides.

`performSelector:withObject:` takes and returns objects. Boxing `-2` would pass an object pointer where `reading:` expects an `int16_t`. An explicit [`objc_msgSend`](https://developer.apple.com/documentation/objectivec/objc_msgsend) call would still need the correct function pointer type and the entry point for the target's return convention. The typed send gives Clang both decisions and keeps lookup dynamic.

### [02.2]-[MISSING_METHODS]

[Dynamic resolution](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ObjCRuntimeGuide/Articles/ocrtDynamicResolution.html) gives `+resolveInstanceMethod:` a chance to add a missing method to the class. `+resolveClassMethod:` installs on the metaclass. Even `respondsToSelector:` can trigger resolution. A proxy that redirects `reading:` can supply another receiver from `forwardingTargetForSelector:`.

[Full forwarding](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ObjCRuntimeGuide/Articles/ocrtForwarding.html) needs a stable `methodSignatureForSelector:` so Foundation can construct the `NSInvocation` passed to `forwardInvocation:`. If a proxy obtains the signature from one meter and a replacement expects `double` where the original took `int16_t`, the two can read different registers. Use the declared signature for every target and keep the proxy's support answers consistent with its routing.

`NSInvocation` handles fixed arguments and excludes variadic methods and union arguments. [`retainArguments`](https://developer.apple.com/documentation/foundation/nsinvocation/retainarguments) retains the target and object arguments and copies blocks and C strings. An arbitrary byte buffer or an `NSError**` still depends on its original storage. Deferring the invocation requires owned input and a result channel that outlives the call.

`@protocol(PCMSamples)` refers to runtime metadata. Conformance, an implementation in a method list and the ability to forward a selector are separate facts. [`objc_non_runtime_protocol`](https://clang.llvm.org/docs/AttributeReference.html#objc-non-runtime-protocol) allows static qualification but forbids the protocol expression. `objc_getProtocol` cannot find it. Ordinary parent protocols still appear in runtime conformance records.

[`objc_direct`](https://clang.llvm.org/docs/AttributeReference.html#objc-direct) binds a method within the linkage unit. Clang preserves nil handling and class initialization and emits no runtime method entry. A direct method cannot override, be overridden, satisfy a protocol requirement or receive a `super` send. `firstRunInRange:` needs overriding, `sum` satisfies a protocol and an observed setter must allow interception. All three require dynamic dispatch. `direct` applies to implicit property accessors. `objc_direct_members` on an implementation leaves earlier ordinary declarations dynamic.

### [02.3]-[AVAILABILITY]

A display may subscribe to a sum without requiring every display to implement it. Give the optional message a signature and ask the particular receiver before doing the work.

```objectivec
@protocol PCMDisplay <NSObject>
@optional
- (void)showSum:(NSInteger)total;
@end

static void publish(id<PCMDisplay> _Nullable display, id<PCMSamples> _Nullable series) {
    if (series && [display respondsToSelector:@selector(showSum:)]) {
        [display showSum:[series sum]];
    }
}
```

Passing a weak property as `publish(self.display, window)` loads it once. The same live display answers the query and receives 5. A missing display or one without the method costs no traversal. A present empty series publishes 0. The protocol gives Clang the signature. The support query alone establishes no argument or result types.

Platform availability answers a different question. `__has_include` tests header visibility and `__has_feature` tests the compiler mode. For an API introduced above the deployment target, propagate its `API_AVAILABLE` requirement to the caller or put the use inside the guarded arm of [`if (@available(…))`](https://clang.llvm.org/docs/LanguageExtensions.html#objective-c-available). The final `*` admits unlisted platforms at their existing deployment targets. It cannot make an `API_UNAVAILABLE` declaration usable.

When `showSum:` itself requires a newer system, put the support query and send inside that arm. [Clang recognizes the availability test](https://github.com/swiftlang/llvm-project/blob/a100509213461dd73038c4a6ed4af40de1fb1466/clang/lib/Sema/SemaAvailability.cpp#L1052-L1095) as the condition of the `if`, allowing parentheses and negation. Storing the test in a `BOOL`, combining it with `&&` or using `?:` loses that proof. Keep the two decisions outside the fold. For an independently optional weak-imported C function, test the function address before calling it.

## [03]-[STATIC_CONTRACTS]

`instancetype` relates the static result to the receiver. `[[PCMZeroRun alloc] initWithCount:4]` has type `PCMZeroRun*` even though an initializer can replace its receiver. The inherited factory call `[PCMPacked seriesWithSamples:NULL count:4]` also produces silence. Here `instancetype` would let a caller use the result as a `PCMPacked*`. Returning `PCMSeries*` allows both representations. Nullability separately describes whether construction can fail.

An initializer marked [`NS_DESIGNATED_INITIALIZER`](https://github.com/swiftlang/llvm-project/blob/a100509213461dd73038c4a6ed4af40de1fb1466/clang/test/SemaObjC/attr-designated-init.m#L353-L400) calls a superclass designated initializer. A convenience initializer delegates within its own class. A subclass introducing a designated initializer must override each inherited designated initializer or mark it unavailable.

`NS_UNAVAILABLE` diagnoses calls through the visible declaration but leaves runtime lookup intact. `NS_REQUIRES_SUPER` requires an override to call the superclass implementation of that method. Restricting subclassing on `PCMSeries` would also forbid its private representations. Independent implementations can adopt `PCMSamples` without inheriting the cluster's storage assumptions.

`readonly` exposes a getter. The factory's byte copy, the stable members of each view and the absence of writers make the data immutable. Overriding `+accessInstanceVariablesDirectly` closes [key-value coding's fallback to ivars](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/KeyValueCoding/SearchImplementation.html). A copy of a mutable array freezes its membership while sharing its elements. A mutable sample object would still be able to change the sum and invalidate a dictionary key.

A class extension can redeclare a public `readonly` property as `readwrite` for the primary implementation. `@dynamic` leaves accessor implementation to a runtime provider. [Named categories](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ProgrammingWithObjectiveC/CustomizingExistingClasses/CustomizingExistingClasses.html) can add methods and supply accessors but cannot add ivars. [Associated objects](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ObjectiveC/Chapters/ocAssociativeReferences.html) use a stable key address. Retain and copy policies can create cycles, and assign leaves a nonzeroing reference. Clear just the owned key by setting it to `nil`.

[Key-value observing](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/KeyValueObserving/Articles/KVOCompliance.html) can observe replacement through an eligible setter. Mutating an array returned by its getter bypasses the setter. Use an indexed mutation through a KVC mutable-array proxy for an insertion notification, or publish a fresh immutable snapshot through the setter for one replacement notification.

### [03.1]-[RECEIVER_TYPES]

| [INDEX] | [DECLARATION]               | [STATIC_CONTRACT]                                                         |
| :-----: | :-------------------------- | :------------------------------------------------------------------------ |
|  [01]   | `id<PCMSamples, NSCopying>` | Sampling and copying on any conforming object                             |
|  [02]   | `NSObject<PCMSamples>*`     | The class interface and the sampling protocol                             |
|  [03]   | `__kindof PCMSeries*`       | Implicit narrowing to a subclass without a runtime check                  |
|  [04]   | `NSArray<PCMSeries*>*`      | A typed read that can widen to `NSArray<NSObject*>*` by covariance        |
|  [05]   | `__contravariant Item`      | A consumer of `NSObject*` wherever a consumer of `PCMSeries*` is required |

`PCMSamples` inherits the `NSObject` protocol, so `id<PCMSamples>` permits `respondsToSelector:`. The [`NSObject` class](https://developer.apple.com/documentation/objectivec/nsobject-swift.class/method(for:)) adds `methodForSelector:`. An `NSObject<PCMSamples>*` promises both interfaces. For a factory passed as a class object, declare its `+` methods in a protocol and qualify `Class` with that protocol. A class object and an instance supply different sets of methods.

Lightweight generics specialize declarations. The runtime class of an array cannot establish the element types of an archive. Decode the elements before treating them as series. A producer can declare `__covariant Item`. A container that both reads and writes needs invariance, since widening a writable array would let a caller insert an arbitrary object among series.

[`NS_ASSUME_NONNULL_BEGIN`](https://clang.llvm.org/docs/AttributeReference.html#nullability-attributes) supplies defaults for eligible declarations. Spell out exceptions at each pointer level. A nullable result makes a failed slice visible to the caller. A nonnull parameter describes the caller's obligation and generates no runtime guard.

### [03.2]-[SUBSCRIPTING_AND_LITERALS]

[The subscript's static type](https://clang.llvm.org/docs/ObjectiveCLiterals.html#object-subscripting) selects the accessor. `window[0]` sends `objectAtIndexedSubscript:`. `window[@0]` sends `objectForKeyedSubscript:` and returns `nil` because an `NSNumber` has the wrong encoding for `NSRange`. `@encode` produces a C string describing a type for runtime consumers. It omits ownership, nullability and generic arguments. Objective-C++ permits a class operand with a single suitable conversion to an integral or object-pointer type.

Mutable counterparts send `setObject:atIndexedSubscript:` and `setObject:forKeyedSubscript:`. `NSMutableArray` replaces below `count`, appends at `count` and rejects gaps and nil objects. Assigning `nil` to an `NSMutableDictionary` key removes it. A subscript or dot expression supplies accessor calls. It has no address to take or storage to bind a mutable C++ reference to. Atomic accessors still leave a read followed by a write open to interference.

[Constant object literals](https://clang.llvm.org/docs/LanguageExtensions.html#object-literals-and-subscripting) can place eligible numbers, arrays and dictionaries such as `@{@"range": @[@1, @4]}` in static storage on supporting targets. `__has_feature(objc_constant_literals)` reports support. C requires constant initializers for static storage. Objective-C++ also allows dynamic initialization at namespace scope. `@[@(window.count), @([window sum])]` still evaluates both sends and constructs the result at runtime. Literal syntax promises no particular pointer identity.

`@(expression)` boxes according to the expression's type, including an enum's underlying type. C string boxing reads live, NUL-terminated UTF-8. [`objc_boxable`](https://clang.llvm.org/docs/ObjectiveCLiterals.html) permits boxing an eligible record in `NSValue`. Copying the record leaves its embedded pointers borrowed. Collection literals require nonnil members. Omit an absent dictionary field or use `NSNull.null` when a positional placeholder must survive.

## [04]-[PREDICATES]

For peak amplitudes already in memory, Foundation can collect the passing indexes and select their objects in order. Both operations need the same array contents. In `.m`, take a snapshot before calling the supplied block.

```objectivec
static NSArray<NSNumber*>* selected(NSArray<NSNumber*>* _Nonnull peaks, BOOL (NS_NOESCAPE ^ _Nonnull accept)(double)) {
    NSArray<NSNumber*>* snapshot = [peaks copy];
    NSIndexSet* indexes = [snapshot indexesOfObjectsPassingTest:^BOOL(NSNumber* value, NSUInteger index, BOOL* stop) {
        return accept(value.doubleValue);
    }];
    return [snapshot objectsAtIndexes:indexes];
}
```

`selected(@[@9, @4, @8], ^BOOL(double value) { return value >= 8; })` selects indexes `{0, 2}` and returns `@[@9, @8]`. A caller can pass a mutable array and reenter its owner from `accept`. If the owner reorders the original to `[9, 8, 4]`, applying those same indexes to the original would return `[9, 4]`. The caller keeps the array stable during the copy. The immutable numbers can be shared.

`NS_NOESCAPE` permits borrowing the block through the [predicate search](https://developer.apple.com/documentation/foundation/nsarray/indexesofobjects(passingtest:)). It promises that no use survives the call. Scheduling and order come from the enumeration API. For just the first match, [`indexOfObjectPassingTest:`](https://developer.apple.com/documentation/foundation/nsarray/indexofobject(passingtest:)) stops at index 0 here. Compare its result with `NSNotFound`. Testing the index as a Boolean would discard the match. The `BOOL*` stop slot belongs to its invocation. Write `YES` to stop an enumeration. Concurrent enumeration may have started other invocations already.

An `NSEnumerator` offers one object per pull. [Fast enumeration](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ObjectiveC/Chapters/ocFastEnumeration.html) hands out batches. Keep the item buffer, its objects and the mutation marker alive until the consumer finishes the batch. ARC keeps the collection alive and uses unsafe-unretained batch slots. A mutation marker can detect invalidated traversal. It supplies no synchronization for writes to the collection or its elements.

### [04.1]-[FIELD_SETS_AND_RESULTS]

Accept an unclipped frame if its peak reaches 8 or its root mean square reaches 3. Before decoding, request every field the predicate might read. On each frame, stop reading as soon as the result is known. In `.mm` both operations can fold over the same children.

```objectivecpp
#include <concepts>
#include <expected>
#include <optional>
#include <utility>
#include <variant>
#import <Foundation/Foundation.h>

typedef NS_CLOSED_ENUM(NSUInteger, PCMField) {
    PCMFieldClipped, PCMFieldPeak, PCMFieldRMS
};

typedef double (^PCMReadField)(PCMField);
typedef BOOL (^PCMTest)(PCMReadField);

struct Predicate {
    NSIndexSet* fields;
    PCMTest matches;
};

static Predicate compare(PCMField field, BOOL (^ _Nonnull accept)(double)) {
    return {[NSIndexSet indexSetWithIndex:field],
            [^BOOL(PCMReadField read) { return accept(read(field)); } copy]};
}

static NSIndexSet* fields_of(const std::same_as<Predicate> auto&... children) {
    NSMutableIndexSet* fields = [NSMutableIndexSet indexSet];
    ([fields addIndexes:children.fields], ...);
    return [fields copy];
}

static Predicate all(const std::same_as<Predicate> auto&... children) {
    return {fields_of(children...), [...test = children.matches](PCMReadField read) -> BOOL {
        return (test(read) && ...);
    }};
}

static Predicate any(const std::same_as<Predicate> auto&... children) {
    return {fields_of(children...), [...test = children.matches](PCMReadField read) -> BOOL {
        return (test(read) || ...);
    }};
}
```

Each reader accepts one field. [`NS_CLOSED_ENUM`](https://clang.llvm.org/docs/AttributeReference.html#enum-extensibility) promises that the producer supplies only these cases. Use `NS_ENUM` when a new case can reach an existing consumer. A set of indexes can request fields 0 and 1 together. Bitwise OR would lose field 0 because `0 | 1` is 1. Use `NS_OPTIONS` for independently combinable bits.

Build the query once in the function that will consume the source.

```objectivecpp
const auto clear = compare(PCMFieldClipped, ^BOOL(double value) { return value == 0; });
const auto high = compare(PCMFieldPeak, ^BOOL(double value) { return value >= 8; });
const auto sustained = compare(PCMFieldRMS, ^BOOL(double value) { return value >= 3; });
const auto audible = all(clear, any(high, sustained));
```

At construction the comma fold adds every child's indexes to one set. Two tests on `peak` request the field once. The [init-capture pack](https://eel.is/c++draft/temp.variadic#3) `...test = children.matches` captures both blocks by value. [Clang converts the lambda to `PCMTest`](https://clang.llvm.org/docs/LanguageExtensions.html#interoperability-with-c-11-lambdas) by copying its closure. For an Objective-C consumer that enumerates the tests, Clang's [literal pack expansion](https://github.com/llvm/llvm-project/blob/main/clang/test/SemaObjCXX/literals.mm) `@[ children.matches... ]` builds the ordered array in one expression.

Keep the calls inside the fold to run them in argument order. [`&&`](https://eel.is/c++draft/expr.log.and) stops at the first false result and [`||`](https://eel.is/c++draft/expr.log.or) at the first true one. Passing `test(read)...` as function arguments would run every test before the function could decide. With [no children](https://eel.is/c++draft/temp.variadic#tab:temp.fold.empty), `all()` accepts every row and `any()` rejects every row. Both request zero fields.

`audible` requests `{clipped, peak, rms}`. A clipped frame skips both amplitude reads. On `(0, 9, 2)`, the peak passes and selection skips RMS. Projecting RMS still reads 2 from that same frame. Each `>=` rejects a NaN operand, so `(0, NaN, 3)` passes through the RMS branch. Reordering the tests can change which reads run. Keep a typed expression tree when another interpreter needs the fields, operators and thresholds. A copied block exposes none of that syntax.

### [04.2]-[DEMAND]

One send advances a decoder. A successful result owns a block that can read the current row until the next pull. Repeated reads of one field must agree. Require the decoder to make every requested field readable or report malformed input. That lets the predicate short-circuit without handling a failure at each read.

```objectivecpp
enum class Source_end { exhausted, malformed };
enum class Request_error { missing_source, missing_sink };
enum class Delivery_end { caller_stopped, limit_reached };

@protocol PCMFrameSource
- (std::expected<PCMReadField, Source_end>)nextWithFields:(NSIndexSet*)fields;
@end
```

In a source backed by immutable numeric rows, `_rows` is their `NSEnumerator<NSArray<NSNumber*>*>*`. The `PCMField` cases name column indexes. Send [`nextObject`](https://developer.apple.com/documentation/foundation/nsenumerator/nextobject()) once to advance the cursor and capture its result in the reader.

```objectivecpp
- (std::expected<PCMReadField, Source_end>)nextWithFields:(NSIndexSet*)fields {
    NSArray<NSNumber*>* row = [_rows nextObject];
    if (!row) {
        return std::unexpected{Source_end::exhausted};
    }
    if (fields.count && fields.lastIndex >= row.count) {
        return std::unexpected{Source_end::malformed};
    }
    PCMReadField read = ^double(PCMField field) { return row[field].doubleValue; };
    return read;
}
```

For `audible`, row `[0, 9]` lacks column 2. It fails before the peak can pass. Selecting with `high` alone and projecting the peak needs only column 1, so the same row yields 9. Projecting RMS adds column 2 and makes the row malformed again. Check the greatest requested index, since a request for `{1, 2}` has two fields but needs three columns. An [empty index set](https://developer.apple.com/documentation/foundation/nsindexset/lastindex) has `lastIndex == NSNotFound`. A decoder that can still fail while reading a present field needs a failure result from both the reader and the predicate.

Demand counts values delivered to the caller. Check it before asking the source for even one row.

```objectivecpp
class Demand {
    explicit Demand(NSUInteger limit) : count(limit) {}

public:
    const NSUInteger count;

    static std::optional<Demand> make(std::integral auto value) {
        return std::in_range<NSUInteger>(+value)
            ? std::optional{Demand{static_cast<NSUInteger>(value)}} : std::nullopt;
    }
};

static std::variant<Source_end, Request_error, Delivery_end>
deliver(id<PCMFrameSource> _Nullable source, const Predicate& selection, PCMField projection, Demand demand,
        BOOL (NS_NOESCAPE ^ _Nullable receive)(double)) {
    if (!demand.count) {
        return Delivery_end::limit_reached;
    }
    if (!source) {
        return Request_error::missing_source;
    }
    if (!receive) {
        return Request_error::missing_sink;
    }
    NSMutableIndexSet* fields = [selection.fields mutableCopy];
    [fields addIndex:projection];
    NSIndexSet* requested = [fields copy];
    for (NSUInteger left = demand.count; left;) {
        const auto frame = [source nextWithFields:requested];
        if (!frame) {
            return frame.error();
        }
        PCMReadField read = *frame;
        if (!read) {
            return Source_end::malformed;
        }
        if (!selection.matches(read)) {
            continue;
        }
        --left;
        if (!receive(read(projection))) {
            return Delivery_end::caller_stopped;
        }
    }
    return Delivery_end::limit_reached;
}
```

[`std::in_range`](https://eel.is/c++draft/utility.intcmp) requires a signed or unsigned integer type. `std::integral` also admits `bool` and plain `char`. [Unary `+`](https://eel.is/c++draft/expr.unary.op) promotes those without narrowing a wide count. Compare before converting to `NSUInteger`. `Demand::make(-1)` fails and `Demand::make(0)` succeeds.

Zero demand returns `limit_reached` without consulting the source or sink. With positive demand, a missing source or sink is a request error. A missing reader in a successful frame is malformed input. Calling a null block has undefined behavior.

Given `id<PCMFrameSource> source`, project `peak` and request two deliveries. A sink returning `YES` wants another result. The sink below stops after receiving a value of 4 or less. The optional result is empty only for an invalid demand.

```objectivecpp
const auto outcome = Demand::make(2).transform([&](Demand demand) {
    return deliver(source, audible, PCMFieldPeak, demand, ^BOOL(double value) { return value > 4; });
});
```

| [INDEX] | [CLIPPED_PEAK_RMS] | [PREDICATE_READS]    | [DELIVERIES_LEFT] | [PROJECTION] |
| :-----: | :----------------- | :------------------- | :---------------- | :----------- |
|  [01]   | `1, 9, 7`          | `clipped`            | 2                 | Rejected     |
|  [02]   | `0, 9, 2`          | `clipped, peak`      | 1                 | `peak → 9`   |
|  [03]   | `0, 4, 3`          | `clipped, peak, rms` | 0                 | `peak → 4`   |
|  [04]   | `0, 9`             | Unread               | 0                 | None         |

Three pulls produce two deliveries. The clipped frame costs one pull and no demand. Each accepted frame serves two reads of `peak`, one for selection and one for projection. The local `frame` keeps both reads on the same row. Pulling again to project the accepted 9 would deliver 4 instead. A reader can cache an expensive field separately.

The sink sees 9 then 4. Its `NO` for 4 gives `caller_stopped` even on the last delivery. A sink returning `YES` both times gives `limit_reached`. In either case a request for zero leaves `[0, 9]` unread. The next positive request with `audible` consumes it and returns `malformed`. Ending the source just after 9 would instead give `exhausted` with one delivery outstanding.

Give each independent traversal its own cursor. A sink that reenters `deliver` on the same source while handling 9 can consume 4 in the inner call. The outer call then reaches the short row still expecting a second delivery. `NS_NOESCAPE` permits that synchronous reentry.

For rows already in memory, [`std::views::take`](https://eel.is/c++draft/range.take.view) limits the output even if the input is short. On a single-pass decoder, starting a filtered range can [search for the first match](https://eel.is/c++draft/range.filter.view) even under `take(0)`. If the sink returns `YES` for 4, a [range-based `for`](https://eel.is/c++draft/stmt.ranged) over `take(2)` still [increments the underlying iterator](https://eel.is/c++draft/counted.iter.nav). The [filter's next search](https://eel.is/c++draft/range.filter.iterator) can then consume the malformed row. Check remaining demand before each pull when that row must stay unread.

An [exact-take view](https://github.com/ericniebler/range-v3/blob/master/include/range/v3/view/take_exactly.hpp) requires at least the requested number of elements. An unbounded generator can yield terminal results as elements. A finite source can still end early after one terminal result, and filtering can shorten it further. Stop on the first terminal result. [`views::cache_latest`](https://eel.is/c++draft/range.cache.latest) reuses a dereference until increment. It cannot undo a pull. Finish any lazy search borrowing `selection` or `receive` before `deliver` returns.

## [05]-[OWNERSHIP]

A decoder lends the bytes `FE FF 00 00 02 00` for one callback. The producer can refill its buffer as soon as the callback returns. To display the reading later, copy the bytes during the callback and let the queued block own the snapshot.

[ARC method families](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#method-families) describe ownership at a call. For eligible object-returning methods, ignore leading underscores in the first selector component. A family name matches at the start if it ends the component or precedes a character outside `a` through `z`. `newSeries` belongs to `new`. `newspaper` uses the ordinary convention. `alloc`, `new`, `copy` and `mutableCopy` return an owned result, written `+1`. An ordinary result such as `[NSData dataWithBytes:bytes length:length]` is `+0`. A strong local can own either result.

`init` consumes the owned receiver and returns an owned, possibly different object or `nil`. Assigning the superclass result back to `self` preserves that replacement. The immutable series returns `self` from `copyWithZone:`. The identity stays the same, yet the caller acquires an independent `+1`. Changing the selector to `snapshotWithZone:` would change the default ownership convention with the same body.

`objc_method_family(none)` removes an inferred family. `ns_returns_retained` and `ns_returns_not_retained` specify result ownership. A parameter marked [`ns_consumed`](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#consumed-parameters) transfers a `+1` to the callee. Sending to nil with a consumed argument other than `self` has undefined behavior. No callee would balance the transfer. The declaration, every override and any function pointer used to call the method must agree on ownership even when the argument layout is identical.

| [INDEX] | [SLOT]                | [BEHAVIOR]                                                                        |
| :-----: | :-------------------- | :-------------------------------------------------------------------------------- |
|  [01]   | `__strong`            | Owns the stored object until replacement or destruction                           |
|  [02]   | `__weak`              | Clears on deallocation. A load protects a live object through the full expression |
|  [03]   | `__unsafe_unretained` | Leaves a raw reference that can dangle after the owner releases it                |
|  [04]   | `__autoreleasing`     | Supports temporary results and out-parameter writeback                            |

If the display may disappear, capture a weak reference and load it into one strong local in the queued block. Read its state and send to that same local. Two weak loads can observe different objects or a live object followed by `nil`. Capturing an ivar directly captures `self`. An object that stores such a block can keep itself alive until a terminal path clears the block.

### [05.1]-[INTERIOR_POINTERS]

[`NSData.bytes`](https://developer.apple.com/documentation/foundation/nsdata/bytes) can be null for empty data. For immutable data the bytes remain valid until deallocation. Mutation of `NSMutableData` can invalidate the pointer earlier, even if a strong reference keeps the object alive.

An ordinary automatic strong local can release its object after its last use. For an [interior pointer](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#interior-pointers) marked `NS_RETURNS_INNER_POINTER`, ARC extends the receiver's lifetime at least to the earlier of two events. One is the last use of the pointer or its derivatives in the calling function. The other is restoration of the autorelease pool. A receiver loaded directly from a strong local marked `objc_precise_lifetime` needs no extra extension because that local keeps its ownership through scope exit.

A worker that runs after the function returns needs its own owner. Capturing `const void* bytes = snapshot.bytes` copies only an address. Capture the immutable snapshot and obtain `bytes` on the worker. Wrapping borrowed memory with a no-copy initializer still requires stable storage through the last read. Copying an already immutable wrapper may simply return that wrapper.

`@autoreleasepool` limits temporary objects on the executing thread. An outer strong reference can keep a reading across a pool drain. Put the pool around one frame's work when a long enumeration creates many temporary objects.

### [05.2]-[DISPOSAL]

To give another consumer a view into the immutable snapshot, use a [Dispatch data destructor](https://developer.apple.com/documentation/dispatch/dispatch_data_create). The default destructor requests a copy. With a custom destructor, Dispatch borrows the bytes and schedules disposal on the supplied queue after the last storage reference goes away.

```objectivec
#import <dispatch/dispatch.h>

static dispatch_data_t share(NSData* _Nonnull data, dispatch_queue_t _Nonnull disposalQueue) {
    NSData* snapshot = [data copy];
    if (!snapshot.length) {
        return dispatch_data_empty;
    }
    return dispatch_data_create(snapshot.bytes, snapshot.length, disposalQueue, ^{ (void)snapshot; });
}
```

`NSData*` also admits mutable input. Hold it stable during `copy`. Empty data needs no disposal. For a nonempty snapshot, [`(void)snapshot` forces a block capture](https://clang.llvm.org/docs/BlockLanguageSpec.html#block-literal-expressions). The destructor block keeps the owner alive while any subrange still shares the storage, even just the final `02 00`. An empty block would retain nothing. `DISPATCH_DATA_DESTRUCTOR_FREE` requires a buffer suitable for `free`, which the accessor never promised.

A C callback that accepts only `void*` needs a different way to keep its context alive. Hand it `(__bridge_retained void*)snapshot` to transfer one `+1`. Each callback borrows with [`(__bridge NSData*)context`](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#bridged-casts). In the final disposal callback, `(void)(__bridge_transfer NSData*)context` returns that ownership to ARC exactly once. A registration that fails without taking the context leaves disposal to the caller. A removal request can return before outstanding callbacks finish.

[Core Foundation](https://developer.apple.com/library/archive/documentation/CoreFoundation/Conceptual/CFMemoryMgmt/Concepts/Ownership.html) Get results generally borrow. Create and Copy results confer ownership even when the operation reuses an existing object. `CFBridgingRelease` transfers an owned compatible object to ARC. Use documented toll-free pairs for calls requiring compatible object representations.

## [06]-[BLOCKS]

A borrowed `NS_NOESCAPE` predicate finishes inside the selection call. The display handler can run after its caller returns. Store the copied handler as the entire pending state. Completion takes it for delivery and cancellation takes it for disposal. In `.mm`, [`std::exchange`](https://eel.is/c++draft/utility.exchange) replaces the handler with `nullptr` and returns the old value. The lock serializes competing exchanges.

```objectivecpp
#include <algorithm>
#include <cstdint>
#include <utility>
#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^PCMHandler)(NSData* snapshot);

__attribute__((objc_subclassing_restricted))
@interface PCMDelivery : NSObject
- (nullable instancetype)initWithHandler:(PCMHandler)handler NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
- (void)completeWithBytes:(const void* _Nullable NS_NOESCAPE)bytes length:(NSUInteger)length;
- (void)cancel;
@end

NS_ASSUME_NONNULL_END

@implementation PCMDelivery {
    PCMHandler _handler;
}

- (instancetype)initWithHandler:(PCMHandler)handler {
    if (!handler) {
        return nil;
    }
    self = [super init];
    if (self) {
        _handler = [handler copy];
    }
    return self;
}

- (nullable PCMHandler)claim __attribute__((objc_direct)) {
    @synchronized (self) {
        return std::exchange(_handler, nullptr);
    }
}

- (void)completeWithBytes:(const void* _Nullable NS_NOESCAPE)bytes length:(NSUInteger)length {
    PCMHandler handler = bytes || !length ? [self claim] : nullptr;
    if (!handler) {
        return;
    }
    NSData* snapshot = [NSData dataWithBytes:bytes length:length];
    dispatch_async(dispatch_get_main_queue(), ^{ handler(snapshot); });
}

- (void)cancel { (void)[self claim]; }

@end
```

The nonnull declaration guides callers. `initWithHandler:` also rejects nil at runtime, so each successful call installs a copied block. `objc_subclassing_restricted` prevents clients from declaring subclasses. Both completion and cancellation call the private [direct method](https://github.com/swiftlang/llvm-project/blob/a100509213461dd73038c4a6ed4af40de1fb1466/clang/test/SemaObjC/method-direct-one-definition.m#L17-L36) `claim`, which needs neither an override nor runtime discovery.

The producer keeps the delivery alive until a terminal event and the buffer stable through `completeWithBytes:length:`. A null address with a positive length leaves the handler available. Zero length can claim it and deliver empty data. A nil Objective-C recipient can absorb a message. A missing block needs the explicit guard.

Suppose `delivery` has a waiting handler. Run these calls together on the main queue so the queued handler cannot start until the current block returns.

```objectivecpp
std::uint8_t buffer[] = {0xfe, 0xff, 0, 0, 2, 0};
[delivery completeWithBytes:buffer length:sizeof(buffer)];
std::ranges::fill(buffer, 0);
[delivery cancel];
```

The winning completion copies the bytes outside the lock. The queued block owns the snapshot and handler. The handler receives `FE FF 00 00 02 00` once. Capturing only the address would leave a dangling pointer to a local array. Even if the producer kept the array alive, the deferred read would see six zeros. Passing the snapshot to `share` keeps its bytes alive for a separate Dispatch consumer.

Move `cancel` before completion and no byte copy or delivery occurs. On competing queues the first exchange decides. Once completion claims the handler, even cancellation before the copy cannot revoke delivery. A timeout ends the caller's wait. The copy can still be reading the buffer after either timeout or cancellation. Refill it only after the last reader finishes.

The handler runs outside the lock with the slot already empty. If it calls `cancel` or completes the same delivery again, either claim returns `nil`. Clearing the slot after invocation would let a reentrant completion enqueue the same block twice.

When the producer holds a `dispatch_data_t` named `regions`, [`dispatch_data_create_map`](https://developer.apple.com/documentation/dispatch/dispatch_data_create_map) supplies a contiguous view for the call.

```objectivecpp
const void* bytes;
size_t length;
NS_VALID_UNTIL_END_OF_SCOPE dispatch_data_t mapping = dispatch_data_create_map(regions, &bytes, &length);
[delivery completeWithBytes:bytes length:length];
```

The returned mapping owns the view. Keeping `regions` alone can lose the temporary contiguous storage. `NS_VALID_UNTIL_END_OF_SCOPE` applies `objc_precise_lifetime` to `mapping` so the borrow survives the copy. A consumer that accepts regions directly can avoid mapping altogether.

### [06.1]-[CAPTURES_AND_QUEUES]

A block captures an ordinary local by value. Copying the block for escape preserves strong captures and keeps weak captures weak. [`__block`](https://clang.llvm.org/docs/Block-ABI-Apple.html) shares a cell that can move to the heap through a forwarding pointer. An object in that cell is still strong by default under ARC. Sharing the cell neither breaks a retain cycle nor serializes access.

An Objective-C++ block copies captured C++ values. In `all(clear, any(high, sustained))` the inner predicate dies at the end of the full expression. A reference to that child would dangle even in a copied closure. Capturing its block by value keeps the test alive.

The `Predicate` aggregate owns its field set and block. Copy and destruction operate on its ARC-qualified members, just as `std::vector<id>` owns its entries. Bytewise copying a live strong slot omits a retain. Moving a weak slot bytewise breaks its address registration. [ARC-qualified members](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#ownership-qualified-fields-of-structs-and-unions) can make implicit union operations unavailable.

Returning a [compatible record by value](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#c-c-compatibility-for-structs-and-unions-with-non-trivial-members) transfers ownership of its strong fields to the caller. Passing one by value transfers ownership of the argument's strong fields to the callee. A user-provided C++ destructor would break compatibility with the Objective-C record even if every byte offset stayed the same. A C callback can instead keep a move-only C++ callable in an owned context and destroy it on final disposal.

The main queue isolates display updates. It cannot protect the producer's buffer during the earlier copy. Queues targeting the same serial queue can deadlock on synchronous redispatch despite different names. A barrier orders work submitted to its private concurrent queue. Dispatch sources can coalesce events. A [source cancellation handler](https://developer.apple.com/documentation/dispatch/dispatch_source_set_cancel_handler_f) runs after active event handling finishes, so it can close the descriptor the handler was using.

### [06.2]-[ASYNC_COMPLETION]

Silent cancellation gives at most one invocation. An [operation imported as Swift `async`](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0297-concurrency-objc.md) owes exactly one completion per call. Discarding the winner would leave a suspended task waiting. Declare a separate read operation.

```objectivec
typedef void (^PCMReply)(NSData* _Nullable data, NSError* _Nullable error);

@protocol PCMReader <NSObject>
- (void)readWithCompletionHandler:(nonnull PCMReply)completion;
- (void)readWithReply:(nonnull PCMReply)reply range:(NSRange)range
    NS_SWIFT_ASYNC(1) NS_SWIFT_ASYNC_NAME(read(range:));
@end
```

Both methods and the block return `void`. [Swift recognizes](https://github.com/swiftlang/swift/blob/6228f6664b2322eb531f7f50b416650618600585/lib/ClangImporter/ImportName.cpp#L1374-L1541) the first method's final block from its naming convention. It imports `read() async throws -> Data`. The second method puts the block first. `NS_SWIFT_ASYNC(1)` selects that parameter by its one-based position. `NS_SWIFT_ASYNC_NAME` names the projection `read(range:)` after removing the block. An initializer or a method that also returns a synchronous request token fails the importer's shape requirements even with that annotation.

The single nullable `NSError*` supplies the throwing path. Swift [removes it from the result](https://github.com/swiftlang/swift/blob/6228f6664b2322eb531f7f50b416650618600585/lib/ClangImporter/ImportType.cpp#L3390-L3425) and expects data on success. For these declarations `reply(nil, nil)` violates the contract. If a successful search can find nothing, mark the data parameter [`_Nullable_result`](https://clang.llvm.org/docs/AttributeReference.html#nullable-result) to import `Data?`. Empty data still carries a present value.

For a six-byte recording, a byte range of `{6, 0}` succeeds with `reply([NSData data], nil)`. The range `{6, 1}` fails with `reply(nil, rangeError)`. Returning early on the invalid range would leave the Swift caller suspended.

Give each read its own copied `PCMReply`. Retain the operation until success, failure or cancellation claims the reply. If cancellation wins, call `reply(nil, cancellationError)` after unlocking. A late success then finds an empty slot. If success wins, `reply(snapshot, nil)` delivers the bytes even if cancellation intervenes before the call. The exchange prevents a second reply but cannot ensure the first. Use `NS_SWIFT_DISABLE_ASYNC` to prevent inference for an event source or a silently cancellable request with a completion-shaped name.

`NS_SWIFT_SENDABLE` on a block asks Swift for a [`@Sendable` closure](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0302-concurrent-value-and-concurrent-closures.md). A parameter of that same block can carry `NS_SWIFT_SENDING` to promise [transfer of a value](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0430-transferring-parameters-and-results.md) whose non-Sendable state the sender relinquishes. Keeping a mutable alias for the next refill breaks that promise. `NS_SWIFT_MAIN_ACTOR` describes isolation to Swift callers. Objective-C code must still arrange execution on the required executor.

## [07]-[PCM_REGIONS]

The same six bytes can arrive as `[FE] [] [FF 00] [00 02 00]`. Reading `FF 00` as a sample gives 255. Its first byte actually completes `FE FF`, and its second starts the next sample. Signed 16-bit little-endian pulse-code modulation (PCM) pairs logical offsets `(0, 1)`, `(2, 3)` and `(4, 5)`. A region can start with a high byte at an aligned address or a low byte at an odd address. Track the number of bytes consumed modulo two.

Give Objective-C and Objective-C++ callers one declaration in `PCMStatistics.h`. A caller can request the error or pass `NULL`. A successful dictionary always includes the count.

```objectivec
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSErrorDomain const PCMErrorDomain;

typedef NS_ERROR_ENUM(PCMErrorDomain, PCMError) {
    PCMErrorMissingData = 1,
    PCMErrorIncompleteSample
};

FOUNDATION_EXPORT NSDictionary<NSString*, NSNumber*>* _Nullable
PCMStatistics(NSData* _Nullable data, NSError* _Nullable __autoreleasing* _Nullable error);

NS_ASSUME_NONNULL_END
```

Import the same header before the definitions in `.mm`. `FOUNDATION_EXPORT` gives the function and domain C [language linkage](https://eel.is/c++draft/dcl.link) there. The definitions inherit it. Keep `std::expected`, its value layout and its destruction inside the implementation. The Objective-C++ protocol returning `std::expected` in the frame query likewise belongs among callers that share that C++ ABI.

### [07.1]-[MERGING_MOMENTS]

Split the decoded samples into `[−2, 0]` and `[2]`. Their means are −1 and 2. Averaging those means gives 0.5, while weighting them by counts 2 and 1 gives 0. To combine the groups before both have a sample variance, postpone division by `count − 1`.

Keep a count, a mean and `M₂`, the sum of squared distances from that mean. One sample has `M₂ = 0`. For two nonempty groups, let `δ` be the right mean minus the left mean. The combined mean moves from the left by `shift = δ × nᵣ / (nₗ + nᵣ)`. Translating both groups to that center adds `δ × nₗ × shift` to their two sums of squared distances. The empty group is the identity.

```objectivecpp
#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <optional>
#include <ranges>
#include <span>
#import "PCMStatistics.h"

NSErrorDomain const PCMErrorDomain = @"PCMErrorDomain";

struct Moments {
    std::size_t count{};
    double center{};
    double m2{};

    Moments merged(Moments right) const noexcept {
        if (!count) {
            return right;
        }
        if (!right.count) {
            return *this;
        }
        const auto n = count + right.count;
        const auto delta = right.center - center;
        const auto shift = delta * static_cast<double>(right.count) / static_cast<double>(n);
        return {n, center + shift, m2 + right.m2 + delta * static_cast<double>(count) * shift};
    }

    std::optional<double> mean() const noexcept {
        return count ? std::optional{center} : std::nullopt;
    }

    std::optional<double> sample_variance() const noexcept {
        return count > 1 ? std::optional{m2 / static_cast<double>(count - 1)} : std::nullopt;
    }
};

static Moments sample(std::byte low, std::byte high) noexcept {
    const auto word = std::to_integer<unsigned>(low) | (std::to_integer<unsigned>(high) << 8);
    return {1, static_cast<double>(static_cast<std::int16_t>(word)), 0};
}
```

Assembling unsigned bytes makes the order explicit and avoids an unaligned typed load. [Conversion to a signed 16-bit integer](https://eel.is/c++draft/conv.integral) takes the representable value congruent to the word modulo 65536. For `FE FF` the word is `0xFFFE`, or 65534, and the sample is `65534 − 65536 = −2`.

### [07.2]-[ONE_PENDING_BYTE]

Each nonempty region first completes any pending sample. [`std::views::indices`](https://eel.is/c++draft/range.iota) numbers the remaining complete pairs from zero. The [left fold](https://eel.is/c++draft/alg.fold) adds one sample per pair. An odd remainder leaves a low byte for the next region.

```objectivecpp
struct Decoder {
    Moments moments;
    std::optional<std::byte> low;

    Decoder appending(const void* bytes, std::size_t length) const noexcept {
        if (!length) {
            return *this;
        }
        const std::span region{static_cast<const std::byte*>(bytes), length};
        const auto start = low ? moments.merged(sample(*low, region.front())) : moments;
        const auto rest = region.subspan(low.has_value());
        const auto pairs = std::views::indices(rest.size() / 2);
        const auto result = std::ranges::fold_left(pairs, start, [rest](Moments state, std::size_t i) {
            return state.merged(sample(rest[2 * i], rest[2 * i + 1]));
        });
        return {result, rest.size() % 2 ? std::optional{rest.back()} : std::nullopt};
    }
};

static std::expected<Moments, PCMError> measure(NSData* _Nullable data) {
    NSData* snapshot = [data copy];
    if (!snapshot) {
        return std::unexpected{PCMErrorMissingData};
    }
    if (snapshot.length % 2) {
        return std::unexpected{PCMErrorIncompleteSample};
    }
    __block Decoder state{};
    [snapshot enumerateByteRangesUsingBlock:^(const void* bytes, NSRange range, BOOL* stop) {
        state = state.appending(bytes, range.length);
    }];
    return state.moments;
}
```

Keep mutable input stable during the snapshot copy. Reject an odd total length before enumeration. The three bytes `FE FF 00` fail as a complete recording, even though they form a valid prefix of a longer one. Copying can change region boundaries. After any prefix of `k` bytes the count is `⌊k / 2⌋` and `low` is present exactly when `k` is odd. An empty region preserves both. Even total length therefore leaves no pending byte.

| [INDEX] | [REGION]   | [PAIRS_COMPLETED]        | [PENDING] | [COUNT] | [MEAN] | [M2] |
| :-----: | :--------- | :----------------------- | :-------- | :------ | :----- | :--- |
|  [01]   | `FE`       | None                     | `FE`      | 0       | Absent | 0    |
|  [02]   | Empty      | None                     | `FE`      | 0       | Absent | 0    |
|  [03]   | `FF 00`    | `FE FF → −2`             | `00`      | 1       | −2     | 0    |
|  [04]   | `00 02 00` | `00 00 → 0`, `02 00 → 2` | None      | 3       | 0      | 8    |

After `FF 00`, the pending byte has value zero. [`low.has_value()`](https://eel.is/c++draft/optional.observe) still returns true. The decoder consumes the next `00` to complete that sample and starts the remaining pairs at `02`. Using zero to mean absent would pair `00 02` instead and invent a sample of 512.

Merging −2 with 0 gives mean −1 and `M₂ = 2`. The last sample moves the mean by `3 × 1 / 3 = 1` and adds `3 × 2 × 1 = 6` to `M₂`. Adding just the two groups' `M₂` values would give sample variance `(2 + 0) / 2 = 1`. Including the shift gives `8 / (3 − 1) = 4`.

[`NSData` enumeration](https://developer.apple.com/documentation/foundation/nsdata/enumeratebytes(_:)?language=objc) supplies region pointers valid until the data object is deallocated. Finish each read inside the callback and keep the pending byte by value. Beyond the snapshot, the decoder needs constant storage and a single pass.

Independent partitions can start at even logical offsets. Split at an odd offset only if one partition supplies the missing neighbor. Counts fit for disjoint partitions of one data object because their sum is bounded by half its length. Merging separate buffers needs a bound on the total. Beyond `2⁵³`, `double` cannot distinguish all consecutive counts. Floating-point rounding can change with grouping. Fix the partition offsets and merge order when results must be reproducible.

### [07.3]-[ERROR_WRITEBACK]

Translate the typed failure once at the Objective-C boundary. `NS_ERROR_ENUM` associates the codes with their domain. The dictionary omits unavailable estimates. A missing reading fails the operation.

```objectivecpp
NSDictionary<NSString*, NSNumber*>* _Nullable
PCMStatistics(NSData* _Nullable data, NSError* _Nullable __autoreleasing* _Nullable error) {
    const auto result = measure(data);
    if (!result) {
        if (error) {
            *error = [NSError errorWithDomain:PCMErrorDomain code:result.error() userInfo:nil];
        }
        return nil;
    }
    const auto number = [](std::optional<double> estimate) {
        return estimate.transform([](double value) { return @(value); }).value_or(nullptr);
    };
    NSMutableDictionary<NSString*, NSNumber*>* fields = [@{@"count": @(result->count)} mutableCopy];
    fields[@"mean"] = number(result->mean());
    fields[@"sampleVariance"] = number(result->sample_variance());
    return [fields copy];
}
```

[`optional::transform`](https://eel.is/c++draft/optional.monadic) boxes only a present estimate. Assigning the null fallback through the keyed setter leaves the field absent. For a successful result named `stats`, inspect `stats[@"sampleVariance"]` before calling `doubleValue`. A missing estimate and a measured zero would both convert to 0.

| [INDEX] | [SAMPLES]    | [COUNT] | [MEAN]  | [SAMPLE_VARIANCE] |
| :-----: | :----------- | :------ | :------ | :---------------- |
|  [01]   | Empty        | `@0`    | `nil`   | `nil`             |
|  [02]   | `[2]`        | `@1`    | `@2.0`  | `nil`             |
|  [03]   | `[2, 2]`     | `@2`    | `@2.0`  | `@0.0`            |
|  [04]   | `[−2, 0, 2]` | `@3`    | `@0.0`  | `@4.0`            |

In `.m`, two calls can leave the same error in the caller's local even when the second succeeds.

```objectivec
const uint8_t low = 0xfe;
NSData* fragment = [NSData dataWithBytes:&low length:sizeof(low)];
NSError* error = nil;
NSDictionary<NSString*, NSNumber*>* partial = PCMStatistics(fragment, &error);
NSDictionary<NSString*, NSNumber*>* empty = PCMStatistics([NSData data], &error);
```

`partial` is nil and `error.code` is `PCMErrorIncompleteSample`. `empty` contains `@{@"count": @0}` and `error` still holds the first failure. Read the return value first. For this function [ARC writeback](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#passing-to-an-out-parameter-by-writeback) starts an `__autoreleasing` temporary with the strong local's current value and assigns it back after the call. The success path never writes the slot. An Objective-C method parameter marked `out` skips the initial copy.

Pass the address of an automatic local for this conversion. An ivar's address cannot substitute for it. A write to the temporary need not be visible through the original variable during the call. An escaping callback needs its own result channel.

An `NSError` reports an expected failure. An `NSException` follows Objective-C `@try`, `@catch` and `@finally` rules. [ARC cleanup during exception unwinding](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#exceptions) for automatic strong locals defaults off in `.m` and on in `.mm`. With exceptions enabled, ARC destroys weak slots as their scopes unwind. Only the arithmetic and bounded byte reads are `noexcept`. An exception escaping a [nonthrowing C++ function](https://eel.is/c++draft/except.terminate) invokes `std::terminate`. Translate exceptions from fallible native work inside that boundary and before they can unwind through a foreign callback.

The Foundation declaration still requires an Objective-C reader. A plain C consumer needs a C representation, such as bytes with a length and an opaque result with a release operation. `extern "C"` alone supplies neither a layout nor an ownership convention. A [Clang module](https://clang.llvm.org/docs/Modules.html) can expose the same declarations through `@import`. `NS_SWIFT_NAME` or [API notes](https://clang.llvm.org/docs/APINotes.html) can change the spelling a Swift caller sees while leaving the linked function and the Objective-C selectors intact.
