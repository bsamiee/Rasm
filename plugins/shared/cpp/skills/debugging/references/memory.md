# [MEMORY]

Covers memory errors of a build without sanitizers: a host process, a library loaded into one, or a defect AddressSanitizer moves. Use `swift:debugging` for leak runs, memory graphs, and heap growth.

## [01]-[ALLOCATOR]

Values of the macOS allocator decide what a corrupted read shows:
- Use `man malloc` for the host's flags: current SDKs document `MallocScribble=1` for new blocks (`0xaa`) and freed blocks (`0x55`)
- Older macOS uses `MallocPreScribble=1` for new blocks and `MallocScribble=1` for freed blocks
- Scribble patterns suggest initialization and lifetime defects, allocator bookkeeping can overwrite parts of freed blocks
- Double and interior frees stop in `libsystem_malloc` with `BUG IN CLIENT OF LIBMALLOC: not an allocated block` in `process status -v`

## [02]-[USE_AFTER_FREE]

Guard Malloc places each allocation against a protected page and faults at the access, `EXC_BAD_ACCESS` at the program's line:

| [INDEX] | [DEFECT]                               | [ENVIRONMENT]                                     |
| :-----: | :------------------------------------- | :------------------------------------------------ |
|  [01]   | Use after free, call on a freed object | `DYLD_INSERT_LIBRARIES=/usr/lib/libgmalloc.dylib` |
|  [02]   | Write past the end                     | Same, caught past the size rounded up to 16 bytes |
|  [03]   | Write before the start                 | Same and `MALLOC_PROTECT_BEFORE=1`                |

- Allocations require at least 2 virtual memory pages, narrow a large program's reproduction

Stacks of a freed address, at a stop where the program reads it:
1. Launch with `MallocStackLoggingNoCompact=1`, as `MallocStackLogging=1` keeps no stack of a freed block
2. `malloc_history <pid> <address>` prints each `ALLOC` and `FREE` stack with file and line, newest last
3. Delete the `/tmp/stack-logs.<pid>.*` files the logging wrote

## [03]-[OBJECTIVE_C]

Over-released objects fault in `objc_msgSend`, `objc_release`, or `objc_autoreleasePoolPop`, far from the extra release:
1. `NSZombieEnabled=YES` turns freed objects into zombies, and the next message stops in `___forwarding___` naming the class and selector
2. Stop at a line after the object's assignment, as its variable reads garbage before, then set conditional breakpoints on its address:

    ```text
    script [lldb.target.BreakpointCreateByName(n).SetCondition("(unsigned long)$x0 == %s" % lldb.frame.FindVariable("<object>").GetValue()) for n in ("objc_retain", "objc_release", "objc_autorelease")]
    ```

3. `bt 3` at each stop lists retains and releases in order, and the release freeing the object before its owner's last use is the extra one

- Zombies cover toll-free bridged Core Foundation objects (`-[CFString length]`)
- Zombies keep the freed memory, so `malloc_history` prints the `ALLOC` stack alone

## [04]-[LEAKS]

- `leaks` names leaked objects of a class with a virtual function by class (`<Node>`), and others by allocating function (`<malloc in main>`)
