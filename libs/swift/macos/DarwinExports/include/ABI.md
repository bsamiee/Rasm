# [DARWIN_EXPORTS_C_ABI]

Include `darwin_exports.h` and link `libDarwinExports.dylib`. Swift clients import the `DarwinExportsABI` Clang module, which takes its Swift names from the header. The packaged library targets arm64 macOS 27.0 and later.

Keep the library handle open through calls to close or stop each owned handle. The macOS loader keeps the Swift image mapped while native work finishes. [dyld image lifetime policy](https://github.com/apple-oss-distributions/dyld/blob/main/common/MachOAnalyzer.cpp)

Use the SDK's `CGImageRef`, `CFStringRef`, and `CFNumberRef` types. Result slots need no initial value. Each operation overwrites its slot without releasing an earlier value. The caller owns every non-null value written to a slot and every number returned by `darwin_cf_number_create_uint64`. Release each one once with `CFRelease`.

## [01]-[RECOGNITION]

Calls borrow the image and counted UTF-8 JSON bytes until they return. The buffer address can be null when its count is zero. Empty options and text that is no UTF-8 produce a `malformed` error. Swift compilers that generate safe wrappers accept the options as a `Span<UInt8>`.

Synchronous recognition blocks until completion. Both synchronous operations write a string and report `darwin_vision_status_ready` when either a result or a `$error` envelope is available. They report `darwin_vision_status_failed` and write null if encoding also fails.

To start asynchronously, register for a unique Darwin notification before calling a start function. The start function retains the image and copies the options and the NUL-terminated UTF-8 notification name. It returns an owned request handle or null if the name is empty or invalid UTF-8. Ensure the image's pixel provider owns its backing storage. The operation uses the image after the start function returns.

Read status and the result slot with `darwin_vision_request_copy_result`. Pending and failed states both write null. A ready result transfers a new retained string with each copy. The caller can enforce a deadline. Close the request exactly once with `darwin_vision_request_close`. Closing requests cancellation and releases the handle. Exclude concurrent close and use. Completion and any queued notification can outlive close.

Text and document OCR share these fields of one JSON object, and Vision's own default stands for each optional field left out:
- `languages` and `words` are arrays of strings. A language no supported one matches by code and script fails the request as `unsupported`
- `automaticallyDetectsLanguage` and `usesLanguageCorrection` are booleans, and `orientation` is an EXIF orientation from 1 to 8
- `regionOfInterest` holds `x`, `y`, `width`, and `height`, normalized to the oriented image and measured from its upper left
- `minimumTextHeightFraction` is a fraction of the image height from 0 to 1, where 0 keeps text of any height
- `maximumCandidateCount` is a number of readings per line from 1 to 10

Text OCR reads a `level` of `Accurate` or `Fast`. Document OCR reads a `detectsBarcodes` boolean, and reports the links, dates, addresses, and amounts Vision detects in each text as `detectedData`. Geometry uses pixel units from the upper left of the oriented image. Unavailable geometry and confidence fields are omitted.

## [02]-[LOW_POWER_MODE]

Register for a caller-supplied Darwin notification name before starting the observation. The name must be nonempty NUL-terminated UTF-8. The observation posts when Foundation reports a power state change. Read the current state after registration and whenever a notification arrives. Stop the owned observation exactly once and exclude concurrent stop calls. A queued notification can still arrive after stopping.

## [03]-[CORE_FOUNDATION_INTEGERS]

Creation returns an owned `CFNumberRef` for the full unsigned 64-bit range. Reading borrows a `CFNumberRef` and reports the signed or unsigned representation. Signed output holds the signed bit pattern, and unsigned output holds the magnitude. Floating point input reports `darwin_cf_integer_representation_invalid` and leaves the slot untouched.

## [04]-[UNIFIED_LOGGING]

Open a log with borrowed NUL-terminated UTF-8 subsystem and category strings. Close the owned handle exactly once and exclude concurrent close and use. The severity parameter accepts the SDK's `os_log_type_t` values. An invalid severity returns false from both the enabled and write operations. `darwin_unified_log_privacy_private` applies native redaction and `darwin_unified_log_privacy_public` explicitly discloses the message content. A write returns false for invalid privacy or invalid UTF-8.
