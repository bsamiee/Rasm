using System.ComponentModel;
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

[Description("Shader libraries with their listings, as a library is opened from them. The pins keep them in place until it is")]
internal sealed unsafe record ShaderSources(Seq<material_shaders> Shaders, MaterialListing Listing, Seq<string> Files, UInt128 Digest) {
    internal static material_shaders Of(byte* code, int size, PinnedMemory pins, ReadOnlyMemory<byte> listing)
        => new() { bytes = code, size = (nuint)size, listing = (sbyte*)pins.Of(listing), listing_size = (nuint)listing.Length };

    [Description("Those of a caller after the shipped ones, whose code and listing one build of this package holds for every system")]
    internal static IO<ShaderSources> Read(PinnedMemory pins, Seq<string> files, params Seq<material_shaders> shipped)
        => files.FoldM(new ShaderSources(shipped, MaterialListing.Current, [], ContentKeys.Of(nameof(ShaderSources), static hash => hash.Id(typeof(MaterialLibrary).Assembly.ManifestModule.ModuleVersionId))),
            (held, file) =>
                from path in IO.lift(() => Path.GetFullPath(file))
                from code in MaterialReason.Found(path, IO.liftAsync(environment => File.ReadAllBytesAsync(path, environment.Token)))
                from listing in IO.liftAsync(environment => File.ReadAllBytesAsync(Path.ChangeExtension(path, ".json"), environment.Token))
                    .Catch(static error => MaterialReason.IsAbsent(error), static _ => IO.pure("{}"u8.ToArray()))
                let source = shipped.IsEmpty ? Of(code: null, size: 0, pins, listing) with { path = pins.Text(path) } : Of(pins.Of<byte>(code), code.Length, pins, listing)
                select new ShaderSources(held.Shaders.Add(source), held.Listing.With(MaterialListing.Read(listing)), held.Files.Add(path),
                    ContentKeys.Of(nameof(ShaderSources), hash => hash.Integer(held.Digest).Bytes(code).Bytes(listing))));
}

[Description("Stages and their listing, with the code that forms them. Every design belongs to one. This one forms on the processor of any system")]
public abstract unsafe class MaterialLibrary : IDisposable {
    private sealed class Processor(material_interface* table, NativeResource native, ShaderSources sources) : MaterialLibrary(table, native, sources);

    internal delegate (material_status Status, T Value) LibraryCall<T>(material_library* library, material_error** error);

    private static readonly Lazy<nint> s_table = new(static () => Matched(NativeMethods.material_interface_resolve(NativeMethods.InterfaceDigest)));

    private static readonly Lazy<Fin<MaterialLibrary>> s_default = new(static () => Open().RunSafe());

    [Description("Operations of the build it was opened from. What one build made goes to that build alone")]
    internal material_interface* Table { get; }

    internal NativeResource Native { get; }

    [Description("Records of every library that was opened, a later one taking the place of an earlier of the same name")]
    public MaterialListing Listing { get; }

    [Description("Files of a caller's own stages, presets and chains, beside those every design can use")]
    public Seq<string> ShaderLibraries { get; }

    [Description("Changes with the version of this package and the shader libraries of a caller, and so with how designs form. Equal on every system, on the processor and on a GPU")]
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

    [Description("The one that designs read without a library belong to")]
    public static IO<MaterialLibrary> Default => IO.lift(static () => s_default.Value);

    [Description("The one a design belongs to, else the default")]
    public static IO<MaterialLibrary> For(MaterialDesign design) => design.Library.Match(Succ: IO.pure, Fail: static _ => Default);

    [Description("With presets and chains of a caller's own, each from a listing or from a shader library that has one beside it. The processor opens the native kernel library beside each file, such as plaster.so or libplaster.so for plaster.metallib")]
    public static IO<MaterialLibrary> Open(Seq<string> shaderLibraries = default)
        => Located((from pins in use(static () => new PinnedMemory())
                    from sources in ShaderSources.Read(pins, shaderLibraries)
                    from library in Apart(_ => {
                        material_interface* table = (material_interface*)s_table.Value;
                        return Opened(table, queue: null, pins, sources, opening: null).Map<MaterialLibrary>(native => new Processor(table, native, sources));
                    })
                    select library).Bracket());

    internal static nint Matched(material_interface* table)
        => table is null ? throw new InvalidOperationException($"{nameof(material_interface)} rejected headers 0x{NativeMethods.InterfaceDigest:X16}") : (nint)table;

    internal static Vector3 Daylight(shading_surface_properties surface) {
        fixed (shading_surface_properties* point = &surface) {
            return surface.fluorescence[3] > 0f ? ((material_interface*)s_table.Value)->daylight_read(point) : default;
        }
    }

    internal static Fin<NativeResource> Opened(material_interface* table, void* queue, PinnedMemory pins, ShaderSources sources, scheduling_opening* opening)
        => Answered(table, library: null, (_, error) => {
            material_library* made = null;
            material_status status = table->library_open(
                NativeMethods.InterfaceDigest, queue, pins.Of<material_shaders>(sources.Shaders.ToArray()), (nuint)sources.Shaders.Count, opening, &made, error);
            return (status, (nint)made);
        }, nameof(MaterialLibrary)).Map(made => new NativeResource(made, address => table->library_destroy((material_library*)address)));

    [Description("Says that a system lacks the library in place of what its loader says")]
    internal static IO<T> Located<T>(IO<T> opened)
        => opened.MapFail(static error => error.HasException<DllNotFoundException>() || error.HasException<EntryPointNotFoundException>()
            ? Fault.Of(MaterialReason.Missing, nameof(MaterialLibrary), inner: error) : error);

    // --- [CALLS]

    internal Fin<T> Called<T>(LibraryCall<T> call, object subject) => Native.Retained(address => Answered(Table, (material_library*)address, call, subject));

    internal Fin<T> Created<T>(LibraryCall<nint> call, object subject, Func<nint, T> create) => Called(call, subject).Map(create);

    private static Fin<T> Answered<T>(material_interface* table, material_library* library, LibraryCall<T> call, object subject) {
        material_error* error = null;
        try {
            (material_status status, T value) = call(library, &error);
            return status switch {
                material_status.done => value,
                material_status.cancelled => Errors.Cancelled,
                material_status.missing => Refused(MaterialReason.Missing, subject, error),
                material_status.invalid => Refused(MaterialReason.Invalid, subject, error),
                material_status.unsupported => Refused(MaterialReason.Unsupported, subject, error),
                material_status.failed => Refused(MaterialReason.Failed, subject, error),
                material_status.out_of_memory => Refused(MaterialReason.OutOfMemory, subject, error),
                material_status.stalled => Refused(MaterialReason.Stalled, subject, error),
                material_status.interrupted => Refused(MaterialReason.Interrupted, subject, error),
            };
        } finally {
            table->error_destroy(error);
        }
    }

    private static Error Refused(MaterialReason reason, object subject, material_error* error)
        => (nint)error switch {
            0 => Fault.Of(reason, subject),
            _ => MaterialRefusal.Of(error).IfNone(() => {
                string message = Text(error->message);
                object at = Text(error->place) switch { "" => subject, var place => place };
                return message.Length > 0 && (reason == MaterialReason.Missing || reason == MaterialReason.Unsupported)
                    ? Error.New(0, message, Fault.Of(reason, at))
                    : Fault.Of(reason, at, inner: Error.New(message));
            }),
        };

    [Description("Runs a call that forms or compiles on a thread of its own")]
    internal static IO<T> Apart<T>(Func<EnvIO, Fin<T>> call)
        => IO.liftAsync(env => Task.Factory.StartNew(() => call(env), CancellationToken.None, TaskCreationOptions.LongRunning, TaskScheduler.Default)).Bind(static outcome => IO.lift(outcome));

    [Description("As a row, a document and a native call take a text that can be missing: empty")]
    internal static string Text(Option<string> text) => text.IfNone("");

    internal static string Text(sbyte* text) => Encoding.UTF8.GetString(MemoryMarshal.CreateReadOnlySpanFromNullTerminated((byte*)text));

    // --- [MATERIALS]

    [Description("Reads the text a design is saved as, or a Weaving Information File as a cotton cloth. Its relative paths start from the origin")]
    public Fin<MaterialDesign> Design(string text, Option<string> origin = default) => MaterialDesign.Of(this, text, origin);

    [Description("Compiles a design of any library, to be formed on any number of domains. Pictures it names are read from their files unless a reader is given")]
    public IO<MaterialProgram> Compile(MaterialDesign design, Func<MaterialImage, IO<PixelFrame>>? opened = null) => MaterialProgram.Compiled(this, design, opened ?? (static image => image.Open()));

    // --- [TEXTURES]

    [Description("Longest side of a texture")]
    internal virtual int LargestSide => MaterialTypes.imaging_pixel_maximum_texture_side;

    [Description("Texture its programs read or fill, and the CPU writes in place. It holds whatever was there before. Three lanes lie in four")]
    public IO<SurfaceTexture> Texture(PixelExtent extent, int lanes = 4, TextureScalar scalar = TextureScalar.Float32) => IO.lift(() => Allocated(extent, lanes, scalar, mapped: true));

    [Description("Texture filled from a picture, colors in linear Rec. 709 and apart from their alpha, values as they are")]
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

    [Description("Texture a native call of this library made, to be kept after what made it is gone")]
    internal virtual Fin<SurfaceTexture> Taken(void* texture)
        => from made in MemoryTexture.Lent(*(shading_texture_memory*)texture)
           from kept in MemoryTexture.Of(made.Extent, (int)made.Memory.lanes, made.Memory.scalar)
           let copied = fun(() => made.Texels<byte>().CopyTo(kept.Texels<byte>()))()
           select (SurfaceTexture)kept;

    [Description("What a native call of this library takes for a texture")]
    internal virtual void* Address(SurfaceTexture texture, PinnedMemory pins)
        => texture is MemoryTexture held ? pins.Of<shading_texture_memory>(new[] { held.Memory }) : throw Foreign(texture);

    internal void* Address(Option<SurfaceTexture> texture, PinnedMemory pins) => (void*)texture.Map(held => (nint)Address(held, pins)).IfNone(0);

    private protected static Exception Foreign(SurfaceTexture texture) => Fault.Of(MaterialReason.Invalid, texture.GetType().Name).ToErrorException();

    [Description("Rows of this width that a share of the free memory holds, one texture of floats for each count of lanes")]
    internal virtual Fin<long> Rows(int width, Seq<int> lanes, int share) {
        GCMemoryInfo memory = GC.GetGCMemoryInfo();
        return (memory.TotalAvailableMemoryBytes - memory.MemoryLoadBytes) / share / ((long)width * sizeof(float) * lanes.Sum(static count => count));
    }

    // --- [USAGE]

    [Description("Longest and whole time its commands took, and the most memory its work held")]
    public IO<(NodaTime.Duration Longest, NodaTime.Duration Total, ulong PeakBytes)> Usage
        => IO.lift(() => Called((library, _) => {
            scheduling_usage usage = Table->library_usage_read(library);
            return (material_status.done, (NodaTime.Duration.FromSeconds(usage.longest), NodaTime.Duration.FromSeconds(usage.seconds), usage.peak));
        }, nameof(Usage)));
}
