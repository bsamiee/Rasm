using System.Buffers;
using System.Collections.Generic;
using System.Resources;
using System.Runtime.InteropServices;
using System.Text;
using Metal;
using Microsoft.Win32.SafeHandles;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Materials;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;

namespace Rasm.Metal.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed unsafe class MaterialLibrary : SafeHandleZeroOrMinusOneIsInvalid {
    internal delegate (material_status Status, T Value) NativeCall<T>(material_library* library, material_error** error);

    private static readonly Lazy<Fin<MaterialLibrary>> s_default = new(static ()
        => Optional(MTLDevice.SystemDefault).ToFin(Fault.Of(MetalReason.Missing, nameof(MTLDevice.SystemDefault))).Bind(static device => Open(device).RunSafe()));

    private readonly Lock _gate = new();

    public IMTLDevice Device { get; }

    private MaterialLibrary(material_library* library, IMTLDevice device) : base(ownsHandle: true) {
        Device = device;
        SetHandle((nint)library);
    }

    protected override bool ReleaseHandle() {
        NativeMethods.material_library_destroy((material_library*)handle);
        return true;
    }

    // --- [OPENING]

    public static IO<MaterialLibrary> Default => IO.lift(static () => s_default.Value);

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
        }, library: null, device.Name).Map(made => new MaterialLibrary((material_library*)made, device));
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
            string place = Text(NativeMethods.material_error_place_read(error));
            object told = place.Length > 0 ? place : subject;
            return status switch {
                material_status.done => value,
                material_status.missing => Fault.Of(MetalReason.Missing, told, inner: Cause(error)),
                material_status.invalid or material_status.unsupported => Fault.Of(MetalReason.Refused, told, inner: Cause(error)),
                material_status.failed => Fault.Of(MetalReason.Failed, told, inner: Cause(error)),
                material_status.out_of_memory => Fault.Of(MetalReason.OutOfMemory, told, inner: Cause(error)),
                material_status.stalled => Fault.Of(MetalReason.Stalled, told, inner: Cause(error)),
            };
        } finally {
            NativeMethods.material_error_destroy(error);
        }
    }

    private static Option<Error> Cause(material_error* error) => error is null ? None : Some(Error.New(Text(NativeMethods.material_error_message_read(error))));

    internal static string Text(sbyte* text) => Encoding.UTF8.GetString(MemoryMarshal.CreateReadOnlySpanFromNullTerminated((byte*)text));

    internal static ReadOnlySpan<material_node> Nodes(material_graph* graph) => new(graph->nodes, (int)graph->count);

    // --- [MATERIALS]

    public Fin<MaterialDesign> Design(string text) => MaterialDesign.Of(this, text);

    public IO<MaterialMaps> Baked(
        MaterialSource material, Option<UnitsNet.Length> width = default, int texels = 2048, Seq<material_property> channels = default,
        Option<MaterialAtlas> atlas = default, Func<MaterialBaking, MaterialBaking>? adjusted = null)
        => (from encoder in PassEncoder.For(Device)
            from extent in IO.lift(atlas.Match(
                Some: static held => PixelExtent.Validated((int)held.Positions.Width, (int)held.Positions.Height), None: () => PixelExtent.Validated(texels, texels)))
            from program in use(MaterialProgram.Compiled(this, encoder.Textures, material))
            let baking = program.Standing(width, extent, atlas)
            from maps in program.Read(encoder, extent, (adjusted ?? identity)(baking), channels.IsEmpty ? material_texel.Stored.Map(static channel => channel.Property) : channels)
            select maps).Bracket();

    public IO<PixelFrame> Pictured(MaterialSource material, int pixels, Option<material_sheet> sheet = default)
        => (from encoder in PassEncoder.For(Device)
            from extent in IO.lift(PixelExtent.Validated(pixels * int.PopCount((int)sheet.Map(static held => held.views).IfNone(material_view_flags.whole)), pixels))
            from program in use(MaterialProgram.Compiled(this, encoder.Textures, material))
            from target in use(IO.lift(() => encoder.Textures.Mapped(MaterialProgram.Shape(extent, 4))))
            from drawn in program.Pictured(target.Texture, sheet)
            select MaterialProgram.Read(target.Texture, extent, 4, new PixelContent.Colors(AlphaConvention.Associated, ColorMetadata.LinearSrgb.Encoding))).Bracket();

    // --- [USAGE]

    public IO<(NodaTime.Duration Longest, NodaTime.Duration Total, ulong PeakBytes)> Usage
        => IO.lift(() => Called(static (library, _) => {
            material_usage usage = NativeMethods.material_library_usage_read(library);
            return (material_status.done, (NodaTime.Duration.FromSeconds(usage.longest), NodaTime.Duration.FromSeconds(usage.seconds), usage.peak));
        }, nameof(Usage)));
}

public abstract class MaterialHandle : SafeHandleZeroOrMinusOneIsInvalid {
    internal MaterialLibrary Library { get; }

    private protected MaterialHandle(MaterialLibrary library, nint native) : base(ownsHandle: true) {
        Library = library;
        bool held = false;
        library.DangerousAddRef(ref held);
        SetHandle(native);
    }

    private protected abstract void Destroy();

    protected override bool ReleaseHandle() {
        Destroy();
        Library.DangerousRelease();
        return true;
    }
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
