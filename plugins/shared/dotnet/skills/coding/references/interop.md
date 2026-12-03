# [INTEROP]

Covers the C# half of a C interface, from generated bindings to statuses, handles, and callbacks.

## [01]-[GENERATION]

`ClangSharpPInvokeGenerator` parses each interface header as freestanding C17 for one target and writes one C# file of entries and types:

| [INDEX] | [OPTION]                                               | [EFFECT]                                                             |
| :-----: | :----------------------------------------------------- | :------------------------------------------------------------------- |
|  [01]   | `--language c --std c17`                               | Parses each header as C17, where the default is C++                  |
|  [02]   | `--additional -ffreestanding`                          | Reads `stddef.h` and `stdint.h` from clang's resource directory      |
|  [03]   | `--additional --target=<triple>`                       | Parses for the library's target, whatever the host                   |
|  [04]   | `--additional -Werror`                                 | Makes each clang warning an error                                    |
|  [05]   | `--resource-directory <dir>`                           | Replaces the search for a clang of the generator's own LLVM major    |
|  [06]   | `--include-directory <dir>`                            | Resolves the interface headers other headers include                 |
|  [07]   | `--config types=unix`                                  | Takes Unix type defaults, where the default follows the host         |
|  [08]   | `--config codegen=<level>`                             | Targets a .NET level, `default` its current LTS and `latest` its STS |
|  [09]   | `--generate disable-runtime-marshalling`               | Asks for `[assembly: DisableRuntimeMarshalling]`                     |
|  [10]   | `--generate helper-types`                              | Writes `NativeTypeNameAttribute` and assembly attributes             |
|  [11]   | `--generate generated-code=type`                       | Marks each generated type `[GeneratedCode]` in place of the assembly |
|  [12]   | `--generate macro-bindings`                            | Writes a value macro as a C# constant typed by its value             |
|  [13]   | `--generate enum-member-type-name=false`               | Strips the enumeration's name (`NativeStatus.Success`)               |
|  [14]   | `--generate file-scoped-namespaces`                    | Writes `namespace <name>;`                                           |
|  [15]   | `--log exclusions`                                     | Prints each declaration no binding holds                             |
|  [16]   | `--exclude <Name> --remap <Name>=<Type>`               | Binds an aggregate or mask to a managed type of its layout           |
|  [17]   | `--namespace`, `--method-class-name`, `--library-path` | Names the namespace, the class of entries, the library               |
|  [18]   | `--with-access-specifier *=Internal`                   | Declares every generated member `internal`                           |

- Entries become `[DllImport("<library>", CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]` over blittable types
- `size_t` becomes `nuint`, and a function pointer field becomes `delegate* unmanaged[Cdecl]<...>`
- Binding assemblies declare `DisableRuntimeMarshalling` nowhere else, as a second one fails CS0579
- Generated structs remapped to a managed type pass unconverted only where both state one layout in every release a product loads in
- ClangSharp passes clang `-Wno-pragma-once-outside-header`, as each header is its parse's main file
- Headers holding a clang error are skipped, and each binding warning adds one to the generator's exit code
- Clang warnings print with exit code 0 unless `-Werror` makes them errors
- Variadic functions are left out under `disable-runtime-marshalling` with exit code 0, and `--log exclusions` alone prints `by config option` for each
- Remap rows no declaration matches print nothing, so a build compares each row's name with its headers
- Spellings the generator deprecates (`-c generate-*`, `latest-codegen`, `--libraryPath`, `--methodClassName`) warn at each run
- On macOS its `libclang.dylib` names Homebrew's `libzstd.1.dylib` by path, and `DYLD_FALLBACK_LIBRARY_PATH` names a folder holding another copy
- `dyld` searches that folder by leaf name, as the generator's ad hoc signature sets no hardened runtime
- Native code writes the fields of each generated struct, so CS0649 is off for the generated file alone
- C# declares no entry, aggregate, enumeration, or constant by hand, as the generated file holds each one the headers state

## [02]-[STATUSES]

C# maps each status onto a result in one exhaustive switch, and success alone yields the value:

```csharp
namespace Native;

internal enum NativeStatus {
    Success,
    InvalidArgument,
    NotFound,
    OutOfRange,
}

internal static class Statuses {
    extension(NativeStatus status) {
        public Fin<T> ToFin<T>(object subject, T value) =>
            status switch {
                NativeStatus.Success => value,
                NativeStatus.InvalidArgument => Fault.Of(Reason.Invalid, subject),
                NativeStatus.NotFound => Fault.Of(Reason.Missing, subject),
                NativeStatus.OutOfRange => Fault.Of(Reason.OutOfRange, subject),
            };
    }
}
```

Blocks of this file restate the generated declarations they read. A caller reads the entry's out parameter after the call and passes it as `value`, and `Reason` is the package's reason enumeration.
- Switches naming every enumerator with no discard arm report CS8509 once the interface adds one, and a discard arm would hide it
- CS8524 reports the same switch for integers outside every enumerator, which a discard arm alone answers, so it is off
- Integers no arm names throw `SwitchExpressionException`, so an entry returns enumerators alone
- Each call of an entry passes its status to `ToFin`, as ClangSharp reports a header's `warn_unused_result` and writes none
- `SetLastError = true` throws `MarshalDirectiveException` under `DisableRuntimeMarshalling` (CA1420), and elsewhere stores `errno` or the Win32 error alone
- Failures a library keeps per thread reach C# through an entry of their own, called next on the same thread

## [03]-[HANDLES_AND_CALLBACKS]

Opaque pointers sit in a `SafeHandle`, managed callers pass static methods as function pointers and a handle of their delegate as context, and a disposable registration ends what it started:

```csharp
using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

[assembly: DisableRuntimeMarshalling]

namespace Native;

internal struct NativeBuffer;

internal struct NativeRange {
    public ulong offset;
    public ulong length;
}

internal unsafe struct NativeObserver {
    public delegate* unmanaged[Cdecl]<void*, NativeRange, void> changed;
    public delegate* unmanaged[Cdecl]<void*, void> released;
    public void* context;
}

internal static unsafe partial class NativeMethods {
    [LibraryImport("native")]
    [UnmanagedCallConv(CallConvs = [typeof(CallConvCdecl)])]
    public static partial void native_buffer_destroy(NativeBuffer* buffer);

    [LibraryImport("native")]
    [UnmanagedCallConv(CallConvs = [typeof(CallConvCdecl)])]
    public static partial NativeStatus native_buffer_observe(NativeBuffer* buffer, NativeObserver observer, ulong* token);

    [LibraryImport("native")]
    [UnmanagedCallConv(CallConvs = [typeof(CallConvCdecl)])]
    public static partial void native_buffer_unobserve(NativeBuffer* buffer, ulong token);
}

internal sealed unsafe class BufferHandle() : SafeHandleZeroOrMinusOneIsInvalid(ownsHandle: true) {
    public BufferHandle(NativeBuffer* created) : this() => SetHandle((nint)created);

    protected override bool ReleaseHandle() {
        NativeMethods.native_buffer_destroy((NativeBuffer*)handle);
        return true;
    }

    public T Call<T>(Func<nint, T> entry, T closed) {
        bool held = false;
        try {
            DangerousAddRef(ref held);
            return entry(handle);
        } catch (ObjectDisposedException) when (!held) {
            return closed;
        } finally {
            if (held) {
                DangerousRelease();
            }
        }
    }
}

internal sealed unsafe class Observation(BufferHandle buffer, ulong token) : IDisposable {
    public void Dispose() =>
        buffer.Call(
            pointer => {
                NativeMethods.native_buffer_unobserve((NativeBuffer*)pointer, token);
                return true;
            },
            closed: false);
}

internal static unsafe class Observers {
    public static IO<Observation> Observe(BufferHandle buffer, Action<NativeRange> changed) =>
        IO.lift(() => {
            GCHandle<object> context = new(changed);
            NativeStatus? status = null;
            try {
                (status, ulong token) = buffer.Call(
                    pointer => {
                        ulong issued = 0;
                        NativeObserver observer = new() { changed = &Changed, released = &Released, context = (void*)GCHandle<object>.ToIntPtr(context) };
                        return (NativeMethods.native_buffer_observe((NativeBuffer*)pointer, observer, &issued), issued);
                    },
                    closed: (NativeStatus.NotFound, 0UL));
                return status.Value.ToFin(nameof(NativeBuffer), new Observation(buffer, token));
            } finally {
                if (status is not NativeStatus.Success) {
                    context.Dispose();
                }
            }
        });

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static void Changed(void* context, NativeRange range) =>
        Run(() => {
            if (GCHandle<object>.FromIntPtr((nint)context).Target is Action<NativeRange> changed) {
                changed(range);
            }
        });

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static void Released(void* context) => Run(() => GCHandle<object>.FromIntPtr((nint)context).Dispose());

    private static void Run(Action body) {
        try {
            body();
        } catch (Exception failure) {
            Trace.TraceError(failure.ToString());
        }
    }
}
```

`LibraryImport` entries stand for the generated file's. ClangSharp types each callback field `delegate* unmanaged[Cdecl]<...>`, so `&Changed` converts to it only where `CallConvs` names `CallConvCdecl`, as the platform's default convention is another function pointer type in C#.
- `Observe` disposes its handle on every outcome but success, a throw included, and `Released` disposes it on success, so each context ends once
- Contexts are a `GCHandle<object>` whose target a type pattern tests, as `GCHandle<T>.FromIntPtr` trusts its caller for `T`
- Exceptions leaving an `[UnmanagedCallersOnly]` method end the process, so each such body is one call into a catch boundary
- `BufferHandle.Call` references its handle, so a `Dispose` from a handler or another thread destroys the buffer after the last call in progress
- `DangerousAddRef` alone tells a closed handle, as a `Dispose` on another thread can follow an `IsClosed` test, and its exception answers `closed`
- Calls after a `Dispose` enter no native code, so an `Observation` disposed after its buffer names no freed pointer
- Interfaces stating one call at a time per object leave that order to the caller, as `BufferHandle` holds no lock
- Finalizers run on a thread of their own, so a `SafeHandle` of an interface bound to one thread releases only where `disposing` is true
- Managed owners a pointer depends on stay reachable through `GC.KeepAlive` after the call
- Callback fields hold function pointers alone, as disabled runtime marshalling refuses delegates and `[UnmanagedFunctionPointer]` types
- Elements of a span cross from a `fixed` block with `(nuint)span.Length`, and UTF-16 text crosses without a copy
