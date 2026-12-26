# [JAVASCRIPT]

Use JavaScript operations with explicit evaluation, ownership and host contracts. Use [functional JavaScript](../functional/JavaScript.md) to derive the data model, composition and demand of a program.

## [01]-[MODULES]

Each recorder packet begins with an unsigned network-order epoch nanosecond timestamp. Its channel determines the representation of the remaining reading. Keep the shared byte layout in `packet.js`. Supply a channel's byte reader and calibration at composition. A caller installs both once and uses the resulting function directly.

```js
// --- [VALUES] --------------------------------------------------------------------------

const timestampWidth = BigUint64Array.BYTES_PER_ELEMENT;

// --- [OPERATIONS] ----------------------------------------------------------------------

const packetReader = (read, { scale = 1, bias = 0, unit }) => bytes => {
    const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    return {
        at: view.getBigUint64(0),
        value: read(view, timestampWidth) * scale + bias,
        unit,
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { packetReader };
```

Use the input's offset and length to respect a sliced typed array or pooled Node buffer. `getBigUint64` reads a big-endian value by default and returns a bigint. Channel readers can specify their own byte order. The reader below consumes a little-endian signed 16-bit count. Each read throws when its width exceeds the supplied span. The view borrows storage during decoding and the returned record holds independent values. A format that preserves an exact counter needs an exact numeric contract through calibration. [DataView](https://tc39.es/ecma262/2026/#sec-dataview-objects)

Node entry `read-packet.js` binds the temperature channel and takes one path argument. Use a package with `"type": "module"` or use explicit `.mjs` filenames for both files.

```js
import { readFile } from 'node:fs/promises';

import { packetReader } from './packet.js';

// --- [COMPOSITION] ---------------------------------------------------------------------

const readTemperature = packetReader((view, offset) => view.getInt16(offset, true), {
    scale: 0.01,
    unit: '°C',
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const { at, value, unit } = readTemperature(await readFile(process.argv[2]));
process.stdout.write([at, value, unit].join('\t') + '\n');
```

`read-packet.js` reads and emits one tab-separated observation, and host error handling receives a read or decode failure. `readFile` owns acquisition and release for a filename. A relative CLI path resolves from the working directory. Relative ESM imports resolve from the importer. Use `new URL('./fixture.bin', import.meta.url)` for an asset belonging to the module. [Node ESM resolution](https://nodejs.org/api/esm.html#resolution-and-loading-algorithm) · [Node file reads](https://nodejs.org/api/fs.html#fspromisesreadfilepath-options)

Prefer one directly usable export per library file. Derive it from the caller's work. Both temperature and pressure packets use a timestamp followed by a channel-specific reading. `packetReader` gives them one call contract and one implementation for shared layout and calibration. New readers supply their byte representation directly. Keep those details together and private. Count the operations and decisions exposed to the consumer, including names reached through properties or imports. A useful reduction removes a decision, an intermediate representation or repeated work for the caller.

Put imports and required directives first. Place independent values before operations and private helpers with their consumer. Bind concrete dependencies under `[COMPOSITION]` and put execution and host-discovered functions in `[ENTRY_POINTS]`. Close a library file with its local export list. Executables export only what their host loader requires. Preserve declaration dependencies and observable initialization order. See [file organization](../FileOrganization.md).

## [02]-[EVALUATION]

Name values to share one evaluation or record a domain relationship. A lexical block limits bindings. A function supplies a call boundary and can capture configuration. An arrow expression returns its value, with parentheses around an object literal. An arrow captures its enclosing `this` and cannot act as a constructor. An ordinary function can receive `this` from its call site. A class groups behavior around instance identity, state or a protocol.

| [INDEX] | [FORM]                   | [EFFECT]                                        |
| :-----: | :----------------------- | :---------------------------------------------- |
|  [01]   | `const`                  | Initializes a lexical binding once              |
|  [02]   | `({ at, unit })`         | Returns a record from an arrow body             |
|  [03]   | `{ scale = 1 }`          | Defaults a destructured field on `undefined`    |
|  [04]   | `channel?.read?.(bytes)` | Skips nullish values and preserves the receiver |
|  [05]   | `options.rate ?? 1`      | Defaults only for `null` and `undefined`        |
|  [06]   | `{ rate, ...remaining }` | Copies remaining enumerable own fields          |
|  [07]   | `#state in value`        | Tests a private brand in its declaring class    |

Optional calls throw for a present noncallable member. Parentheses around an intermediate access end the optional chain. Destructuring defaults treat null as a value. Nullish coalescing also preserves valid zero, false and empty strings. Logical conjunction and disjunction coerce their left operand to decide demand and return an operand. Logical assignment can write through an accessor. Use Boolean operators to combine predicates about their subjects. Use a collection operation, arithmetic, an explicit missing value or a supplied function to express the corresponding domain decision. A Boolean-indexed table or short-circuit effect can preserve a procedural choice while obscuring what it decides.

Choose the form by the result. Projection produces one result per item. Selection finds a witness or retains the eligible items. Reduction produces a summary. An index resolves a known identity. Function application executes a choice supplied by the caller. Repeated classification inside those operations usually means the input still carries an undecoded choice. Move that choice to acquisition or composition. Preserve demand, evaluation count, receiver and cleanup when changing forms. [Expressions](https://tc39.es/ecma262/2026/#sec-ecmascript-language-expressions) · [Statements and declarations](https://tc39.es/ecma262/2026/#sec-ecmascript-language-statements-and-declarations)

Passing `channel.read` as a callback discards the member-call receiver. A closure `bytes => channel.read(bytes)` looks up the method when called. `channel.read.bind(channel)` captures the current method and receiver. A getter or proxy trap can run on each lookup. Binding an interchangeable provider once at subscription time fixes its configuration for that subscription. An array callback receives the item, index and array. Adapt a function that treats its second argument as an option, as in `texts.map(text => Number.parseInt(text, 10))`.

## [03]-[IDENTITY_AND_DISPATCH]

Object fields describe one entity. An object key coerces numeric `1` and string `'1'` to the same property. `Object.entries` reads enumerable own string-keyed properties. `Reflect.ownKeys` includes symbols and nonenumerable own keys. `Object.hasOwn` distinguishes a missing property from a present property holding `undefined`. Spread reads enumerable own values, can invoke source getters and shares nested references. `Object.assign` can also invoke a target setter. `Object.freeze` is shallow and does not freeze collection entries, private fields or objects reached through fields.

`Map` indexes identities with SameValueZero, equating signed zero and corresponding NaN values. Use `Object.is` when signed zero matters. A newly allocated tuple is its own map key. Index a composite identity through nested maps or an existing canonical object. Use `Array.isArray` and `Error.isError` for the corresponding brands across realms. `instanceof` follows prototype or custom `Symbol.hasInstance` behavior. A proxy forwarding a private method can fail when the method receives the proxy as `this`. [Objects](https://tc39.es/ecma262/2026/#sec-fundamental-objects) · [Keyed collections](https://tc39.es/ecma262/2026/#sec-keyed-collections)

Each packet in an interleaved feed already supplies a numeric channel ID. Map IDs to configured readers at the installation boundary. Keep unknown channels visible in the output when an operator needs to identify them.

```js
const decodePackets = (packets, readers) => Iterator.from(packets)
    .map(({ channel, bytes }) => ({ channel, reading: readers.get(channel)?.(bytes) }));
```

Every installed reader returns a measurement record, so an absent reading denotes an unknown channel. Decoder errors still throw. A dedicated channel feed can bind its reader before traversal and run it directly. For a configuration replacement, bind a new map at a batch boundary or resolve a new reader for the next subscription. When only a rate or unit differs, put those values in calibration data. A table of functions fits genuinely different formats. Keep protocol strings and integer codes at the input or output boundary.

`Map.getOrInsert` evaluates its proposed value before the call. `Map.getOrInsertComputed` calls a factory on a miss, treats stored `undefined` as present and stores the returned value even after a reentrant write to the key. The WeakMap methods have corresponding semantics for eligible weak keys. A cache of promises shares in-progress work and retains rejection until its owner replaces or deletes the entry. Key a weak cache by configuration identity only when a new configuration receives a new identity or has explicit invalidation. [Map insertion](https://tc39.es/ecma262/2026/#sec-map.prototype.getorinsertcomputed)

`Map` supplies the set-like `size`, `has` and `keys` members. `requested.intersection(readers)` returns the shared channel IDs in the order of the smaller input, with the receiver winning a size tie. Use a traversal of requested IDs with a membership predicate when request order is contractual. [Set operations](https://tc39.es/ecma262/2026/#sec-set.prototype.intersection)

## [04]-[SEQUENCES]

Arrays offer repeatable indexed access. An iterator holds one position. An iterable supplies a cursor on request and can return that same cursor. Use indexed access when a consumer needs arbitrary positions and a cursor when demand determines the stopping point.

```js
const recent = (newestFirst, channel, read, count) => Iterator.from(newestFirst)
    .filter(packet => packet.channel === channel)
    .take(count)
    .map(({ bytes }) => read(bytes))
    .toArray();
```

Supply packets in newest-first order. Only returned packets are decoded. Moving `take` ahead of `filter` bounds arrivals inspected. Searching an infinite source for a fixed number of matches can run indefinitely. A report on decoding failures needs a traversal that decodes every record in its stated scope.

- Array `map`, `filter` and `reduce` skip an index when no property supplies it
- Array `values`, `find` and `includes` read each index, yielding `undefined` at an absent index
- `Array.from(source, project)` builds a dense array in one traversal
- `toSorted`, `toReversed`, `toSpliced` and `with` build dense copies for consumers that preserve the original
- `new Map(entries)` retains the last duplicate value in the first position of its key. `Map.groupBy` retains every grouped value
- `Object.groupBy` groups by property key on a null-prototype record
- `Iterator.concat` opens successive sources on demand. `chunks(n)` can emit a short final group
- `windows(n)` emits complete overlapping groups. `'allow-partial'` can emit one undersized group for a short source
- Iterator `find`, `some`, `every` and `includes` close on decisive evidence. `join` consumes to text

Use joint iteration for positionally aligned columns. `Iterator.zip` yields tuples. `Iterator.zipKeyed` yields null-prototype records keyed by enumerable own properties of its input. An input property with value `undefined` is omitted. A selected property must supply an iterator or iterable object.

```js
const observations = (times, values) => Iterator.zipKeyed(
    { at: times, value: values },
    { mode: 'strict' },
);
```

| [INDEX] | [MODE]     | [END]                                                   |
| :-----: | :--------- | :------------------------------------------------------ |
|  [01]   | `shortest` | First exhausted source                                  |
|  [02]   | `strict`   | Common exhaustion or a throw on length disagreement     |
|  [03]   | `longest`  | Last exhausted source, earlier ends filled with padding |

Padding follows tuple positions or record keys and defaults to `undefined`. A pull can advance an earlier component before discovering that a later component ended. Strict zip detects unequal lengths when pulled that far. Drain it when equal length is part of the result's contract. For independently arriving records, derive correspondence from identity, revision or time. [Joint iteration](https://tc39.es/ecma262/multipage/control-abstraction-objects.html#sec-iterator.zip)

Calling `next()` manually can leave a cursor suspended. An early exit from a synchronous iteration statement closes its active iterator. An async iteration statement awaits each next record and awaits close on early exit. `yield*` delegates progression and forwards throws and closes through the active protocol. When an asynchronous producer owns cleanup, expose an async iterator. A synchronous iterator producing rejected promises can fail during async-from-sync adaptation before the caller's iteration body runs. [Iterator closing](https://tc39.es/ecma262/2026/#sec-iteratorclose) · [Async iteration](https://tc39.es/ecma262/2026/#sec-for-in-and-for-of-statements)

## [05]-[BYTES_AND_NUMBERS]

Use binary64 `Number` for ordinary measurements and safe integer quantities. Use `BigInt` for exact counters and epoch nanoseconds. Bigint division truncates toward zero. `BigInt.asIntN` and `BigInt.asUintN` express fixed-width wraparound. Sort comparators return numbers. `Number(left - right)` preserves the sign of a bigint difference even when the magnitude converts to infinity. For measurements, decide how NaN and signed zero order before sorting. A comparator result of NaN is treated as zero.

`Math.hypot` computes a norm without exposing the intermediate squares to the caller. `Math.sumPrecise` sums supplied number terms with one final rounding for a finite sum. An empty input returns negative zero. Infinity of both signs yields NaN. Keep exact monetary values in a representation with exact arithmetic and an explicit rounding policy. Accurate summation cannot recover rounding in earlier products. [Numbers and math](https://tc39.es/ecma262/2026/#sec-numbers-and-dates)

Typed arrays are views that borrow their buffers. `subarray` aliases memory. A retained small slice can keep the backing allocation alive. Copy a span that escapes a loan, or transfer an owned buffer to its next owner. A producer that reuses storage must finish borrowed reads before writing new contents into that storage.

- `ArrayBuffer.resize` retains buffer identity. Length-tracking views follow the extent. Fixed views can go out of bounds and recover on regrowth
- `transfer` and `transferToFixedLength` detach the original and affect every view of its storage
- `Uint8Array.fromHex` and `fromBase64` allocate. `setFromHex` and `setFromBase64` write into supplied storage
- Streaming Base64 advances input by `read` and output by `written`. `lastChunkHandling: 'stop-before-partial'` leaves an incomplete group unread

Ordinary JSON decoding can round integer tokens before a reviver sees their numeric values. A reviver's `context.source` supplies the original primitive token. `JSON.rawJSON` writes a primitive token with the chosen spelling. Exchange decimal strings when a receiver uses ordinary binary64 JSON decoding.

```js
const decodeCounter = text => JSON.parse(text, (_key, _value, { source }) => BigInt(source));

const encodeCounter = counter => JSON.stringify(JSON.rawJSON(counter.toString()));
```

These operations exchange a JSON document containing one decimal integer token. In a structured document, target the intended field and account for descendants reaching the reviver before their containing record. A primitive source token is available for an unmodified value. [JSON parsing and serialization](https://tc39.es/ecma262/2026/#sec-json-object)

## [06]-[TEXT_AND_TIME]

Choose the unit before taking a prefix or publishing offsets. Strings index UTF-16 code units. String iteration yields code points. `Intl.Segmenter` yields grapheme, word or sentence boundaries with UTF-16 offsets in the original string. `Intl.Collator` compares display strings under a locale. Machine identity needs its own equality contract. Normalization can change string offsets.

```js
const excerpt = (text, segmenter, count) => Iterator.from(segmenter.segment(text))
    .take(count)
    .map(({ segment }) => segment)
    .join('');
```

`TextEncoder.encodeInto` reports code units read and bytes written. `TextDecoder` with `{ stream: true }` preserves incomplete characters across pieces. Flush with a final decode. Select `{ fatal: true }` when malformed bytes must throw. Text codecs come from the host. Language strings and regular expressions come from the engine. [Segmentation](https://tc39.es/ecma402/#segmenter-objects) · [Encoding](https://encoding.spec.whatwg.org/)

Use `RegExp.escape` to interpolate literal text into a pattern. The `d` flag reports capture indices. The `v` flag supports Unicode set operations and properties of strings. `matchAll` normally clones the global expression and starts from its current `lastIndex`. Sticky `y` requires a match at the current position, while global scanning can skip unmatched input. A cursor over tokens needs an explicit progression contract for empty matches.

Record an instant for each observation. Project it to a date using the reporting zone. For a scheduled time, resolve local calendar fields with a named zone and a rule for gaps and repeated times.

```js
const reportDate = (instant, zone) => instant.toZonedDateTimeISO(zone).toPlainDate();

const scheduledOpening = (date, time, zone) => date.toPlainDateTime(time)
    .toZonedDateTime(zone, { disambiguation: 'reject' });
```

Construct the instant with `Temporal.Instant.fromEpochNanoseconds(at)`. Persist that instant for observations. Persist local fields and a named zone for recurrence. On a zoned date-time, adding one calendar day follows local wall time. Adding 24 hours advances elapsed time, which can land at a different local time across a clock change. Resolve each recurring occurrence from its designated local fields. Use a host monotonic clock for elapsed execution. [Temporal](https://tc39.es/proposal-temporal/docs/)

## [07]-[ASYNC_EXECUTION]

Calling an async function starts its body and returns a promise. A callable delays the start until invoked. `Promise.try(work, value)` calls work synchronously and exposes its return or throw as a promise. `Promise.resolve(work(value))` evaluates the call before the promise method runs. A rejection reaches a surrounding exception handler when the code awaits it inside the handler's scope.

| [INDEX] | [OPERATION]             | [SETTLEMENT]                                      |
| :-----: | :---------------------- | :------------------------------------------------ |
|  [01]   | `Promise.all`           | Values in input order or first rejection          |
|  [02]   | `Promise.allSettled`    | All outcomes in input order                       |
|  [03]   | `Promise.any`           | First fulfillment or aggregate rejection          |
|  [04]   | `Promise.race`          | First settlement, pending for empty input         |
|  [05]   | `Promise.withResolvers` | One promise and its external settlement functions |

Promise joins observe work. To limit admission, choose when to call the functions that start it. `Array.fromAsync` awaits each mapped result before asking for another item. For a stable dense array of paths and a positive group width, launch one group at a time and retain every outcome.

```js
const collect = (paths, width, read) => Array.fromAsync(
    paths.keys().filter(index => index % width === 0),
    start => Promise.allSettled(
        paths.slice(start, start + width).map(path => Promise.try(read, path)),
    ),
).then(groups => groups.flat());
```

On a host with iterator chunking, `paths.values().chunks(width)` supplies groups directly to `Array.fromAsync`. Each group admits at most `width` reads. It settles after all of its work finishes and keeps the input order. A slow read delays the next group even after its peers finish. An admission queue can start another job on each completion. To stream in input order, bound how much work runs ahead of the oldest unreturned result. Otherwise a slow first result can cause unbounded retention of later results. See [bounded admission](../functional/JavaScript.md#081-admission) for a shared cursor. Native promise combinators create no CPU parallelism in one isolate. Supply workers when the work must run on more than one CPU.

Racing with a deadline ends the caller's wait. Pass cancellation to operations that honor a signal. Supporting hosts compose signals using `AbortSignal.any` and supply deadlines through `AbortSignal.timeout`. Stop admission and await active cleanup when failure terminates a group borrowing shared resources. A sequence of fulfilled-promise continuations schedules more microtasks. Use a host scheduling operation when work must yield for I/O or timers. [Promise operations](https://tc39.es/ecma262/2026/#sec-promise-objects) · [DOM cancellation](https://dom.spec.whatwg.org/#aborting-ongoing-activities)

## [08]-[OWNERSHIP]

Match a resource's scope to its last use. `using` registers a synchronous disposer through `Symbol.dispose`. `await using` uses `Symbol.asyncDispose` and falls back to `Symbol.dispose`. The `await` before the acquisition expression awaits the operation that opens the resource. A nullish initializer registers no resource, and disposal runs in reverse registration order.

```js
import { open } from 'node:fs/promises';

const withFile = async (path, use) => {
    await using file = await open(path);
    return await use(file);
};

const chunksFrom = async function* (path) {
    await using file = await open(path);
    yield* file.readableWebStream();
};
```

Use `withFile` when a consumer returns a value that can outlive the file. Await its result in the scope to keep the file open through settlement. Returning the pending promise without the inner await can start disposal while the operation still uses the file. Use `chunksFrom` when the caller chooses how much data to pull. The generator opens on first demand and delegates to a byte stream. The stream's iterator cancels on early return by default, and the generator disposes its own file. Each generator call provides its own cursor and file lifetime. [FileHandle byte stream](https://nodejs.org/api/fs.html#filehandlereadablewebstreamoptions) · [ReadableStream iteration](https://streams.spec.whatwg.org/#rs-asynciterator)

Async disposers return their cleanup promises. A fallback synchronous disposer must finish cleanup before returning. When it throws during a prior error, disposal preserves both as `SuppressedError`, with the cleanup error in `error` and the earlier error in `suppressed`. A throw in a manual finalizer replaces the previous abrupt completion. `DisposableStack` and `AsyncDisposableStack` own variable numbers of resources. Register a resource with `use`, a value and disposer with `adopt`, or a release action with `defer`. `move` transfers responsibility to a new stack. [Explicit resource management](https://tc39.es/proposal-explicit-resource-management/)

Transfer an owned ArrayBuffer when handing its storage to a worker. The sender's buffer detaches. Shared memory needs a synchronization contract for its state and data. `Atomics.waitAsync` provides an immediate status or a promise under its `async` discriminator. Read shared state again after notification before acting on it. [Shared memory operations](https://tc39.es/ecma262/2026/#sec-atomics-object)

## [09]-[LOADING]

Static ESM imports link live bindings. Cycles can read a binding before initialization. Give the shared operation an owner or supply it at composition. Top-level await delays evaluation for dependent modules. Use it where execution belongs to an entry or initialization belongs to every dependent. Keep optional or repeated I/O inside callable operations. [ECMAScript modules](https://tc39.es/ecma262/2026/#sec-modules)

| [INDEX] | [FORM]                    | [RESULT]                                                |
| :-----: | :------------------------ | :------------------------------------------------------ |
|  [01]   | Static import             | Binding linked before evaluation                        |
|  [02]   | `await import(specifier)` | Selected namespace after evaluation                     |
|  [03]   | `with { type: 'json' }`   | JSON default export from a supporting loader            |
|  [04]   | `with { type: 'text' }`   | Text default export from a supporting loader            |
|  [05]   | Source-phase import       | Compiled Wasm module in a supporting loader             |
|  [06]   | Deferred namespace import | Static linking with deferred evaluation where supported |

Node ESM requires extensions on relative imports. Declare module mode and expose supported package entries through `exports`. Resolved URLs include query and fragment in module identity, so distinct URLs can initialize separate instances. CommonJS `require(esm)` needs a synchronously evaluable graph. Top-level await in a reachable dependency changes that contract. [Node packages](https://nodejs.org/api/packages.html#package-entry-points) · [Node ESM](https://nodejs.org/api/esm.html)

Node supports static `import source module from './kernel.wasm'` and dynamic `import.source(specifier)` to obtain a compiled `WebAssembly.Module`. The caller can instantiate it with actual imports. The deferred import grammar links a module namespace in a supporting engine. A namespace property read can trigger evaluation of a synchronous dependency, and asynchronous descendants follow separate evaluation rules. Dynamic import selects a dependency at runtime and waits for its evaluation. [Wasm source imports](https://nodejs.org/api/esm.html#wasm-source-phase-imports) · [Deferred import evaluation](https://github.com/tc39/proposal-defer-import-eval)

## [10]-[STANDARDS_AND_HOSTS]

ECMA-262 defines syntax and core APIs, while ECMA-402 defines internationalization. An engine implements those APIs and chooses default features. A loader controls parse goal, module resolution and supported import types. A build emitter transforms selected syntax. An API polyfill adds callable behavior after parsing. Syntax must parse before a runtime capability selection can run. [ECMAScript 2026](https://tc39.es/ecma262/2026/) · [ECMAScript 2027 draft](https://tc39.es/ecma262/) · [ECMA-402](https://tc39.es/ecma402/) · [Finished proposals](https://github.com/tc39/proposals/blob/main/finished-proposals.md)

| [INDEX] | [STATUS]   | [FEATURES]                                                      |
| :-----: | :--------- | :-------------------------------------------------------------- |
|  [01]   | ES2026     | `Iterator.concat`, `Array.fromAsync`, Map and WeakMap insertion |
|  [02]   | ES2026     | Precise sum, Error brand, byte codecs, JSON source access       |
|  [03]   | 2027 draft | Temporal, resource disposal, joint iteration                    |
|  [04]   | 2027 draft | Iterator chunks, windows, includes and join, `Atomics.pause`    |
|  [05]   | 2027 draft | Dynamic code brand checks                                       |

Import Text reached Stage 4 in November 2026. Hosts determine which module types they load. Dynamic code brand checks let a host recognize a code-bearing object through `HostGetCodeForEval` and receive original arguments alongside source text when deciding whether to compile. Use a bound function or a module entry for application dispatch. [Import Text](https://github.com/tc39/proposal-import-text) · [Dynamic compilation](https://tc39.es/ecma262/multipage/global-object.html#sec-hostgetcodeforeval)

### [10.1]-[NODE]

Node `27.0.0-alpha.0.5.0` uses V8 15.6. The stock alpha has Temporal, explicit resource management, `Iterator.concat`, joint iteration, iterator `includes` and iterator `join`. Iterator `chunks` and `windows` are absent. Node accepts text import attributes by default and emits an experimental warning when loading text. [Node release index](https://nodejs.org/download/release/index.json) · [Node 27 alpha and V8](https://nodejs.org/en/blog/release/v27.0.0-alpha.0.0.0#v8-156) · [Node text imports](https://nodejs.org/en/blog/release/v27.0.0-alpha.0.3.0)

| [INDEX] | [V8_OPTION]                     | [CAPABILITY]                |
| :-----: | :------------------------------ | :-------------------------- |
|  [01]   | `--js-defer-import-eval`        | Deferred module evaluation  |
|  [02]   | `--js-immutable-arraybuffer`    | Immutable buffer operations |
|  [03]   | `--js-regexp-buffer-boundaries` | Absolute input assertions   |

Select an experimental option in the launch command for the program that needs it. Immutable buffer proposals distinguish copying a range with `sliceToImmutable` from detaching the source with `transferToImmutable`. RegExp `\A` and `\z` in Unicode-aware mode delimit absolute input boundaries even under multiline matching. `\Z` also matches before a terminal line break. Use the proposal revision implemented by that engine. [Immutable buffers](https://github.com/tc39/proposal-immutable-arraybuffer) · [RegExp buffer boundaries](https://tc39.es/proposal-regexp-buffer-boundaries/)

### [10.2]-[JXA]

JavaScript for Automation runs JavaScriptCore through macOS Open Scripting Architecture. `osascript -l JavaScript` loads a classic script and calls its global `run(argv)`. `Application` resolves app terms through scripting dictionaries and sends Apple events. Foundation is available through `ObjC` and `$`. Node and browser hosts each provide their own globals and loaders. [Apple JXA host and bridge](https://developer.apple.com/library/archive/releasenotes/InterapplicationCommunication/RN-JavaScriptForAutomation/Articles/OSX10-10.html)

Observations below apply to the `osascript` shipped with macOS 27.2.1 (26B131), JavaScriptCore 22625.2.8.11.9. Set a JavaScriptCore option in the environment of the process that starts the engine.

| [INDEX] | [CONFIGURATION]                          | [CAPABILITY]                                            |
| :-----: | :--------------------------------------- | :------------------------------------------------------ |
|  [01]   | Default JXA                              | Iterator helpers and concat, set algebra, map insertion |
|  [02]   | Default JXA                              | Precise sum and JSON source access                      |
|  [03]   | `JSC_useTemporal=true`                   | Temporal                                                |
|  [04]   | `JSC_useExplicitResourceManagement=true` | Disposal grammar and APIs                               |
|  [05]   | `JSC_useIteratorChunking=true`           | `chunks` and `windows`                                  |
|  [06]   | `JSC_useIteratorIncludes=true`           | Iterator `includes`                                     |
|  [07]   | `JSC_useIteratorJoin=true`               | Iterator `join`                                         |
|  [08]   | Targeted polyfills                       | `Iterator.zip` and `Iterator.zipKeyed`                  |

`JSC_dumpOptions=3` lists options available in the installed engine. These switches belong to JavaScriptCore's diagnostic interface and can change with an OS update. That build rejects `JSC_useJointIteration`. WebKit source option tables describe their own revision, and Safari preferences configure the browser host. A classic JXA bundle can use a targeted polyfill for absent APIs. Use the selected native API or a consistent local implementation for each Temporal value passed between operations. [JavaScriptCore options](https://docs.webkit.org/Build%20%26%20Debug/Logging.html) · [WebKit preferences](https://github.com/WebKit/WebKit/blob/main/Source/WTF/Scripts/Preferences/UnifiedWebPreferences.yaml)

### [10.3]-[MAC_REPORT]

Build `report.js` as a classic bundle. It receives JSON columns containing aligned observations and a reporting zone. Nanoseconds arrive as decimal strings to preserve their digits. Canonicalize sensor names through Foundation when equivalent Unicode spellings designate one sensor. Unwrap the result before using it as a JavaScript string. [NSString normalization](https://developer.apple.com/documentation/foundation/nsstring/precomposedstringwithcanonicalmapping) · [Core-js joint iteration](https://core-js.io/docs/features/proposals/joint-iteration) · [Temporal polyfill](https://github.com/js-temporal/temporal-polyfill)

```js
import 'core-js/modules/es.iterator.zip-keyed.js';
import { Temporal } from '@js-temporal/polyfill';

// --- [OPERATIONS] ----------------------------------------------------------------------

const sensorName = text => ObjC.unwrap($(text).precomposedStringWithCanonicalMapping);

const dailyReadings = ({ times, names, values }, zone) => Iterator.zipKeyed(
    { at: times, name: names, value: values },
    { mode: 'strict' },
).map(({ at, name, value }) => ({
    date: Temporal.Instant.fromEpochNanoseconds(BigInt(at)).toZonedDateTimeISO(zone).toPlainDate().toString(),
    sensor: sensorName(name),
    value,
})).toArray();

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const report = ([input, zone]) => JSON.stringify(dailyReadings(JSON.parse(input), zone));

// --- [EXPORTS] -------------------------------------------------------------------------

export { report };
```

`$(text)` boxes a string as `NSString`. JXA sends a zero-argument selector by property access. Selectors with arguments use camel-cased names formed from selector parts. `ObjC.unwrap` converts the native string, and `ObjC.deepUnwrap` recursively converts collections. A boxed native nil exposes `isNil()`. For an `NSError **` argument, create `const error = $()` for the call. Read `error.localizedDescription?.js` on failure. The return value determines success. On this host a failed URL reachability query and a malformed property list both returned diagnostics with a boxed nil. Reading those out arguments through `Ref()[0]` terminated the process. [Apple bridge calls and values](https://developer.apple.com/library/archive/releasenotes/InterapplicationCommunication/RN-JavaScriptForAutomation/Articles/OSX10-10.html)

Install `core-js`, `@js-temporal/polyfill` and `esbuild` in the package containing `report.js`. Build with the newest syntax target accepted by the installed JXA. The selected JXA accepts the ESNext output of this bundle.

```bash
pnpm exec esbuild report.js --bundle --format=iife --global-name=observations \
    --platform=neutral --main-fields=module,main --target=esnext \
    --footer:js='function run(argv) { return observations.report(argv); }' --outfile=report.jxa.js
/usr/bin/osascript -l JavaScript report.jxa.js \
    '{"times":["0","28800000000000"],"names":["Cafe\u0301","Café"],"values":[12,14]}' America/Los_Angeles
```

Output is `[{"date":"1969-12-31","sensor":"Café","value":12},{"date":"1970-01-01","sensor":"Café","value":14}]`. The bundle exposes one operation for the footer's global OSA entry. Draining the strict zip gives length errors a chance to reach the host before JSON serialization. To use native Temporal, omit its import, rebuild and launch with `JSC_useTemporal=true`. Keep the joint-iteration polyfill in that bundle. esbuild's target selects syntax transformations and the imports supply APIs. [esbuild output format](https://esbuild.github.io/api/#format) · [esbuild target](https://esbuild.github.io/api/#target)

## [11]-[PERFORMANCE]

Trace each input through the caller's complete operation. `recent` compares a channel per visited packet and reads a timestamp and value per returned sample. It allocates a result array and avoids an intermediate array of matches. On a dedicated subscription the bound reader removes a lookup per packet. An Objective-C bridge call per sensor name or an Apple event per item can dominate the JavaScript work. Normalize once per distinct label when a batch owns a stable set of labels.

Count buffer copies, retained allocations, callbacks, record creation and host calls. Keep fields in consistent order for a shared record contract. Let distinct outcomes have the shapes their consumers use. A dense array serves positional records, and typed columns can serve repeated contiguous field reads. A DataView remains useful for mixed-width and explicit-endian fields. Evaluate copying and borrowing through the last consumer, including retention of a large backing buffer by a small view.

Separate startup, warm-up, steady-state work and retained memory on the deployed host. A small eager transformation can outperform a lazy chain when callback costs exceed the intermediate allocation. Compare with realistic input sizes, match positions and output demand. V8 15.6 uses stable PowerSort for large arrays. Comparator cost and correctness remain part of the program. [V8 15.6 behavior](https://nodejs.org/en/blog/release/v27.0.0-alpha.0.0.0#v8-156)
