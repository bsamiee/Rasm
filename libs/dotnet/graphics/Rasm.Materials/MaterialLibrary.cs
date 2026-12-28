using System.ComponentModel;
using System.IO.Hashing;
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

namespace Rasm.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Stages and their listing, with the code that forms them. Every design belongs to one. This one forms on the processor of any system")]
public unsafe class MaterialLibrary : IDisposable {
    internal delegate (material_status Status, T Value) LibraryCall<T>(material_library* library, material_error** error);

    private static readonly Lazy<nint> s_table = new(static () => Matched(NativeMethods.material_interface_resolve(NativeMethods.InterfaceDigest)));

    private static readonly Lazy<Fin<MaterialLibrary>> s_default = new(static () => Open().RunSafe());

    [Description("Operations of the build it was opened from. What one build made goes to that build alone")]
    internal material_interface* Table { get; }

    internal NativeResource Native { get; }

    [Description("Records of every library that was opened, a later one taking the place of an earlier of the same name")]
    public MaterialListing Listing { get; }

    [Description("Changes with whatever decides how its designs form, which tells apart a result kept from another build")]
    public UInt128 Digest { get; }

    public bool IsClosed => Native.IsClosed;

    internal MaterialLibrary(material_interface* table, NativeResource native, MaterialListing listing, UInt128 digest) => (Table, Native, Listing, Digest) = (table, native, listing, digest);

    public void Dispose() => Release();

    private protected virtual void Release() => Native.Dispose();

    // --- [OPENING]

    [Description("The one that designs read without a library belong to")]
    public static IO<MaterialLibrary> Default => IO.lift(static () => s_default.Value);

    public static IO<MaterialLibrary> Open()
        => Located(Apart(static _ => {
            material_interface* table = (material_interface*)s_table.Value;
            return Opened(table, null, null, 0, null).Map(native => new MaterialLibrary(table, native, MaterialListing.Current,
                new XxHash128().Id(typeof(MaterialLibrary).Assembly.ManifestModule.ModuleVersionId).GetCurrentHashAsUInt128()));
        }));

    internal static nint Matched(material_interface* table)
        => table is null ? throw new InvalidOperationException($"{nameof(material_interface)} rejected headers 0x{NativeMethods.InterfaceDigest:X16}") : (nint)table;

    internal static Fin<NativeResource> Opened(material_interface* table, void* queue, material_shaders* sources, int count, scheduling_opening* opening)
        => Answered(table, null, (_, error) => {
            material_library* made = null;
            material_status status = table->library_open(NativeMethods.InterfaceDigest, queue, sources, (nuint)count, opening, &made, error);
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
            _ => MaterialRefusal.Of(error).IfNone(() => Fault.Of(reason, Text(error->place) switch { "" => subject, var place => place }, inner: Error.New(Text(error->message)))),
        };

    [Description("Runs a call that forms or compiles on a thread of its own")]
    internal static IO<T> Apart<T>(Func<EnvIO, Fin<T>> call)
        => IO.liftAsync(env => Task.Factory.StartNew(() => call(env), CancellationToken.None, TaskCreationOptions.LongRunning, TaskScheduler.Default)).Bind(static outcome => IO.lift(outcome));

    internal static string Text(sbyte* text) => Encoding.UTF8.GetString(MemoryMarshal.CreateReadOnlySpanFromNullTerminated((byte*)text));

    // --- [MATERIALS]

    [Description("Reads the text a design is saved as, or a Weaving Information File as a cotton cloth. Its relative paths start from the origin")]
    public Fin<MaterialDesign> Design(string text, Option<string> origin = default) => MaterialDesign.Of(this, text, origin);

    [Description("Compiles a design of any library, to be formed on any number of domains. Pictures it names are read from their files unless a reader is given")]
    public IO<MaterialProgram> Compile(MaterialDesign design, Func<MaterialImage, IO<PixelFrame>>? opened = null) => MaterialProgram.Compiled(this, design, opened ?? (static image => image.Open()));

    // --- [TEXTURES]

    [Description("Longest side of a texture")]
    internal virtual int LargestSide => MaterialTypes.pixel_maximum_texture_side;

    [Description("Texture its programs read or fill, and the CPU writes in place. It holds whatever was there before. Three lanes lie in four")]
    public IO<SurfaceTexture> Texture(PixelExtent extent, int lanes = 4, texture_scalar scalar = texture_scalar.float32) => IO.lift(() => Allocated(extent, lanes, scalar, mapped: true));

    [Description("Texture filled from a picture, colors in linear Rec. 709 and apart from their alpha, values as they are")]
    public IO<SurfaceTexture> Texture(PixelFrame picture) => IO.lift(() => Filled(picture, picture.Content.Encoding.Map(static _ => ColorEncoding.LinearSrgb)));

    internal virtual Fin<SurfaceTexture> Allocated(PixelExtent extent, int lanes, texture_scalar scalar, bool mapped)
        => MemoryTexture.Of(extent, lanes is 3 ? 4 : lanes, scalar).Map<SurfaceTexture>(static made => made);

    internal virtual Fin<SurfaceTexture> Filled(PixelFrame picture, Option<ColorEncoding> straight)
        => from texture in Allocated(picture.Extent, 4, texture_scalar.float32, mapped: true)
           from filled in picture.Read(straight.IsSome ? AlphaConvention.Straight : AlphaConvention.Associated, (top, rows) => {
               int height = rows.Length / picture.Extent.Width;
               rows.AsSpan2D(height, picture.Extent.Width).CopyTo(texture.Texels<Vector4>()[top..(top + height), ..]);
           }, straight)
           select texture;

    [Description("Texture a native call of this library made, to be kept after what made it is gone")]
    internal virtual Fin<SurfaceTexture> Taken(void* texture)
        => from made in MemoryTexture.Lent(*(texture_memory*)texture)
           from kept in MemoryTexture.Of(made.Extent, (int)made.Memory.lanes, made.Memory.scalar)
           let copied = fun(() => made.Texels<byte>().CopyTo(kept.Texels<byte>()))()
           select (SurfaceTexture)kept;

    [Description("What a native call of this library takes for a texture")]
    internal virtual void* Address(SurfaceTexture texture, PinnedMemory pins)
        => texture is MemoryTexture held ? pins.Of<texture_memory>(new[] { held.Memory }) : throw Foreign(texture);

    internal void* Address(Option<SurfaceTexture> texture, PinnedMemory pins) => (void*)texture.Map(held => (nint)Address(held, pins)).IfNone(0);

    private protected static Exception Foreign(SurfaceTexture texture) => Fault.Of(MaterialReason.Invalid, texture.GetType().Name).ToErrorException();

    [Description("Rows of this width that a share of the free memory holds, one texture of floats for each count of lanes")]
    internal virtual Fin<long> Rows(int width, Seq<int> lanes, int share) {
        GCMemoryInfo memory = GC.GetGCMemoryInfo();
        return (memory.TotalAvailableMemoryBytes - memory.MemoryLoadBytes) / share / ((long)width * sizeof(float) * lanes.Sum());
    }

    // --- [USAGE]

    [Description("Longest and whole time its commands took, and the most memory its work held")]
    public IO<(NodaTime.Duration Longest, NodaTime.Duration Total, ulong PeakBytes)> Usage
        => IO.lift(() => Called((library, _) => {
            scheduling_usage usage = Table->library_usage_read(library);
            return (material_status.done, (NodaTime.Duration.FromSeconds(usage.longest), NodaTime.Duration.FromSeconds(usage.seconds), usage.peak));
        }, nameof(Usage)));
}
