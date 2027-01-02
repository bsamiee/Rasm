# [MEMORY]

Use `swift:swift-debugging` for memory graphs and Instruments.

## [01]-[ALLOCATOR]

Set `MallocScribble=1` on macOS to spot reads from uninitialized or freed heap storage.

- Newly allocated storage can show `0xaa` and freed storage `0x55`. Allocator bookkeeping can overwrite scribbled bytes
- Set `MallocPreScribble=1` on hosts whose `malloc` documents it for filling new allocations
- At `not an allocated block`, compare the freed pointer with the allocation's base address and history to distinguish interior and repeat frees

## [02]-[USE_AFTER_FREE]

Guard Malloc puts an inaccessible page beside each allocation and unmaps its storage when freed. A read or write faults when it reaches the guard or storage that remains unmapped.

| [INDEX] | [DEFECT]                               | [ENVIRONMENT]                                       |
| :-----: | :------------------------------------- | :-------------------------------------------------- |
|  [01]   | Use after free, call on a freed object | `DYLD_INSERT_LIBRARIES=/usr/lib/libgmalloc.dylib`   |
|  [02]   | Access past the end                    | Same, guard follows the size rounded up to 16 bytes |
|  [03]   | Access before the start                | Same and `MALLOC_PROTECT_BEFORE=1`                  |

- Narrow the reproduction when Guard Malloc's per-allocation page overhead is too high

To trace allocations containing the faulting address, launch with `MallocStackLoggingNoCompact=1` and leave `MallocStackLogging` unset. Run `malloc_history <pid> <address>` while the process is stopped and match the relevant allocation and free stacks by address and order.

## [03]-[OBJECTIVE_C]

Inspect ownership when a message or release reaches an object whose lifetime ended.

1. Launch with `NSZombieEnabled=YES` so a message to a deallocated object reports its former class, selector, and address
2. Stop after the object's assignment, record its address, and set address-filtered breakpoints at the runtime entries:

    ```text
    breakpoint set -n objc_retain -n objc_release -n objc_autorelease -K false -c '$arg1 == <address>'
    ```

3. Read each stop's backtrace and match ownership transfers. A release before the last use can also follow a missing retain

- Include `CFRetain` and `CFRelease` when tracing ownership across a Core Foundation bridge

## [04]-[LEAKS]

- Disable zombies for a leak run, as their storage stays allocated
- Run `leaks -atExit -- <program> <args>` for a short reproduction or `leaks <pid>` on a live process to find unreachable allocations
- For reachable heap growth, compare live allocations with `malloc_history <pid> -allBySize` under stack logging
