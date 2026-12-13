# [ALLOCATION_FAILURES]

Covers fault injection for native operations that promise to recover from allocation failure.

## [01]-[ALLOCATION_HOOK]

Use the allocator an operation already accepts, or an interposer whose calls are verified in the loaded image:
- C++ allocation replacement accounts for scalar, array, aligned, and nothrow forms, and their matching deallocations
- Replacement throwing allocators return non-null suitably aligned storage for zero-sized requests or throw `std::bad_alloc`
- Track the allocation ordinal with a shared atomic counter across workers. Record separately whether injection reached the chosen ordinal
- Hook bookkeeping performs no nested allocation, and setup, teardown, logging, and allocations outside the tested operation do not enter the count
- Run replacement-allocator cases without AddressSanitizer when allocator interception conflicts; run sanitizer cases separately
- Verify an observed allocation and a triggered failure at each interception site; replacing `operator new` alone proves nothing about a dylib's calls

## [02]-[HARNESS]

Parameterize cases by allocation ordinal. Each case starts from fresh state and waits for the operation and its workers to finish.
1. Derive the expected status and state from the operation's documented contract, including rollback or allowed partial progress
2. Record the baseline allocation count and outcome in a deterministic execution
3. Refuse one ordinal per case, assert that the refusal occurred, and assert the specified status and observable state
4. Disarm injection after the operation finishes. Run caller cleanup and check ownership releases and allocation counts against the starting state

Exercise allocating recovery paths separately, including paths that succeed when an optional allocation fails. A baseline covers its observed allocation sequence. Use process leak detection (`leaks --atExit` on macOS) to supplement allocation and ownership assertions.
