# [ALLOCATION_FAILURES]

Covers fault injection for native operations that promise to recover from allocation failure.

## [01]-[ALLOCATION_HOOK]

Use the allocator an operation already accepts, or an interposer whose calls are verified in the loaded image:
- C++ allocation replacement accounts for scalar, array, aligned, and nothrow forms, and their matching deallocations
- Replacement throwing allocators return non-null suitably aligned storage for zero-sized requests or throw `std::bad_alloc`
- Track injection with an allocation ordinal and a separate record of whether the selected allocation failed; worker threads share the same counter
- Hook bookkeeping performs no nested allocation, and setup, teardown, logging, and allocations outside the tested operation do not enter the count
- Run replacement-allocator cases without AddressSanitizer when allocator interception conflicts; run sanitizer cases separately
- Verify an observed allocation and a triggered failure at each interception site; replacing `operator new` alone proves nothing about a dylib's calls

## [02]-[HARNESS]

Use the test runner's parameterization over allocation ordinals. An uninterrupted invocation supplies the allocation sequence; each injected case starts with fresh input and waits for all work to finish:
1. Derive the expected status and state from the operation's documented contract, including rollback or allowed partial progress
2. Record the baseline allocation count and outcome in a deterministic execution
3. Refuse one ordinal per case, assert that the refusal occurred, and assert the specified status and observable state
4. Disarm injection before cleanup and check ownership releases, outstanding allocations, and `leaks --atExit` for the test process

Calls can succeed after injection when an allocation is optional. Completion without injection proves no failure path. Report which allocator and execution each case covers; different allocation sequences, framework allocation paths, and concurrent interleavings remain outside that proof unless exercised separately.
