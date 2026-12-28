using System.Collections.Generic;
using System.ComponentModel;
using System.IO.Hashing;
using System.Runtime.InteropServices;
using System.Text;
using Metal;
using Rasm.ClangSharp;
using Rasm.Imaging.Pixels;
using Rasm.Metal;
using Rasm.Traversals;

namespace Rasm.Materials.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Compiled stages and their listings. Without a device it reads and edits designs, and compiles none")]
public sealed unsafe class MaterialLibrary : IDisposable {
    internal delegate (material_status Status, T Value) LibraryCall<T>(material_library* library, material_error** error);

    private static readonly Lazy<nint> s_interface = new(static () => {
        material_interface* table = NativeMethods.material_interface_resolve(NativeMethods.InterfaceDigest);
        return table is null ? throw new InvalidOperationException($"{nameof(material_interface)} rejected headers 0x{NativeMethods.InterfaceDigest:X16}") : (nint)table;
    });

    internal static material_interface* Table => (material_interface*)s_interface.Value;

    private static readonly Lazy<Fin<MaterialLibrary>> s_default = new(static () => Open(Optional(MTLDevice.SystemDefault)).RunSafe());

    private readonly Lazy<Fin<MetalRenderer>> _renderer;

    internal NativeResource Native { get; }
    public Option<IMTLDevice> Device { get; }
    public UInt128 ShaderDigest { get; }
    public Seq<string> ShaderLibraries { get; }

    [Description("Records of every library that was opened, a later one taking the place of an earlier of the same name")]
    public MaterialListing Listing { get; }

    [Description("Draws this library's materials, for everyone who shares it")]
    public SceneRenderer Scenes { get; }

    public bool IsClosed => Native.IsClosed;

    private MaterialLibrary(nint library, Option<IMTLDevice> device, UInt128 shaderDigest, Seq<string> shaderLibraries, MaterialListing listing) {
        Native = new NativeResource(library, static address => Table->library_destroy((material_library*)address));
        _renderer = new(() => Device.ToFin(Fault.Of(MetalReason.Unsupported, nameof(Device))).Bind(static held => MetalRenderer.For(held).RunSafe()));
        (Device, ShaderDigest, ShaderLibraries, Listing, Scenes) = (device, shaderDigest, shaderLibraries, listing, new SceneRenderer(this));
    }

    public void Dispose() {
        Scenes.Dispose();
        _ = Some(_renderer).Filter(static held => held.IsValueCreated).Iter(static held => held.Value.Iter(static renderer => renderer.Dispose()));
        Native.Dispose();
    }

    // --- [OPENING]

    public static IO<MaterialLibrary> Default => IO.lift(static () => s_default.Value);

    public static IO<MaterialLibrary> Open(Option<IMTLDevice> device, Option<string> archives = default, Seq<string> shaderLibraries = default)
        => (from shaders in use(static () => NativeCall.Shaders(typeof(MaterialLibrary).Assembly))
            from pins in use(static () => new PinnedMemory())
            from library in Opened(device, archives, shaderLibraries, shaders, pins)
            select library).Bracket()
            .MapFail(static error => error.HasException<DllNotFoundException>() || error.HasException<EntryPointNotFoundException>()
                ? Fault.Of(MetalReason.Missing, typeof(NativeMethods), inner: error) : error);

    private static IO<MaterialLibrary> Opened(Option<IMTLDevice> device, Option<string> archives, Seq<string> libraries, UnmanagedMemoryStream shaders, PinnedMemory pins) {
        XxHash128 digest = new XxHash128().Integer(libraries.Count + 1);
        material_shaders embedded = Source(shaders.PositionPointer, checked((int)shaders.Length), MaterialListing.Source);
        return libraries.FoldM((Paths: Seq<string>(), Listing: MaterialListing.Current, Sources: Seq(embedded)), (held, file) =>
            from path in IO.lift(() => Path.GetFullPath(file))
            from code in IO.liftAsync(environment => File.ReadAllBytesAsync(path, environment.Token))
                .MapFail(error => error.HasException<FileNotFoundException>() || error.HasException<DirectoryNotFoundException>()
                    ? Fault.Of(MetalReason.Missing, path, inner: error) : error)
            from metadata in IO.liftAsync(environment => File.ReadAllBytesAsync(Path.ChangeExtension(path, ".json"), environment.Token))
                .Catch(static error => error.HasException<FileNotFoundException>(), static _ => IO.pure<byte[]>([]))
            let listing = metadata switch { [] => "{}"u8.ToArray(), _ => metadata }
            select (Paths: held.Paths.Add(path), Listing: held.Listing + MaterialListing.Read(listing),
                Sources: held.Sources.Add(Source(pins.Of<byte>(code), code.Length, listing))))
            .Bind(loaded => Apart(_ => {
                material_shaders* first = pins.Of<material_shaders>(loaded.Sources.ToArray());
                sbyte* folder = (sbyte*)archives.Map(path => (nint)pins.Text(path)).IfNone(0);
                return Answered((_, error) => {
                    material_library* made = null;
                    material_status status = Table->library_open(NativeMethods.InterfaceDigest, (void*)device.Map(static held => (nint)held.Handle).IfNone(0),
                        first, (nuint)loaded.Sources.Count, folder, &made, error);
                    return (status, (nint)made);
                }, library: null, device).Map(made => new MaterialLibrary(made, device, digest.GetCurrentHashAsUInt128(), loaded.Paths, loaded.Listing));
            }));

        material_shaders Source(byte* code, int size, ReadOnlyMemory<byte> listing) {
            _ = digest.Bytes(new ReadOnlySpan<byte>(code, size)).Bytes(listing.Span);
            return new material_shaders { bytes = code, size = (nuint)size, listing = (sbyte*)pins.Of(listing), listing_size = (nuint)listing.Length };
        }
    }

    // --- [CALLS]

    internal IO<MetalRenderer> Renderer => IO.lift(() => _renderer.Value);

    internal Fin<Unit> Compatible(IMTLDevice device) => Fault.Unless(Device.Exists(held => held.Handle == device.Handle), MetalReason.Invalid, nameof(IMTLDevice));

    internal Fin<T> Called<T>(LibraryCall<T> call, object subject) => Native.Retained(address => Answered(call, (material_library*)address, subject));

    internal Fin<T> Created<T>(LibraryCall<nint> call, object subject, Func<nint, T> create) => Called(call, subject).Map(create);

    private static Fin<T> Answered<T>(LibraryCall<T> call, material_library* library, object subject) {
        material_error* error = null;
        try {
            (material_status status, T value) = call(library, &error);
            return status switch {
                material_status.done => value,
                material_status.cancelled => Errors.Cancelled,
                material_status.missing => Refused(MetalReason.Missing, subject, error),
                material_status.invalid => Refused(MetalReason.Invalid, subject, error),
                material_status.unsupported => Refused(MetalReason.Unsupported, subject, error),
                material_status.failed => Refused(MetalReason.Failed, subject, error),
                material_status.out_of_memory => Refused(MetalReason.OutOfMemory, subject, error),
                material_status.stalled => Refused(MetalReason.Stalled, subject, error),
                material_status.interrupted => Refused(MetalReason.Interrupted, subject, error),
            };
        } finally {
            Table->error_destroy(error);
        }
    }

    private static Error Refused(MetalReason reason, object subject, material_error* error)
        => (nint)error switch {
            0 => Fault.Of(reason, subject),
            _ => MaterialRefusal.Of(error).IfNone(() => Fault.Of(reason, Text(error->place) switch { "" => subject, var place => place }, inner: Error.New(Text(error->message)))),
        };

    [Description("Runs a call that waits for the GPU or a compiler on a thread of its own")]
    internal static IO<T> Apart<T>(Func<EnvIO, Fin<T>> call)
        => IO.liftAsync(env => Task.Factory.StartNew(() => call(env), CancellationToken.None, TaskCreationOptions.LongRunning, TaskScheduler.Default)).Bind(static outcome => IO.lift(outcome));

    internal static string Text(sbyte* text) => Encoding.UTF8.GetString(MemoryMarshal.CreateReadOnlySpanFromNullTerminated((byte*)text));

    // --- [MATERIALS]

    public Fin<MaterialDesign> Design(string text, Option<string> origin = default) => MaterialDesign.Of(this, text, origin);

    [Description("Compiles a design to be formed on any number of domains. Pictures it names are read from their files unless a reader is given")]
    public IO<MaterialProgram> Compile(MaterialDesign design, Func<MaterialImage, IO<PixelFrame>>? opened = null) => MaterialProgram.Compiled(this, design, opened ?? (static image => image.Open()));

    // --- [USAGE]

    public IO<(NodaTime.Duration Longest, NodaTime.Duration Total, ulong PeakBytes)> Usage
        => IO.lift(() => Called(static (library, _) => {
            material_usage usage = Table->library_usage_read(library);
            return (material_status.done, (NodaTime.Duration.FromSeconds(usage.longest), NodaTime.Duration.FromSeconds(usage.seconds), usage.peak));
        }, nameof(Usage)));
}
