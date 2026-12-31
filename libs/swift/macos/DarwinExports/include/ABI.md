# [DARWIN_EXPORTS_C_ABI]

Include [darwin_exports.h](darwin_exports.h) and link the matching `libDarwinExports.dylib` for arm64 macOS 27. `DarwinExportsABI` declares 16 functions and the `DarwinExports` dynamic product implements them. TypeScript reflects 14 signatures from the header and omits the 2 blocking recognition calls. Building the standalone package requires its Swift dependencies from the enclosing workspace.

Use the SDK types for images, strings, numbers and log severity. Descriptors use 32-bit `int`. Pointers, `size_t` and `uint64_t` occupy 64 bits. Recognition status, integer representation, log privacy and `os_log_type_t` occupy 8 bits each. Recognition status and integer representation have closed sets of values. Read the constants from the header. Swift imports the distinct request, observation and log pointers as `OpaquePointer`. Pair each handle with its own release function.

Keep the library handle and function wrappers alive through their last call. Detached work and queued callbacks can outlive request and observation release. Keep the dynamic library mapped for the process lifetime or load it with [`RTLD_NODELETE`](https://github.com/apple-oss-distributions/dyld/blob/main/dyld/DyldAPIs.cpp#L1344-L1356) from `dlfcn.h`. [Node closes libraries at environment teardown](https://github.com/nodejs/node/blob/5e24b8d0a6a93948739678df1acdb27ea04625ee/src/node_ffi.cc#L66-L86) even when a service keeps them open across calls.

## [01]-[RECOGNITION]

Both starts and both blocking calls borrow a `CGImageRef` and counted UTF-8 JSON until return. Supply a byte count that fits Swift `Int`, excluding any terminator. Keep that many bytes readable. Zero permits a null address. A count above `Int.max` produces `malformed` before Swift reads the buffer. Swift offers `Span<UInt8>` overloads that derive the count. Empty input, invalid UTF-8 and a raw NUL anywhere in the count produce a `malformed` reply. JSON strings can contain the escape `\u0000`.

### [01.1]-[RESULTS]

Use `darwin_vision_document_recognize` and `darwin_vision_text_recognize` on threads that can wait for completion. Both return a terminal status. With a live asynchronous request, `darwin_vision_request_copy_result` polls without waiting.

Pass fresh, uninitialized storage for one nullable `CFStringRef` to each blocking call and each poll. Every return [initializes](https://developer.apple.com/documentation/swift/unsafemutablepointer/initialize(to:)) that slot once. Swift callers use `UnsafeMutablePointer<CFString?>` and [move out](https://developer.apple.com/documentation/swift/unsafemutablepointer/move()) the value, including nil, before decoding or throwing. Swift initializes `var result: CFString?` to nil, which rules it out as fresh storage.

| [INDEX] | [STATUS]                       | [RESULT]                                     |
| :-----: | :----------------------------- | :------------------------------------------- |
|  [01]   | `darwin_vision_status_pending` | Null while recognition runs                  |
|  [02]   | `darwin_vision_status_ready`   | Retained JSON string with result or `$error` |
|  [03]   | `darwin_vision_status_failed`  | Null when both encoding attempts fail        |

Each ready return transfers one retain, even when calls return the same address. In C, balance each transfer with one `CFRelease`, including on a decoding failure. Swift ARC owns the moved value. Polling leaves the request and its stored reply intact.

### [01.2]-[COMPLETION]

Pass a writable `int` as `completion` to `darwin_vision_document_start` or `darwin_vision_text_start`. Pipe creation failure returns null, writes `-1` and sets `errno`. Read that thread’s `errno` immediately. Success transfers an owned request and an independently owned reader, even for malformed options. Descriptor 0 is valid. Both ends close on fork and exec.

Each start copies the options before returning. Detached work retains the image and owns the writer. Keep backing pixels alive until the image provider releases them. Completion writes no bytes. Publication precedes writer closure, so polling can see the result before EOF. EOF remains observable when the task finishes before the first read.

After EOF, copy the result once; a pending status violates the completion contract. On completion, failure or timeout, release both resources once:
- Close the raw reader if stream adoption fails. After adoption, only the stream closes it. Closing the reader leaves the job running
- Call `darwin_vision_request_close` outside any concurrent request use. It requests cancellation and leaves the reader open

Request release returns without waiting for Vision. Cancellation after the task chooses its reply can leave that reply unchanged.

### [01.3]-[OPTIONS]

Both operations accept `{"languages":[],"words":[]}` as their smallest request. Both arrays take strings. Empty language lists preserve Vision’s preferences without disabling automatic detection. Any unmatched language gives `unsupported` with each unmatched language’s `minimalIdentifier` in request order, including duplicates. Text recognition ignores custom words when language correction is off. Omitted or null optional fields select the request defaults. Decoding ignores unknown keys.

- `automaticallyDetectsLanguage` and `usesLanguageCorrection` take booleans
- `orientation` takes an EXIF value from 1 through 8 and defaults to upright
- `regionOfInterest` uses `x`, `y`, `width` and `height` in the oriented unit square, with positive dimensions and an upper-left origin
- `minimumTextHeightFraction` ranges from 0 through 1. Zero removes the height threshold
- `maximumCandidateCount` ranges from 1 through 10 per line. Text defaults to one candidate and documents use Vision’s default

Text alone accepts `level` as `Accurate` or `Fast`. Documents accept independent booleans. `detectsBarcodes` configures barcode detection and `detectsData` controls whether the reply includes data matches. Concrete values for the other operation’s option give `malformed`.

### [01.4]-[REPLIES]

Text recognition returns an array of [RecognizedLine](../../VisionRecognition/RecognizedLine.swift), empty when Vision finds none. Document recognition returns an object whose `documents` array holds [RecognizedDocument](../../VisionRecognition/RecognizedDocument.swift). JSON keys take the names of their public properties, and a nil property has no key.

- Points are `[x, y]` and bounds `[[x, y], [width, height]]`, in pixels from the full oriented image’s upper left, even for a smaller region
- Nonfinite geometry and scores have no key. Zero is a score. Words split from a line have no score of their own
- `payloadData` and `supplementalPayloadData` are base64, independent of the text beside them
- `symbology`, `supplementalCompositeType`, `alignment`, `markerType` and `direction` are Vision’s case names, as `qr` or `gs1TypeA`
- `detectedData` is `[]` for no matches. Setting `detectsData` to false omits it at every depth
- Each merged cell appears once. Its `rows` and `columns` are inclusive `[first, last]` ranges
- `unexpandedListIndices` gives zero-based positions in the container’s original list array for lists that repeat a branch already open above them
- `lists` keeps the remaining lists in order, so `[1]` marks a list left out between surrounding lists that stay

Failures encode `$error` with `_tag` set to `DarwinExportsError`, a `reason`, a string array `values` and a `message`. Preserve optional `recoverySuggestion` and JSON `cause`. Reasons are `malformed`, `unsupported`, `cancelled`, `vision` and `encoding`. If encoding the original reply fails, the task tries once to encode the error. Success gives a ready reply with reason `encoding`.

## [02]-[NOTIFICATIONS]

Use `darwin_notify_relay` as a `dispatch_function_t` event handler. It borrows a NUL-terminated name from its context during the call. Null context does nothing. Free a `strdup` copy on setup failure. On success, install `free` as the source finalizer before activation. Cancel and release the source when finished. Finalization frees the name after outstanding handlers return.

After the first registration, give libnotify its original descriptor with `NOTIFY_REUSE` for each additional name. Give a stream only a duplicate. Decode 4-byte tokens in network order and distinguish a truncated final token from an unknown token. Cancel each registration once. Posts can coalesce or disappear, so reread state on delivery.

Register the destination before calling `darwin_low_power_mode_observe`. Empty names and invalid UTF-8 give a null handle. Each observation copies the NUL-terminated name and posts when Foundation reports a power state change. Call `darwin_low_power_mode_read` after registration and on each wake. Release a live observation once with `darwin_low_power_mode_stop`. Exclude concurrent stops. Posts queued before stop can arrive afterward.

## [03]-[CORE_FOUNDATION_INTEGERS]

`darwin_cf_number_create_uint64` returns an owned `CFNumberRef` across the full unsigned 64-bit range. C callers release each result once with `CFRelease`. Swift ARC manages the retained return.

Distinguish `CFBoolean` by type ID before passing a borrowed `CFNumberRef` to `darwin_cf_number_read_integer`. Supply a writable `uint64_t` for `bits`. Integers through `Int64.max` return `darwin_cf_integer_representation_signed` with the signed bit pattern, including an unsigned creation of 42. Larger integers return `darwin_cf_integer_representation_unsigned` with the magnitude. Floating storage, even for 1.0, returns `darwin_cf_integer_representation_invalid` and leaves `bits` untouched. Keep integers outside JavaScript’s safe range as `bigint`.

## [04]-[UNIFIED_LOGGING]

`darwin_unified_log_open` borrows NUL-terminated UTF-8 subsystem and category strings. Empty strings are valid. Invalid UTF-8 returns null. Both `darwin_unified_log_is_enabled` and `darwin_unified_log_write` require a live nonnull log. Only `darwin_unified_log_close` accepts a null handle. Close each owned log once, outside any concurrent use.

Use the same log for enablement and writing. After lazy formatting, confirm the handle remains live. Both operations accept debug, info, default, error and fault. Default severity is zero. Other severities return false. Writing returns false for invalid UTF-8 or unknown privacy. Pass a NUL-terminated message with `darwin_unified_log_privacy_private` for native redaction or `darwin_unified_log_privacy_public` for disclosure. True means the writer accepted the arguments. macOS controls filtering and persistence.
