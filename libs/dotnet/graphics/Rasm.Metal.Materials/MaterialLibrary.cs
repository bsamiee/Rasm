using System.Buffers;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Resources;
using System.Runtime.InteropServices;
using System.Text;
using Metal;
using Microsoft.Win32.SafeHandles;
using Rasm.Imaging;
using Rasm.Imaging.Materials;

namespace Rasm.Metal.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed unsafe class MaterialLibrary : SafeHandleZeroOrMinusOneIsInvalid {
    internal delegate (material_status Status, T Value) NativeCall<T>(material_library* library, material_error** error);

    private readonly Lock _gate = new();
    private readonly FrozenDictionary<string, (uint Size, Seq<(string Path, uint Offset)> Fields)> _stages;
    private readonly ConcurrentDictionary<Type, Fin<Unit>> _agreed = new();

    private MaterialLibrary(material_library* library) : base(ownsHandle: true) {
        SetHandle((nint)library);
        material_stage* stages = null;
        nuint count = NativeMethods.material_library_stages_read(library, &stages);
        _stages = new ReadOnlySpan<material_stage>(stages, (int)count).ToArray()
            .ToFrozenDictionary(static stage => Text(stage.name), static stage => ((uint)stage.size, Fields(stage)), StringComparer.Ordinal);
    }

    private static Seq<(string Path, uint Offset)> Fields(material_stage stage)
        => toSeq(new ReadOnlySpan<material_parameter>(stage.parameters, (int)stage.parameter_count).ToArray())
            .Map(static parameter => (Text(parameter.path), parameter.offset)).Strict();

    protected override bool ReleaseHandle() {
        NativeMethods.material_library_destroy((material_library*)handle);
        return true;
    }

    // --- [OPENING]

    public static IO<MaterialLibrary> Open(IMTLDevice device, Option<string> archives = default, Seq<string> shaderLibraries = default)
        => IO.lift(() => Opened(device, archives, shaderLibraries))
            .MapFail(static error => error.HasException<DllNotFoundException>() ? Fault.Of(MetalReason.Missing, typeof(NativeMethods), inner: error) : error);

    private static Fin<MaterialLibrary> Opened(IMTLDevice device, Option<string> archives, Seq<string> shaderLibraries) {
        using UnmanagedMemoryStream shaders = Embedded();
        using Pins pins = new();
        material_shaders[] sources = [
            new() {
                bytes = shaders.PositionPointer, size = (nuint)shaders.Length,
                listing = (sbyte*)pins.Of(MaterialListing.Source), listing_size = (nuint)MaterialListing.Source.Length,
            },
            .. shaderLibraries.Map(path => new material_shaders { path = pins.Text(path) }),
        ];
        material_shaders* first = pins.Of<material_shaders>(sources);
        sbyte* folder = (sbyte*)archives.Map(path => (nint)pins.Text(path)).IfNone(0);
        return Answered((_, error) => {
            material_library* made = null;
            material_status status = NativeMethods.material_library_open(
                NativeMethods.InterfaceDigest, (void*)(nint)device.Handle, first, (nuint)sources.Length, folder, &made, error);
            return (status, (nint)made);
        }, null, device.Name).Map(static made => new MaterialLibrary((material_library*)made));
    }

    private static UnmanagedMemoryStream Embedded() {
        string name = $"{typeof(MaterialLibrary).Assembly.GetName().Name}.metallib";
        return typeof(MaterialLibrary).Assembly.GetManifestResourceStream(name) as UnmanagedMemoryStream ?? throw new MissingManifestResourceException(name);
    }

    // --- [CALLS]

    internal Fin<T> Called<T>(NativeCall<T> call, object subject)
        => Held(this, () => {
            lock (_gate)
                return Answered(call, (material_library*)handle, subject);
        });

    internal static T Held<T>(SafeHandle owner, Func<T> body) {
        bool held = false;
        try {
            owner.DangerousAddRef(ref held);
            return body();
        } finally {
            if (held)
                owner.DangerousRelease();
        }
    }

    private static Fin<T> Answered<T>(NativeCall<T> call, material_library* library, object subject) {
        material_error* error = null;
        try {
            (material_status status, T value) = call(library, &error);
            return status switch {
                material_status.done => value,
                material_status.missing => Fault.Of(MetalReason.Missing, subject, inner: Cause(error)),
                material_status.invalid or material_status.unsupported => Fault.Of(MetalReason.Refused, subject, inner: Cause(error)),
                material_status.failed => Fault.Of(MetalReason.Failed, subject, inner: Cause(error)),
                material_status.out_of_memory => Fault.Of(MetalReason.OutOfMemory, subject, inner: Cause(error)),
                material_status.stalled => Fault.Of(MetalReason.Stalled, subject, inner: Cause(error)),
            };
        } finally {
            NativeMethods.material_error_destroy(error);
        }
    }

    private static Option<Error> Cause(material_error* error) => error is null ? None : Some(Error.New(Text(NativeMethods.material_error_message_read(error))));

    private static string Text(sbyte* text) => Marshal.PtrToStringUTF8((nint)text) ?? "";

    // --- [USAGE]

    public IO<(NodaTime.Duration Longest, NodaTime.Duration Total, ulong PeakBytes)> Usage
        => IO.lift(() => Called(static (library, _) => {
            material_usage usage = NativeMethods.material_library_usage_read(library);
            return (material_status.done, (NodaTime.Duration.FromSeconds(usage.longest), NodaTime.Duration.FromSeconds(usage.seconds), usage.peak));
        }, nameof(Usage)));

    // --- [LAYOUT]

    internal Fin<Unit> Agreed(Type stage)
        => _agreed.GetOrAdd(stage, type => (_stages.TryGetValue(type.Name, out (uint Size, Seq<(string Path, uint Offset)> Fields) held) ? Some(held) : None)
            .ToFin(Fault.Of(MetalReason.Missing, type))
            .Bind(shader => {
                Seq<(string Path, uint Offset)> moved = shader.Fields.Filter(field => MaterialLayout.Offset(type, field.Path) != Some(field.Offset)).Strict();
                return Fault.Unless(moved.IsEmpty && MaterialLayout.Size(type) == shader.Size, ImagingReason.Mismatch, (type, shader.Size, moved));
            }));
}

internal sealed unsafe class Pins : IDisposable {
    private readonly List<MemoryHandle> _held = [];

    internal T* Of<T>(ReadOnlyMemory<T> values) where T : unmanaged {
        MemoryHandle pin = values.Pin();
        _held.Add(pin);
        return (T*)pin.Pointer;
    }

    internal sbyte* Text(string text) => (sbyte*)Of<byte>(Encoding.UTF8.GetBytes($"{text}\0"));

    public void Dispose() => _held.ForEach(static pin => pin.Dispose());
}
