# [DARWIN_EXPORTS_C_ABI]

Include [darwin_exports.h](darwin_exports.h) and link the matching `libDarwinExports.dylib` for arm64 macOS 27. SwiftPM clients depend on the `DarwinExports` dynamic product and the `DarwinExportsABI` header product. Import `DarwinExportsABI` to call the functions. Source builds use the enclosing Swift workspace.

Read constants from the header. Descriptors use 32-bit `int`. Pointers, `size_t` and `uint64_t` occupy 64 bits. Recognition status and integer representation are closed 8-bit enums. Privacy is an open 8-bit enum. Severity uses 8-bit `os_log_type_t`.

Swift imports the distinct request, observation and log pointers as `OpaquePointer`. After all concurrent uses finish, call the matching close or stop function once per acquired handle. These functions ignore null. All other handle arguments require a live handle of the declared kind.

Keep foreign function wrappers alive through their last call. Workers and callbacks can outlive handle release. Keep the library mapped for the process lifetime, for example with [`RTLD_NODELETE`](https://github.com/apple-oss-distributions/dyld/blob/main/dyld/DyldAPIs.cpp#L1344-L1356) on `dlopen`. Some hosts, including [Node](https://github.com/nodejs/node/blob/5e24b8d0a6a93948739678df1acdb27ea04625ee/src/node_ffi.cc#L66-L86), close libraries at environment teardown.

## [01]-[RECOGNITION]

Calls borrow a `CGImageRef` and `options_count` readable bytes of UTF-8 JSON until return. Exclude any terminator. Only zero length permits a null address. Swift’s `Span<UInt8>` overloads derive the count. Empty input, invalid UTF-8 and raw NUL bytes give `malformed`. Counts above `Int.max` give the same error before any buffer read. JSON strings can contain `\u0000`.

### [01.1]-[REQUESTS]

On an event loop or Swift’s cooperative executor, use `darwin_vision_text_start` or `darwin_vision_document_start` and observe the reader asynchronously. The corresponding `darwin_vision_text_recognize` and `darwin_vision_document_recognize` calls block until a terminal status.

Pass a writable `int` as `completion` to either start function. If pipe creation fails, start returns null, writes `-1` and sets `errno` before decoding any options. Read `errno` immediately on the calling thread. Success returns an owned request and writes an independently owned read descriptor even for malformed options. Descriptor zero is valid. Both ends use `FD_CLOFORK` and `FD_CLOEXEC`.

Each start copies the options and retains the image for the worker. Keep backing pixels valid until the image provider releases them, even after request close or EOF.

Poll a live request or wait for EOF. The worker publishes the reply before closing the writer. The pipe carries no bytes. Polls can see a terminal status before EOF and must see it afterward. EOF persists even if work finishes before the first read.

`darwin_vision_request_cancel` requests cooperative cancellation without releasing either resource. Repeated calls leave the request usable. Cancellation can produce a `cancelled` reply or leave an already chosen reply intact.

On completion, failure or timeout, release both resources. `darwin_vision_request_close` requests cancellation and releases the handle without waiting for Vision or closing the reader. Close the reader once, including on failed stream adoption. After adoption, only the stream closes it. Closing the reader leaves recognition running.

### [01.2]-[RESULTS]

Both copy functions poll without waiting or consuming the stored reply. Blocking calls and `darwin_vision_request_copy_result` write a `CFStringRef`. `darwin_vision_request_copy_data` writes the same JSON as UTF-8 bytes in a `CFDataRef` without a terminator. Read `CFDataGetLength(data)` bytes from `CFDataGetBytePtr(data)` while holding the data reference. Copy bytes that must outlive it.

Pass a nonnull pointer to fresh, uninitialized storage for one nullable result. Each return initializes the slot once.

| [INDEX] | [STATUS]                       | [RESULT]                                    |
| :-----: | :----------------------------- | :------------------------------------------ |
|  [01]   | `darwin_vision_status_pending` | Null on a poll before publication           |
|  [02]   | `darwin_vision_status_ready`   | Retained JSON with a result or `$error`     |
|  [03]   | `darwin_vision_status_failed`  | Null when both encoding attempts fail       |

Each ready return transfers one retain, even when copies share an address. Results survive request close. In C and Objective-C, balance every retain with `CFRelease` or transfer ownership to ARC, including on decode failure.

In Swift, use `withUnsafeTemporaryAllocation` for one `CFString?` or `CFData?` slot. An optional local variable already contains nil. Call [`move()`](https://developer.apple.com/documentation/swift/unsafemutablepointer/move()) on the allocated pointer before decoding or throwing, even for nil. ARC owns the moved value.

### [01.3]-[OPTIONS]

Both operations require string arrays `languages` and `words`, as in `{"languages":[],"words":[]}`. Omit optional keys or pass `null` to keep defaults. Explicit values override defaults, including `false` and zero where allowed. Unknown keys have no effect. Wrong types, invalid ranges and nonnull options for the other operation give `malformed`.

Text alone accepts `level` as `Accurate` or `Fast`. Its value determines the supported languages before matching. Both modes prefer exact matches, then equivalent languages, then regional variants with the same language code and script. Distinct matches keep preference order. Empty `languages` preserves Vision’s preferences. Boolean `automaticallyDetectsLanguage` controls detection independently. Custom `words` take precedence over the standard lexicon. Setting `usesLanguageCorrection` to `false` disables them.

- `orientation` takes an EXIF integer from 1 through 8 and defaults to upright
- `regionOfInterest` takes `x`, `y`, `width` and `height` inside the oriented unit square with positive dimensions and an upper-left origin
- `minimumTextHeightFraction` ranges from 0 through 1 of image height. The decoder checks this range before rounding to Vision’s `Float`. Zero removes the threshold
- `maximumCandidateCount` takes an integer from 1 through 10 per line. The limit includes the best reading

Vision defaults to a minimum height of 1/32 for [text](https://developer.apple.com/documentation/vision/recognizetextrequest/minimumtextheightfraction) and [documents](https://developer.apple.com/documentation/vision/recognizedocumentsrequest/textrecognitionoptions-swift.struct/minimumtextheightfraction). Text requests one reading by default. Documents inherit [Vision’s default of three](https://developer.apple.com/documentation/vision/recognizedocumentsrequest/textrecognitionoptions-swift.struct/maximumcandidatecount).

Documents alone accept barcode and data options. To scan only QR codes, pass `{"languages":[],"words":[],"detectsBarcodes":true,"barcodeSymbologies":["qr"]}`.

- [`detectsBarcodes`](https://developer.apple.com/documentation/vision/recognizedocumentsrequest/barcodedetectionoptions-swift.struct/enabled) defaults to `false`. Selecting formats or combining codes leaves that setting unchanged
- `barcodeSymbologies` accepts an array of exact reply `symbology` names, such as `qr`, `code128` and `dataMatrix`. Omission, `null` and `[]` keep [all supported formats](https://developer.apple.com/documentation/vision/recognizedocumentsrequest/barcodedetectionoptions-swift.struct/symbologies)
- [`coalesceCompositeSymbologies`](https://developer.apple.com/documentation/vision/recognizedocumentsrequest/barcodedetectionoptions-swift.struct/coalescecompositesymbologies) defaults to `false`. Set it to `true` to combine related codes
- `detectsData` defaults to `true`. Set it to `false` to skip reading Vision’s [detected data](https://developer.apple.com/documentation/vision/documentobservation/container/text-swift.struct/detecteddata) and omit `detectedData` at every depth

Text rejects even an empty `barcodeSymbologies` array as `malformed`. Documents match names against `BarcodeSymbology.wireName` even when detection is off. Selection keeps each format once in the order Vision lists it.

Unmatched languages and barcode names give `unsupported`. Identified languages use `minimalIdentifier`. Missing or unidentified codes keep the supplied tag, such as `und`. Languages precede barcode names. Each group preserves input order and duplicates. Nonempty names share one display string in `values`, as in `["und, tlh, xyz, xyz"]`.

### [01.4]-[REPLIES]

Text returns an array of [lines](../../VisionRecognition/RecognizedLine.swift). Each line gives its best reading in `text`, with `words`, other candidate readings in `alternatives`, language tags in `languages` and `isTitle`. Vision can also supply `direction` and `shouldWrapToNextLine`.

Document replies hold an array of [recognized documents](../../VisionRecognition/RecognizedDocument.swift) under `documents`. Each document has `text`, optional `title` and arrays of `paragraphs`, `barcodes`, `lists` and `tables`. A body, title or paragraph has a `transcript` and `lines`. A list item or table cell nests its document under `content`.

Both operations return empty arrays for no matches. Absent values and nonfinite geometry or scores have no key.

- Points `[x, y]` and bounds `[[x, y], [width, height]]` use pixels from the full oriented image’s upper left, even for a smaller region
- A `quad` has `upperLeft`, `upperRight`, `lowerLeft` and `lowerRight` points. Zero is a valid `confidence`. Words split from a line have no score of their own
- With data detection enabled, `detectedData` is `[]` for no matches. Each match has `details` and optional `text` and `bounds`
- `direction`, `alignment`, `markerType`, `symbology` and `supplementalCompositeType` use Vision case names such as `rightToLeft` and `gs1TypeA`
- Barcode `payloadData` and `supplementalPayloadData` use base64 independently of `payloadText` and `supplementalPayloadText`. Each barcode carries `isGS1DataCarrier` and `isColorInverted`
- Each merged cell appears once. Its `rows` and `columns` are inclusive `[first, last]` ranges
- `unexpandedListIndices` gives original zero-based positions of lists that repeat an ancestor. Remaining lists retain their order

Failures appear under `$error` with `_tag` set to `DarwinExportsError`, a `reason`, a string array `values` and a `message`. Preserve optional `recoverySuggestion` and JSON `cause`. Branch on `reason` (`malformed`, `unsupported`, `cancelled`, `vision` or `encoding`). If encoding the original reply fails, the worker tries once to encode the error. A successful retry gives a ready reply with reason `encoding`.

## [02]-[NOTIFICATIONS]

Use `darwin_notify_relay` as a `dispatch_function_t` event handler. It borrows a NUL-terminated UTF-8 name in `char` storage from the context. Null context does nothing. Both the relay and the power observer log a failed `notify_post` status without the name.

Keep the name valid through the last handler. Free a `strdup` copy on source creation failure. Otherwise install the copy as context and `free` as finalizer before activation. Retain the source while observing. Cancel it when finished and release your reference. Finalization frees the name after outstanding handlers return.

Register the destination before calling `darwin_low_power_mode_observe`. It copies the NUL-terminated name and returns null for an empty name or invalid UTF-8. Foundation power changes trigger posts. Posts can coalesce or disappear, so call `darwin_low_power_mode_read` after starting observation and on each wake. Scheduled callbacks can still post after `darwin_low_power_mode_stop` returns.

With `notify_register_file_descriptor`, reuse the original descriptor with `NOTIFY_REUSE` for additional names. Give an owning stream only a duplicate. Read complete 4-byte tokens in network order across read boundaries. A partial token at EOF means truncated input. Cancel each registration once with `notify_cancel`. Libnotify closes the original after the last cancellation.

## [03]-[CORE_FOUNDATION_INTEGERS]

`darwin_cf_number_create_uint64` returns a retained `CFNumberRef` across the full unsigned 64-bit range. Release it once with `CFRelease` in C. Swift ARC manages this return.

`darwin_cf_number_read_integer` borrows a `CFNumberRef` and writes a `uint64_t` only for an exact conversion. Integers from `INT64_MIN` through `INT64_MAX` return `darwin_cf_integer_representation_signed` with two’s complement bits, even for unsigned 42. Larger integers through `UINT64_MAX` return `darwin_cf_integer_representation_unsigned` with the magnitude.

Booleans, floating storage (even `1.0`) and out-of-range integers return `darwin_cf_integer_representation_invalid` and leave `bits` untouched. Read a floating value only for a number that passes `CFNumberIsFloatType`. Preserve integers outside JavaScript’s safe range as `bigint`.

## [04]-[UNIFIED_LOGGING]

`darwin_unified_log_open` borrows NUL-terminated UTF-8 subsystem and category strings. Empty strings are valid. Invalid UTF-8 returns null. Use stable names. macOS caches each pair for the process lifetime, even after `darwin_unified_log_close`.

Use the same live handle for `darwin_unified_log_is_enabled` and `darwin_unified_log_write`. After lazy formatting, ensure the handle remains live. Both accept debug, info, default (zero), error and fault. Other severities return `false`. Writing also returns `false` for unknown privacy or invalid UTF-8 in the NUL-terminated message.

Choose privacy explicitly. `darwin_unified_log_privacy_public` permits disclosure. The private and sensitive modes each support a [hash mask](https://developer.apple.com/documentation/os/oslogprivacy/mask/hash) for comparing redacted values. Swift imports the masked cases as `.privateHash` and `.sensitiveHash`.

Returning `true` means the writer accepted the arguments even at a disabled level. macOS controls filtering, truncation and persistence.
