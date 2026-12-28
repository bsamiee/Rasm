# [OBJECTIVE_C]

Objective-C++ under ARC over Apple's frameworks, and the declarations C and Swift read from it. Use [functional C++](../functional/Cpp.md) for the shape of code and [architecture](../architecture/Cpp.md) for files, names and imports.

## [01]-[UNITS]

Objective-C++ units hold a C++ core that sends messages to SDK objects. State sits in C++ types with ARC-qualified fields, and a class exists only where a framework needs an object to call (a delegate, a view, a layer). Units open with `#pragma clang assume_nonnull begin` and mark `_Nullable` where nil has a meaning.

Each exported entry runs its body through one function that ends every exception:

```objcpp
struct Refusal {
    recording_status status;
    NSError* _Nullable cause{};
};

template <std::invocable Work>
auto contain(Work work) noexcept -> std::invoke_result_t<Work> try {
    @autoreleasepool {
        try {
            return std::invoke(std::move(work));
        } catch (NSException* __unsafe_unretained thrown) {
            return std::unexpected{Refusal{recording_status_failed, [NSError errorWithDomain:thrown.name code:0 userInfo:thrown.userInfo]}};
        } catch (const std::bad_alloc&) {
            return std::unexpected{Refusal{recording_status_out_of_memory}};
        }
    }
} catch (...) {
    return std::unexpected{Refusal{recording_status_failed}};
}

template <std::convertible_to<id> Object>
auto required(Object _Nullable made, NSError* _Nullable cause) -> std::expected<Object, Refusal> {
    return made != nil ? std::expected<Object, Refusal>{made} : std::unexpected{Refusal{recording_status_failed, cause}};
}
```

- Strong fields of the result outlive the drain of the pool
- Write `required([device newBufferWithLength:length options:0], nil)` in the expression that makes the object, and continue with `and_then`
- Bind the error slot first where a call fills one (`NSError* error = nil;`), as argument order is unspecified
- Convert a list with `enumerateObjectsUsingBlock:` or `for…in` once at the boundary, and traverse C++ containers after it
- Exceptions of both languages share one unwinder. ARC releases strong locals on that path in `.mm`, and leaks them in `.m`

## [02]-[OWNERSHIP]

ARC reads ownership from the first word of a selector. `alloc`, `new`, `copy` and `mutableCopy` return an owned object, `init` consumes its receiver and may return another object or nil, and every other name returns a temporary. `newSeries` belongs to `new`, and `newspaper` does not. Annotate a name that says otherwise with `ns_returns_retained` or `objc_method_family(none)`. [Method families](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#method-families).

| [INDEX] | [SLOT]                | [BEHAVIOR]                                                                   |
| :-----: | :-------------------- | :--------------------------------------------------------------------------- |
|  [01]   | `__strong`            | Owns until replaced or destroyed, the default in locals, fields and captures |
|  [02]   | `__weak`              | Turns nil on deallocation. Load it once into a strong local and use that     |
|  [03]   | `__unsafe_unretained` | Raw reference that dangles after its owner lets go                           |
|  [04]   | `__autoreleasing`     | Out-parameter written back to a strong local after the call                  |

- `std::vector<id<MTLBuffer>>`, `std::optional<id>` and aggregates own their objects. Copying such bytes with `memcpy` skips the retain
- ARC can release a strong local after its last use. `NS_VALID_UNTIL_END_OF_SCOPE` holds one to the end of its scope
- Hold the owner that way while a raw pointer from it is in use (`contents`, `bytes`, a mapping), or capture the owner in the block that reads
- `NSData.bytes` is null for empty data, and a mutation of `NSMutableData` ends the pointer earlier than its owner
- Put a pool around each round of a long loop that makes temporaries, and around the body of a thread the program starts

### [02.1]-[C_CONTEXTS]

Callbacks taking `void*` carry an owner across:

| [INDEX] | [CAST]              | [EFFECT]                                                    |
| :-----: | :------------------ | :---------------------------------------------------------- |
|  [01]   | `__bridge`          | Borrows in either direction                                 |
|  [02]   | `__bridge_retained` | Gives the C side one reference, balanced by its release     |
|  [03]   | `__bridge_transfer` | Takes that reference back once, as `CFBridgingRelease` does |

- Core Foundation names decide ownership: Get borrows, and Create and Copy own, even when they return an existing object
- Release the context in the final disposal callback. A registration that fails took nothing, and its caller still owns the context
- Requests to stop can return before the last callback ends, so free shared state from the disposal alone
- `dispatch_data_create` keeps bytes alive for every subrange when its destructor block names their owner (`^{ (void)snapshot; }`)

## [03]-[BLOCKS]

Blocks copy captured locals, C++ values included, and capture `self` through any ivar they name. APIs that keep a block copy it. A reference capture or `this` stays a borrow, so an escaping block captures values or a `std::shared_ptr`.

- `NS_NOESCAPE` and `[[clang::noescape]]` promise the callee is done on return, and permit borrowed captures. They promise no thread and no order
- `__block` shares one cell between the scopes. Its object is strong, and access from other threads still needs a lock
- Lambdas convert to block types, and `[&](id object, NSUInteger, BOOL*) { ... }` passes to an enumeration that ends before returning
- Calling a nil block crashes, where a message to nil answers zero
- Clear a stored handler on every terminal path, as an owner that holds its own handler never ends

Completion, cancellation and failure compete for one handler. Whoever takes it first delivers, outside the lock:

```objcpp
template <typename Handler>
class Pending {
public:
    explicit Pending(Handler handler)
        : handler_{handler} {}

    auto claim() -> std::optional<Handler> {
        const std::scoped_lock held{gate_};
        return std::exchange(handler_, std::nullopt);
    }

private:
    std::mutex gate_;
    std::optional<Handler> handler_;
};
```

- `std::ranges::for_each(pending->claim(), [&](const auto& deliver) { deliver(snapshot, nil); })` calls the handler at most once
- Handlers that cancel or complete again find the slot empty, as the claim ends before the call
- Copy borrowed bytes before scheduling the delivery. A timeout or a cancellation ends the wait alone, and a reader can still be using the buffer
- Handlers Swift imports as `async` owe exactly one call. Cancellation then delivers an error where a plain handler could stay silent

Queues with one serial target deadlock on a synchronous call into each other, whatever their names. A dispatch source closes its descriptor in its cancel handler, which runs after the last event.

## [04]-[MESSAGES]

Visible declarations decide how arguments, result and ownership cross, and the receiver decides which method runs. Give the receiver its type before the send, as a cast of the result comes after the wrong register was read.

- Messages to nil evaluate their arguments and answer zero, nil or an empty C record. Test the receiver where zero is also a value
- `respondsToSelector:` answers for one object and proves no signature. Declare the optional message in a protocol and ask the object that receives it
- `if (@available(macOS 27, *))` is the one test Clang accepts as proof. A `BOOL`, `&&` or `?:` around it loses the proof
- Test a weak-imported function's address before calling it. `__has_include` tells a header is there, never that the system has the function
- `performSelector:` takes and returns objects alone, and `NSInvocation` retains its arguments only after `retainArguments`
- Casts to a protocol or a generic type check nothing. Test `isKindOfClass:` on objects read from a file or a plug-in

Literals and subscripts are messages too. `row[0]` sends `objectAtIndexedSubscript:` and `row[@"key"]` sends `objectForKeyedSubscript:`, by the static type of the subscript. A collection literal throws on nil, so leave an absent field out. Assigning nil to a key removes it. `@(expression)` boxes the type it is given, an enum's underlying type included.

## [05]-[DECLARATIONS]

| [INDEX] | [DECLARATION]                 | [CONTRACT]                                                                 |
| :-----: | :---------------------------- | :------------------------------------------------------------------------- |
|  [01]   | `id<Reading, NSCopying>`      | Any object with both protocols                                             |
|  [02]   | `NSArray<Reading*>*`          | Typed reads. Storage both read and written is invariant                    |
|  [03]   | `__kindof Reading*`           | Narrows to a subclass without a check                                      |
|  [04]   | `NS_CLOSED_ENUM`              | Producers return these cases alone. `NS_ENUM` can grow                     |
|  [05]   | `NS_OPTIONS`                  | Independent bits. Cases that exclude each other are an enum                |
|  [06]   | `NS_ERROR_ENUM(domain, name)` | Codes tied to one error domain                                             |
|  [07]   | `NS_DESIGNATED_INITIALIZER`   | Initializer every other one of the class reaches                           |
|  [08]   | `NS_UNAVAILABLE`              | Refuses the call where the declaration is visible. Lookup still finds it   |
|  [09]   | `objc_direct`                 | Bound at link time, without an entry other code can find, override or send |
|  [10]   | `objc_subclassing_restricted` | No subclass                                                                |

- Return a class by its name from a factory that chooses between subclasses. `instancetype` promises the receiver's own
- Properties that are `readonly` still leak a mutable object they return. Copy on the way in and hand out an immutable one
- Key-value observing sees a setter. A change inside the returned array passes unseen
- Categories add methods and no storage. Associated objects need a stable key address, and a strong one can close a cycle

Swift reads nullability, errors and completions from the declaration:

```objectivec
typedef void (^RecordingReply)(NSData* _Nullable data, NSError* _Nullable error);

@protocol RecordingReader <NSObject>
- (void)readWithCompletionHandler:(RecordingReply)completion;
- (void)readWithReply:(RecordingReply)reply range:(NSRange)range NS_SWIFT_ASYNC(1) NS_SWIFT_ASYNC_NAME(read(range:));
@end
```

- Swift imports the first method as `read() async throws -> Data` by its name, and `NS_SWIFT_ASYNC(1)` finds the block of the second by position
- `reply(nil, nil)` breaks both, as Swift expects data without an error. Mark the parameter `_Nullable_result` where nothing is an answer
- `NS_SWIFT_SENDABLE` marks a block that crosses actors, `NS_SWIFT_SENDING` a value its sender gives up, and `NS_SWIFT_DISABLE_ASYNC` a repeated event
- `NS_SWIFT_MAIN_ACTOR` tells Swift where to call. Objective-C callers still have to be there

## [06]-[CONTRACTS]

Classes with private representations answer through operations that hide which one they have. Ask for the first run of equal samples in a range, and silence answers a million samples at once where packed storage answers one:
- Results stay independent of storage when a step satisfies `step(s, x, m + n) = step(step(s, x, m), x, n)`, as `total + x · length` does
- Weight a mean by run length and divide once. A mean of run values differs between representations
- Compare series by the shorter of their runs, and give equal objects equal hashes
- Test a range as `location <= count && length <= count - location`. `NSMaxRange` wraps
- Bound the total length once at construction, so no sum or byte length can overflow later

Composed tests declare what they read beside how they decide, so a source decodes those fields once:

```objcpp
struct Predicate {
    NSIndexSet* fields;
    BOOL (^matches)(double (^read)(NSUInteger));
};

auto fields_of(const std::same_as<Predicate> auto&... children) -> NSIndexSet* {
    NSMutableIndexSet* const fields = [NSMutableIndexSet indexSet];
    ([fields addIndexes:children.fields], ...);
    return [fields copy];
}

auto all(const std::same_as<Predicate> auto&... children) -> Predicate {
    return Predicate{fields_of(children...), [... test = children.matches](double (^read)(NSUInteger)) -> BOOL { return (... && test(read)); }};
}

auto any(const std::same_as<Predicate> auto&... children) -> Predicate {
    return Predicate{fields_of(children...), [... test = children.matches](double (^read)(NSUInteger)) -> BOOL { return (... || test(read)); }};
}
```

- Folds over `&&` and `||` stop at the first answer, where `test(read)...` as arguments would run every test
- Init-capture packs copy each block into the closure, so a child from a temporary survives
- Name the type in the return (`return Predicate{...}`), as Clang refuses a block in `return {...}` as one living on the stack
- With no children, `all()` accepts and `any()` refuses, and both read nothing
- Count demand in delivered values and test it before each pull. `take(n)` over a filter still advances the source after the last match
- Give every outcome a case: source ended, source malformed, caller stopped, limit reached

Data arriving in regions splits values anywhere. Carry the pending byte as an optional, since a pending zero is a value. Merge partial results as a count, a mean and a sum of squared distances, and divide at the end. Assemble unsigned bytes into a word in place of a typed load, which could be misaligned.

## [07]-[ERRORS]

Read the return value first. A call that succeeds leaves the error slot as it was, so an old failure can still sit there.

- Fill an `NSError**` only when it is not null, and only on failure
- ARC passes a temporary for the address of a strong local and copies it back after the call. An ivar's address has no such temporary
- Error slots belong to their call. A block that outlives it needs a result of its own
- `NSError` states an expected failure and `NSException` a broken contract, translated before it reaches C, `noexcept` C++ or Swift
- Keep the cause under `NSUnderlyingErrorKey` and add the operation and its input as the reason

[ARC](https://clang.llvm.org/docs/AutomaticReferenceCounting.html), [Blocks](https://clang.llvm.org/docs/BlockLanguageSpec.html), [Attributes](https://clang.llvm.org/docs/AttributeReference.html).
