# [MEMORY]

Covers memory errors of a build without sanitizers: a host process, a library loaded into one, or a defect AddressSanitizer moves. Use `swift:debugging` for leak runs, memory graphs, and heap growth.

## [01]-[ALLOCATOR]

Values of the macOS allocator decide what a corrupted read shows:
- Freed small blocks are zeroed on macOS, so a use after free reads zero or a later owner's data and runs on
- `MallocScribble=1` fills new blocks with `0xaa`, so `0xaaaaaaaa` in a field is an uninitialized heap read
- Freed blocks take `0x55` under `MallocScribble=1` for large allocations alone, so scribbling decides no use after free
- Double and interior frees stop in `libsystem_malloc` with `BUG IN CLIENT OF LIBMALLOC: not an allocated block` in `process status -v`

## [02]-[USE_AFTER_FREE]

Guard Malloc places each allocation against a protected page and faults at the access, `EXC_BAD_ACCESS` at the program's line:

| [INDEX] | [DEFECT]                               | [ENVIRONMENT]                                     |
| :-----: | :------------------------------------- | :------------------------------------------------ |
|  [01]   | Use after free, call on a freed object | `DYLD_INSERT_LIBRARIES=/usr/lib/libgmalloc.dylib` |
|  [02]   | Write past the end                     | Same, caught past the size rounded up to 16 bytes |
|  [03]   | Write before the start                 | Same and `MALLOC_PROTECT_BEFORE=1`                |

- Each allocation takes a page, so a large program slows by orders of magnitude and a reproduction narrows first

Stacks of a freed address, at a stop where the program reads it:
1. Launch with `MallocStackLoggingNoCompact=1`, as `MallocStackLogging=1` keeps no stack of a freed block
2. `malloc_history <pid> <address>` prints each `ALLOC` and `FREE` stack with file and line, newest last
3. Delete the `/tmp/stack-logs.<pid>.*` files the logging wrote

## [03]-[OBJECTIVE_C]

Over-released objects fault in `objc_msgSend`, `objc_release`, or `objc_autoreleasePoolPop`, far from the extra release:
1. `NSZombieEnabled=YES` replaces each freed object with a zombie, and the next message stops in `___forwarding___` printing `*** -[<Class> <selector>]: message sent to deallocated instance <address>`
2. Stop where the object is created, then set conditional breakpoints on its address:

    ```text
    script [lldb.target.BreakpointCreateByName(n).SetCondition("(unsigned long)$x0 == %s" % lldb.frame.FindVariable("<object>").GetValue()) for n in ("objc_retain", "objc_release", "objc_autorelease")]
    ```

3. `bt 3` at each stop lists retains and releases in order, and the release past the count names the defect, frame 1 `objc_autoreleasePoolPop` for an extra `autorelease`

- Toll-free bridged Core Foundation objects take zombies too (`-[CFString length]`)
- AddressSanitizer reports an over-release as a `SEGV` on an unknown address, so zombies replace it
- Zombies keep the freed memory, so `malloc_history` prints the `ALLOC` stack alone

## [04]-[LEAKS]

- `leaks` names leaked objects of a class with a virtual function by class (`<Node>`), and others by allocating function (`<malloc in main>`)
- LLVM's AddressSanitizer under `ASAN_OPTIONS=detect_leaks=1` splits `Direct leak` roots from `Indirect leak` objects they hold, with allocation stacks
