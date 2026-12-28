using System.Numerics;
using System.Runtime.InteropServices;
using System.Text;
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
    internal static material_source Of(scheduling_shaders shaders, PinnedMemory pins, ReadOnlyMemory<byte> listing)
        => new() { shaders = shaders, listing = (sbyte*)pins.Of(listing), listing_size = (nuint)listing.Length };

    internal static IO<ShaderSources> Read(PinnedMemory pins, Seq<string> files, params Seq<material_source> shipped)
        => files.FoldM(new ShaderSources(shipped, MaterialListing.Current, [], ContentKeys.Of(nameof(ShaderSources), static hash => hash.Id(typeof(MaterialLibrary).Assembly.ManifestModule.ModuleVersionId))),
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
    private sealed class Processor(material_interface* table, NativeResource native, ShaderSources sources) : MaterialLibrary(table, native, sources);

    internal delegate (scheduling_status Status, T Value) LibraryCall<T>(material_library* library, void** error);

    private static readonly Lazy<nint> s_table = new(static () => Matched(NativeMethods.material_interface_verify(NativeMethods.InterfaceDigest), static () => (nint)NativeMethods.material_interface_read()));

    private static readonly Lazy<Fin<MaterialLibrary>> s_default = new(static () => Open().RunSafe());

    internal material_interface* Table { get; }

    internal NativeResource Native { get; }

    public MaterialListing Listing { get; }

    public Seq<string> ShaderLibraries { get; }

    public UInt128 Digest { get; }

    public bool IsClosed => Native.IsClosed;

    private protected MaterialLibrary(material_interface* table, NativeResource native, ShaderSources sources) {
        Table = table;
        (Native, Listing, ShaderLibraries, Digest) = (native, sources.Listing, sources.Files, sources.Digest);
    }

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        if (disposing)
            Native.Dispose();
    }

    // --- [OPENING]

    public static IO<MaterialLibrary> Default => IO.lift(static () => s_default.Value);

    public static IO<MaterialLibrary> For(MaterialDesign design) => design.Library.Match(Succ: IO.pure, Fail: static _ => Default);

    public static IO<MaterialLibrary> Open(Seq<string> shaderLibraries = default)
        => Located((from pins in use(static () => new PinnedMemory())
                    from sources in ShaderSources.Read(pins, shaderLibraries)
                    from library in Apart(_ => {
                        material_interface* table = (material_interface*)s_table.Value;
                        return Opened(table, queue: null, pins, sources, opening: null).Map<MaterialLibrary>(native => new Processor(table, native, sources));
                    })
                    select library).Bracket());

    internal static nint Matched(scheduling_status status, Func<nint> read)
        => status is scheduling_status.done ? read() : throw new InvalidOperationException($"{nameof(material_interface)} rejected headers 0x{NativeMethods.InterfaceDigest:X16}");

    internal static Vector3 Daylight(shading_surface_properties surface)
        => surface.fluorescence[3] > 0f ? ((material_interface*)s_table.Value)->daylight_read(&surface) : default;

    internal static Fin<NativeResource> Opened(material_interface* table, void* queue, PinnedMemory pins, ShaderSources sources, scheduling_opening* opening)
        => Answered(table, library: null, (_, error) => {
            material_library* made = null;
            scheduling_status status = table->library_open(
                queue, pins.Of<material_source>(sources.Shaders.ToArray()), (nuint)sources.Shaders.Count, opening, &made, error);
            return (status, (nint)made);
        }, nameof(MaterialLibrary)).Map(made => new NativeResource(made, address => table->library_destroy((material_library*)address)));

    internal static IO<T> Located<T>(IO<T> opened)
        => opened.MapFail(static error => error.HasException<DllNotFoundException>() || error.HasException<EntryPointNotFoundException>()
            ? Fault.Of(MaterialReason.Missing, nameof(MaterialLibrary), inner: error) : error);

    // --- [CALLS]

    internal Fin<T> Called<T>(LibraryCall<T> call, object subject) => Native.Retained(address => Answered(Table, (material_library*)address, call, subject));

    internal Fin<T> Created<T>(LibraryCall<nint> call, object subject, Func<nint, T> create) => Called(call, subject).Map(create);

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

    private static Error Refused(MaterialReason reason, object subject, material_interface* table, void* error) {
        Error Described(material_diagnostic detail) => MaterialRefusal.Of(detail).IfNone(() => {
            string message = Text(detail.message);
            object at = Text(detail.place) switch { "" => subject, var place => place };
            return message.Length > 0 && (reason == MaterialReason.Missing || reason == MaterialReason.Unsupported)
                ? Error.New(0, message, Fault.Of(reason, at))
                : Fault.Of(reason, at, inner: Error.New(message));
        });
        return error is null ? Fault.Of(reason, subject) : Described(table->error_read(error));
    }

    internal static IO<T> Apart<T>(Func<EnvIO, Fin<T>> call)
        => IO.liftAsync(env => Task.Factory.StartNew(() => call(env), CancellationToken.None, TaskCreationOptions.LongRunning, TaskScheduler.Default)).Bind(static outcome => IO.lift(outcome));

    internal static string Text(Option<string> text) => text.IfNone("");

    internal static string Text(sbyte* text) => Encoding.UTF8.GetString(MemoryMarshal.CreateReadOnlySpanFromNullTerminated((byte*)text));

    // --- [MATERIALS]

    public Fin<MaterialDesign> Design(string text, Option<string> origin = default) => MaterialDesign.Of(this, text, origin);

    public IO<MaterialProgram> Compile(MaterialDesign design, Func<MaterialImage, IO<PixelFrame>>? opened = null) => MaterialProgram.Compiled(this, design, opened ?? (static image => image.Open()));

    // --- [TEXTURES]

    internal virtual int LargestSide => MaterialTypes.imaging_pixel_maximum_texture_side;

    public IO<SurfaceTexture> Texture(PixelExtent extent, int lanes = 4, TextureScalar scalar = TextureScalar.Float32) => IO.lift(() => Allocated(extent, lanes, scalar, mapped: true));

    public IO<SurfaceTexture> Texture(PixelFrame picture) => IO.lift(() => Filled(picture, picture.Content.Encoding.Map(static _ => ColorEncoding.LinearSrgb)));

    internal virtual Fin<SurfaceTexture> Allocated(PixelExtent extent, int lanes, TextureScalar scalar, bool mapped)
        => MemoryTexture.Of(extent, lanes is 3 ? 4 : lanes, scalar).Map<SurfaceTexture>(static made => made);

    internal virtual Fin<SurfaceTexture> Filled(PixelFrame picture, Option<ColorEncoding> straight)
        => picture.Content is PixelContent.Values { Whole: true }
            ? from numbers in picture.UInt32Samples.ToFin(Fault.Of(ImagingReason.Missing, nameof(PixelFrame.UInt32Samples)))
              from texture in Allocated(picture.Extent, 1, TextureScalar.Uint32, mapped: true)
              let copied = fun(() => numbers.Span.CopyTo(texture.Texels<uint>()))()
              select texture
            : from texture in Allocated(picture.Extent, 4, TextureScalar.Float32, mapped: true)
              from filled in picture.Read(straight.IsSome ? AlphaConvention.Straight : AlphaConvention.Associated, (top, rows) => {
                  int height = rows.Length / picture.Extent.Width;
                  rows.AsSpan2D(height, picture.Extent.Width).CopyTo(texture.Texels<Vector4>()[top..(top + height), ..]);
              }, straight)
              select texture;

    internal virtual Fin<SurfaceTexture> Taken(void* texture)
        => from made in MemoryTexture.Lent(*(shading_texture_memory*)texture)
           from kept in MemoryTexture.Of(made.Extent, (int)made.Memory.lanes, made.Memory.scalar)
           let copied = fun(() => made.Texels<byte>().CopyTo(kept.Texels<byte>()))()
           select (SurfaceTexture)kept;

    internal virtual void* Address(SurfaceTexture texture, PinnedMemory pins)
        => texture is MemoryTexture held ? pins.Of<shading_texture_memory>(new[] { held.Memory }) : throw Foreign(texture);

    internal void* Address(Option<SurfaceTexture> texture, PinnedMemory pins) => (void*)texture.Map(held => (nint)Address(held, pins)).IfNone(0);

    private protected static Exception Foreign(SurfaceTexture texture) => Fault.Of(MaterialReason.Invalid, texture.GetType().Name).ToErrorException();

    internal virtual Fin<long> Rows(int width, Seq<int> lanes, int share) {
        GCMemoryInfo memory = GC.GetGCMemoryInfo();
        return (memory.TotalAvailableMemoryBytes - memory.MemoryLoadBytes) / share / ((long)width * sizeof(float) * lanes.Sum(static count => count));
    }

    // --- [USAGE]

    public IO<(NodaTime.Duration Longest, NodaTime.Duration Total, ulong PeakBytes)> Usage
        => IO.lift(() => Called((library, _) => {
            scheduling_usage usage = Table->library_usage_read(library);
            return (scheduling_status.done, (NodaTime.Duration.FromSeconds(usage.longest), NodaTime.Duration.FromSeconds(usage.seconds), usage.peak));
        }, nameof(Usage)));
}
