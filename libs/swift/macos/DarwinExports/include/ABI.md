# [DARWIN_EXPORTS_C_ABI]

Include `darwin_exports.h` and link the matching `libDarwinExports.dylib` for arm64 macOS 27.0 and later. The `DarwinExportsABI` Clang module supplies declarations and Swift names. The `DarwinExports` dynamic product supplies their implementation. The source package resolves its Swift dependencies from the enclosing workspace.

Keep the library handle open through the last call, including closing requests and stopping observations. Native work and queued callbacks can outlive these calls. For dynamic loading, keep the image mapped for the process lifetime or use [`RTLD_NODELETE`](https://developer.apple.com/library/archive/documentation/System/Conceptual/ManPages_iPhoneOS/man3/dlopen.3.html). Release foreign function wrappers only after all their callers have finished.

Use the SDK's `CGImageRef`, `CFStringRef`, and `CFNumberRef` types. Result slots need no initial value. Each operation overwrites its slot without releasing an earlier value. The caller owns every non-null value written to a slot and every number returned by `darwin_cf_number_create_uint64`. Release each one once with `CFRelease`.

## [01]-[RECOGNITION]

Calls borrow the image and counted UTF-8 JSON bytes until they return. The buffer address can be null when its count is zero. Empty input, invalid UTF-8 and unescaped NUL produce a `malformed` error. Swift compilers that generate safe wrappers accept the options as a `Span<UInt8>`.

Use synchronous recognition on threads that can block until completion. Both operations write a string and report `darwin_vision_status_ready` for either a result or a `$error` envelope. They report `darwin_vision_status_failed` and write null if encoding also fails.

For asynchronous recognition, pass a writable `int` slot as `completion`. A successful start returns an owned request handle and writes an independently owned pipe read descriptor. Both ends close on fork and exec. If pipe creation fails, start returns null, writes `-1` and sets `errno`. The job retains the image and copies the options. Keep pixel storage alive until the image provider releases it.

Wait for EOF on the descriptor. The task closes the writer after publishing its terminal status and writes no bytes. EOF remains observable when the job finishes before the first read. Call `darwin_vision_request_copy_result` for status and the result. An early copy can return `darwin_vision_status_pending`. Pending and failed copies write null. Each ready copy transfers a new retained string.

On success, failure or timeout, close the descriptor once and release the request once with `darwin_vision_request_close`. A stream that adopts the descriptor owns its close. Closing the descriptor alone leaves the job running. Closing the request asks the task to cancel and releases the handle without waiting for Vision. Exclude concurrent close and use of the request. The task can finish later and owns the writer until it does.

Both operations accept a JSON object with the following fields. Optional fields take their request defaults when omitted or null.
- `languages` and `words` are required arrays of strings. Empty languages preserve Vision's preferences. An unmatched language fails the request as `unsupported`. Text recognition ignores custom words when language correction is off
- `automaticallyDetectsLanguage` and `usesLanguageCorrection` are booleans, and `orientation` is an EXIF orientation from 1 to 8
- `regionOfInterest` holds `x`, `y`, `width`, and `height`, normalized to the oriented image and measured from its upper left
- `minimumTextHeightFraction` is a fraction of the image height from 0 to 1, where 0 keeps text of any height
- `maximumCandidateCount` sets the number of readings per line from 1 to 10. Text defaults to one and documents use Vision's default

Only text accepts `level`, either `Accurate` or `Fast`. Only documents accept the booleans `detectsBarcodes` and `detectsData`. A value for the other operation's option produces `malformed`. By default, document text includes `detectedData` for links, dates, addresses and amounts, with an empty array for no matches. Set `detectsData` to false to skip this work and omit the field throughout nested content.

Geometry uses pixel units from the upper left of the oriented image. Unavailable geometry and confidence fields are omitted.

## [02]-[NOTIFICATIONS]

`darwin_notify_relay` is a native `dispatch_function_t` event handler. Its context borrows a NUL-terminated notification name. A null context does nothing. Keep the name alive through any handler in flight, for example by installing `free` as the source finalizer for a `strdup` copy. Cancel and release the source when finished. Darwin notifications can coalesce or be dropped, so use them to prompt a fresh read of state.

For low power mode, register for a caller-supplied Darwin notification name before starting the observation. The name must be nonempty NUL-terminated UTF-8. The observation posts when Foundation reports a power state change. Read the current state after registration and whenever a notification arrives. Stop the owned observation exactly once and exclude concurrent stop calls. A queued notification can still arrive after stopping.

## [03]-[CORE_FOUNDATION_INTEGERS]

Creation returns an owned `CFNumberRef` for the full unsigned 64-bit range. Reading borrows a `CFNumberRef` and reports the signed or unsigned representation. Signed output holds the signed bit pattern, and unsigned output holds the magnitude. Floating point input reports `darwin_cf_integer_representation_invalid` and leaves the slot untouched.

## [04]-[UNIFIED_LOGGING]

Open a log with borrowed NUL-terminated UTF-8 subsystem and category strings. Close the owned handle exactly once and exclude concurrent close and use. The severity parameter accepts the SDK's `os_log_type_t` values. An invalid severity returns false from both the enabled and write operations. `darwin_unified_log_privacy_private` applies native redaction and `darwin_unified_log_privacy_public` explicitly discloses the message content. A write returns false for invalid privacy or invalid UTF-8. A true result means the arguments were accepted. The system controls filtering and persistence.
