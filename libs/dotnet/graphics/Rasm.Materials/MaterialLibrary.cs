using System.Numerics;
using System.Runtime.InteropServices;
using System.Text;
using BitFaster.Caching.Atomic;
using CommunityToolkit.HighPerformance;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials.Designs;
using Rasm.Materials.Forming;
using Rasm.Storage.Digests;
using Rasm.Traversals;

namespace Rasm.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed unsafe record ShaderSources(Seq<material_source> Shaders, MaterialListing Listing, Seq<string> Files, UInt128 Digest) {
    internal ShaderSources(Seq<material_source> shipped)
        : this(shipped, MaterialListing.Current, [], ContentKeys.Of(nameof(ShaderSources), static hash => hash.Id(typeof(MaterialLibrary).Assembly.ManifestModule.ModuleVersionId))) { }

    internal static material_source Of(scheduling_shaders shaders, PinnedMemory pins, ReadOnlyMemory<byte> listing)
        => new() { shaders = shaders, listing = (sbyte*)pins.Of(listing), listing_size = (nuint)listing.Length };

    internal static IO<ShaderSources> Read(PinnedMemory pins, Seq<string> files, params Seq<material_source> shipped)
        => files.FoldM(new ShaderSources(shipped),
            (held, file) =>
                from path in IO.lift(() => Path.GetFullPath(file))
                from code in MaterialReason.Found(path, IO.liftAsync(environment => File.ReadAllBytesAsync(path, environment.Token)))
                from listing in IO.liftAsync(environment => File.ReadAllBytesAsync(Path.ChangeExtension(path, ".json"), environment.Token))
                    .Catch(static error => MaterialReason.IsAbsent(error), static _ => IO.pure("{}"u8.ToArray()))
                let shaders = shipped.IsEmpty ? new scheduling_shaders { path = pins.Text(path) } : new scheduling_shaders { bytes = pins.Of<byte>(code), size = (nuint)code.Length }
                select new ShaderSources(held.Shaders.Add(Of(shaders, pins, listing)), held.Listing.With(MaterialListing.Read(listing)), held.Files.Add(path),
                    ContentKeys.Of(nameof(ShaderSources), hash => hash.Integer(held.Digest).Bytes(code).Bytes(listing))));
}

public abstract unsafe class MaterialLibrary : IDisposable {
    private sealed class Processor(material_interface* table, NativeResource native, ShaderSources sources, bool retained = false) : MaterialLibrary(table, native, sources, retained);

    internal delegate (scheduling_status Status, T Value) LibraryCall<T>(material_library* library, void** error);
    internal delegate scheduling_status Creation<T>(material_library* library, T** made, void** error) where T : unmanaged;

    private static readonly Lazy<nint> s_table = Matched(NativeMethods.InterfaceDigest, NativeMethods.material_interface_verify, static () => (nint)NativeMethods.material_interface_read());
    private static readonly AtomicFactory<nint, MaterialLibrary> s_processor = new();
    private readonly NativeResource _lifetime;
    private bool _closed;

    internal material_interface* Table { get; }
    internal NativeResource Native { get; }
    public MaterialListing Listing { get; }
    public Seq<string> ShaderLibraries { get; }
    public UInt128 Digest { get; }

    private protected MaterialLibrary(material_interface* table, NativeResource native, ShaderSources sources, bool retained) {
        Table = table;
        (Native, Listing, ShaderLibraries, Digest) = (native, sources.Listing, sources.Files, sources.Digest);
        _lifetime = retained ? new NativeResource(native.DangerousGetHandle(), static _ => { }, native) : native;
    }

    public bool IsClosed => Volatile.Read(ref _closed);
    internal Fin<Unit> Active => IsClosed ? Error.New(new ObjectDisposedException(GetType().Name)) : unit;

    private protected ShaderSources Sources => new([], Listing, ShaderLibraries, Digest);
    internal virtual MaterialLibrary Retained() => new Processor(Table, Native, Sources, retained: true);

    // --- [OPENING]

    internal static Fin<MaterialLibrary> BuiltIn
        => Try.lift(static () => s_processor.GetValue(s_table.Value, static _ => {
            using PinnedMemory pins = new();
            return Opened(pins, new ShaderSources([])).ThrowIfFail();
        }).Retained()).Run().MapFail(Located);

    public static IO<MaterialLibrary> Default => IO.lift(static () => BuiltIn);

    public static IO<MaterialLibrary> For(MaterialDesign design)
        => IO.lift(() => design.Library.Match(Succ: static library => library.Retained(), Fail: static _ => BuiltIn));

    public static IO<MaterialLibrary> Open(Seq<string> shaderLibraries = default)
        => (from pins in use(static () => new PinnedMemory())
            from sources in ShaderSources.Read(pins, shaderLibraries)
            from library in Apart(_ => Opened(pins, sources))
            select library).Bracket().MapFail(Located);

    private static Fin<MaterialLibrary> Opened(PinnedMemory pins, ShaderSources sources) {
        material_interface* table = (material_interface*)s_table.Value;
        return Opened(table, queue: null, pins, sources, opening: null).Map<MaterialLibrary>(native => new Processor(table, native, sources));
    }

    internal static Lazy<nint> Matched(ulong expected, Func<ulong, scheduling_status> verify, Func<nint> read)
        => new(() => verify(expected) is scheduling_status.done ? read() : throw new InvalidOperationException($"{nameof(material_interface)} rejected headers 0x{expected:X16}"),
            LazyThreadSafetyMode.PublicationOnly);

    internal static Fin<NativeResource> Opened(material_interface* table, void* queue, PinnedMemory pins, ShaderSources sources, scheduling_opening* opening)
        => Answered(table, library: null, (_, error) => {
            material_library* made = null;
            scheduling_status status = table->library_open(
                queue, pins.Of<material_source>(sources.Shaders.ToArray()), (nuint)sources.Shaders.Count, opening, &made, error);
            return (status, (nint)made);
        }, nameof(MaterialLibrary)).Map(made => new NativeResource(made, address => table->library_destroy((material_library*)address)));

    internal static Error Located(Error error)
        => error.HasException<DllNotFoundException>() || error.HasException<EntryPointNotFoundException>()
            ? Fault.Of(MaterialReason.Missing, nameof(MaterialLibrary), inner: error) : error;

    // --- [CALLS]

    public IO<(NodaTime.Duration Longest, NodaTime.Duration Total, ulong PeakBytes)> Usage
        => IO.lift(() => Active.Bind(_ => Called((library, _) => {
            scheduling_usage usage = Table->library_usage_read(library);
            return (scheduling_status.done, (NodaTime.Duration.FromSeconds(usage.longest), NodaTime.Duration.FromSeconds(usage.seconds), usage.peak));
        }, nameof(Usage))));

    internal Fin<T> Called<T>(LibraryCall<T> call, object subject) => Try.lift(() => Native.Retained(address => Answered(Table, (material_library*)address, call, subject))).Run();

    internal Fin<T> Created<TNative, T>(Creation<TNative> call, object subject, Func<nint, T> create) where TNative : unmanaged
        => Try.lift(() => Native.Retained(address => Answered(Table, (material_library*)address, (library, error) => {
            TNative* made = null;
            return (call(library, &made, error), (nint)made);
        }, subject).Map(create))).Run();

    internal static Vector3 Daylight(shading_surface_properties surface)
        => surface.fluorescence[3] > 0f ? ((material_interface*)s_table.Value)->daylight_read(&surface) : default;

    internal static Vector4 Derived(ref material_texel texel, MaterialProperty property) {
        Vector4 value;
        fixed (material_texel* source = &texel)
            ((material_interface*)s_table.Value)->texel_value(source, property, &value);
        return value;
    }

    private static Fin<T> Answered<T>(material_interface* table, material_library* library, LibraryCall<T> call, object subject) {
        void* error = null;
        try {
            (scheduling_status status, T value) = call(library, &error);
            return status switch {
                scheduling_status.done => value,
                scheduling_status.cancelled => Errors.Cancelled,
                scheduling_status.missing => Refused(MaterialReason.Missing, subject, table, error),
                scheduling_status.invalid => Refused(MaterialReason.Invalid, subject, table, error),
                scheduling_status.unsupported => Refused(MaterialReason.Unsupported, subject, table, error),
                scheduling_status.failed or scheduling_status.diverged => Refused(MaterialReason.Failed, subject, table, error),
                scheduling_status.out_of_memory => Refused(MaterialReason.OutOfMemory, subject, table, error),
                scheduling_status.timed_out => Refused(MaterialReason.Stalled, subject, table, error),
                scheduling_status.interrupted => Refused(MaterialReason.Interrupted, subject, table, error),
            };
        } finally {
            table->error_destroy(error);
        }
    }

    private static Error Refused(MaterialReason reason, object subject, material_interface* table, void* error)
        => error is null ? Fault.Of(reason, subject) : MaterialRefusal.Of(table->error_read(error), reason, subject);

    internal static IO<T> Apart<T>(Func<EnvIO, Fin<T>> call)
        => IO.liftAsync(env => Task.Factory.StartNew(() => call(env), CancellationToken.None, TaskCreationOptions.LongRunning, TaskScheduler.Default)).Bind(static outcome => IO.lift(outcome));

    internal static string Text(Option<string> text) => text.IfNone("");
    internal static string Text(sbyte* text) => Encoding.UTF8.GetString(MemoryMarshal.CreateReadOnlySpanFromNullTerminated((byte*)text));

    // --- [MATERIALS]

    public Fin<MaterialDesign> Design(string text, Option<string> origin = default) => Active.Bind(_ => MaterialDesign.Of(this, text, origin));
    public IO<MaterialProgram> Compile(MaterialDesign design, Func<MaterialImage, IO<PixelFrame>>? opened = null)
        => MaterialProgram.Compiled(this, design, opened ?? (static image => image.Open()));

    // --- [TEXTURES]

    internal virtual int LargestSide => MetalInterface.imaging_pixel_maximum_texture_side;

    public IO<SurfaceTexture> Texture(PixelExtent extent, int lanes = 4, TextureScalar scalar = TextureScalar.Float32)
        => IO.lift(() => from active in Active
                         from valid in Fault.Unless(lanes is >= 1 and <= 4, MaterialReason.Invalid, lanes)
                         from texture in Allocated(extent, lanes, scalar, mapped: true)
                         select texture);
    public IO<SurfaceTexture> Texture(PixelFrame picture) => IO.lift(() => Active.Bind(_ => Filled(picture, picture.Content.Encoding.Map(static _ => ColorEncoding.LinearSrgb))));

    internal virtual Fin<SurfaceTexture> Allocated(PixelExtent extent, int lanes, TextureScalar scalar, bool mapped)
        => MemoryTexture.Of(extent, Width(lanes), scalar);

    private static int Width(int lanes) => lanes is 3 ? 4 : lanes;

    internal virtual Fin<SurfaceTexture> Filled(PixelFrame picture, Option<ColorEncoding> straight)
        => picture.Content is PixelContent.Values { Whole: true }
            ? MemoryTexture.Of(picture.Extent, 1, TextureScalar.Uint32, texture => picture.CopyTo(texture.Texels<uint>()))
            : MemoryTexture.Of(picture.Extent, 4, TextureScalar.Float32, texture =>
                picture.Read(straight.IsSome ? AlphaConvention.Straight : AlphaConvention.Associated, (top, rows) => {
                    int height = rows.Length / picture.Extent.Width;
                    rows.AsSpan2D(height, picture.Extent.Width).CopyTo(texture.Texels<Vector4>()[top..(top + height), ..]);
                }, straight));

    internal virtual Fin<SurfaceTexture> Taken(void* texture)
        => MemoryTexture.Lent(*(shading_texture_memory*)texture).Bind(made => MemoryTexture.Of(made.Extent, (int)made.Memory.lanes, made.Memory.scalar, kept => {
            made.Texels<byte>().CopyTo(kept.Texels<byte>());
            return unit;
        }));

    internal virtual void* Address(SurfaceTexture texture, PinnedMemory pins)
        => texture is MemoryTexture held ? pins.Of<shading_texture_memory>(held.Memory) : throw Foreign(texture);

    internal void* Address(Option<SurfaceTexture> texture, PinnedMemory pins) => (void*)texture.Map(held => (nint)Address(held, pins)).IfNone(0);

    private protected static Exception Foreign(SurfaceTexture texture) => Fault.Of(MaterialReason.Invalid, texture.GetType().Name).ToErrorException();

    internal virtual Fin<long> Rows(int width, Seq<int> lanes, int share) {
        GCMemoryInfo memory = GC.GetGCMemoryInfo();
        long bytes = lanes.Sum(count => MemoryTexture.RowBytes(width, Width(count), TextureScalar.Float32));
        return long.Max(1L, (memory.TotalAvailableMemoryBytes - memory.MemoryLoadBytes) / share / long.Max(1L, bytes));
    }

    // --- [CLEANUP]

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        if (disposing && !Interlocked.Exchange(ref _closed, value: true))
            _lifetime.Dispose();
    }
}
