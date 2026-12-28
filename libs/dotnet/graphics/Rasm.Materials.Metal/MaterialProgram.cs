using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using Metal;
using Rasm.ClangSharp;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Materials.Maps;
using Rasm.Metal;
using Rasm.Metal.Commands;
using Rasm.Metal.Textures;

namespace Rasm.Materials.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly record struct PictureKey(string Path, bool Color, DateTime Written, long Length) {
    internal static PictureKey Of(MaterialImage image) => (image.Picture.IsSome, new FileInfo(image.Path)) switch {
        (false, { Exists: true } file) => new(image.Path, image.Color, file.LastWriteTimeUtc, file.Length),
        _ => new(image.Path, image.Color, default, 0L),
    };
}

internal sealed class MaterialPictures(Seq<PictureKey> order, HashMap<PictureKey, TextureLease> leases) : IDisposable {
    internal ImmutableArray<nint> Handles { get; } = [.. order.Map(key => (nint)leases[key].Texture.Handle)];

    internal static IO<MaterialPictures> Of(MaterialDesign design, TexturePool textures, Func<MaterialImage, IO<PixelFrame>> opened, params Seq<MaterialPictures> known)
        => (from shown in IO.lift(() => design.Images.Map(static image => (Key: PictureKey.Of(image), Image: image)).Strict())
            from leases in shown.DistinctBy(static row => row.Key).MapM(row => use(known.Choose(held => held.Lease(row.Key)).Head.Match(
                Some: IO.pure,
                None: () => row.Image.Picture.Match(Some: IO.pure, None: () => opened(row.Image)).Bind(frame => IO.lift(() => Filled(textures, frame, row.Image.Color)))))
                .Map(lease => (row.Key, lease)))
            select new MaterialPictures(shown.Map(static row => row.Key).Strict(), toHashMap(leases))).BracketFail();

    private static Fin<TextureLease> Filled(TexturePool textures, PixelFrame frame, bool color) {
        PixelFrame read = color || frame.Content is PixelContent.Values ? frame : frame.As(new PixelContent.Values());
        return textures.Leased(read, read.Content.Encoding.Map(static _ => ColorMetadata.LinearSrgb.Encoding));
    }

    internal bool Shows(MaterialDesign design) => design.Images.Map(PictureKey.Of) == order;

    private Option<TextureLease> Lease(PictureKey key) => leases.Find(key).Bind(static lease => lease.Retain());

    internal Unit UsedBy(GpuCommands commands) => leases.Values.AsIterable().Iter(lease => ignore(lease.UsedBy(commands)));

    internal Unit Detached() => leases.Values.AsIterable().Iter(static lease => ignore(lease.Detached()));

    public void Dispose() => ignore(leases.Values.AsIterable().Iter(static lease => lease.Dispose()));
}

[Description("A design compiled for one device. Any number of domains are formed from it, at once if asked")]
public sealed unsafe class MaterialProgram : IDisposable {
    internal delegate material_status ProgramCall(material_program* program, material_error** error);

    private readonly Func<MaterialImage, IO<PixelFrame>> _opened;

    internal NativeResource Native { get; }
    internal MaterialLibrary Library { get; }
    internal MaterialPictures Pictures { get; }

    public MaterialDesign Design { get; }

    [Description("Width at which the material shows itself")]
    public UnitsNet.Length Width { get; }

    private MaterialProgram(nint program, MaterialLibrary library, MaterialDesign design, MaterialPictures pictures, Func<MaterialImage, IO<PixelFrame>> opened) {
        (Library, Design, Pictures, _opened) = (library, design, pictures, opened);
        Native = new NativeResource(program, address => {
            MaterialLibrary.Table->program_destroy((material_program*)address);
            pictures.Dispose();
        }, library.Native);
        Width = UnitsNet.Length.FromMeters(Usual.placement.texel);
    }

    public void Dispose() => Native.Dispose();

    // --- [COMPILATION]

    internal static IO<MaterialProgram> Compiled(MaterialLibrary library, MaterialDesign design, Func<MaterialImage, IO<PixelFrame>> opened, params Seq<MaterialPictures> known)
        => (from held in IO.lift(design.Bound)
            from owned in IO.lift(Fault.Unless(ReferenceEquals(held.Library, library), MetalReason.Invalid, nameof(MaterialDesign)))
            from renderer in library.Renderer
            from pictures in use(MaterialPictures.Of(design, renderer.Textures, opened, known))
            from program in MaterialLibrary.Apart(_ => held.Retained(() => library.Created((_, error) => {
                material_program* made = null;
                fixed (nint* textures = pictures.Handles.AsSpan())
                    return (MaterialLibrary.Table->design_compile(held.Native, (void**)textures, (nuint)pictures.Handles.Length, null, &made, error), (nint)made);
            }, design.Steps.Map(static step => step.Place), made => new MaterialProgram(made, library, design, pictures, opened))))
            select program).BracketFail();

    [Description("Compiles another design. What this one compiled and the pictures it shows are kept, so an edited value takes no longer than reading the design")]
    public IO<MaterialProgram> With(MaterialDesign design) => Compiled(Library, design, _opened, Pictures);

    [Description("Whether it was compiled from this design, and from the pictures as their files are now")]
    internal bool Shows(MaterialDesign design) => Design == design && Pictures.Shows(design);

    internal Fin<Unit> Called(ProgramCall call, object subject)
        => Native.Retained(address => Library.Called((_, error) => (call((material_program*)address, error), unit), subject));

    // --- [FORMING]

    [Description("Tile of one texel, at the width the material shows itself")]
    internal material_domain Usual => Domain(UnitsNet.Length.Zero, PixelExtent.Validated(1, 1).ThrowIfFail());

    internal material_domain Domain(UnitsNet.Length width, PixelExtent extent)
        => Native.Retained(address => MaterialLibrary.Table->program_domain_read((material_program*)address, (float)width.Meters, (uint)extent.Width, (uint)extent.Height));

    [Description("Plans a domain and forms nothing yet. Memory is a share of what is free, a quarter where it is 0")]
    public IO<MaterialRaster> Raster(MaterialDomain domain, float memory = 0f, GpuPace? pace = null) => MaterialRaster.Of(this, domain, memory, pace ?? GpuPace.Shared);

    [Description("Lays the material on a part of its plane, to be formed at the points a view shows. Memory is in bytes, 256 MiB where it is 0. Less of it prepares coarser relief")]
    public IO<MaterialSampler> Sampler(MaterialDomain.Tile domain, ulong memory = 0ul, GpuPace? pace = null) => MaterialSampler.Of(this, domain, memory, pace ?? GpuPace.Frame);

    [Description("The regular patterns its design lays, and the tiles on which they close")]
    public IO<MaterialSpacings> Spacings => MaterialSpacings.Of(this);

    [Description("Forms properties of a domain into memory at once, all stored ones where none is named")]
    public IO<MaterialMaps> Bake(MaterialDomain domain, Seq<material_property> properties = default, Option<IProgress<double>> progress = default)
        => (from raster in use(Raster(domain))
            from maps in raster.Maps(properties, progress)
            select maps).Bracket();

    // --- [SAMPLING]

    [Description("Reads single points of the material. What needs a domain, as measured relief, is left out")]
    public IO<ImmutableArray<Vector4>> Sample(material_property property, ReadOnlyMemory<Vector3> metersInMaterial, UnitsNet.Length footprint)
        => MaterialLibrary.Apart(_ => {
            Vector4[] values = new Vector4[metersInMaterial.Length];
            return Called((program, error) => {
                fixed (Vector3* points = metersInMaterial.Span)
                fixed (Vector4* sampled = values)
                    return MaterialLibrary.Table->program_sample(program, points, (nuint)values.Length, (float)footprint.Meters, property, sampled, error);
            }, property).Map(_ => ImmutableCollectionsMarshal.AsImmutableArray(values));
        });

    // --- [TEXTURES]

    internal static TextureShape Shape(PixelExtent extent, int lanes)
        => new(extent, lanes switch { 1 => MTLPixelFormat.R32Float, 2 => MTLPixelFormat.RG32Float, _ => MTLPixelFormat.RGBA32Float }, MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite);

    private static int Stored(int lanes) => lanes switch { 3 => 4, _ => lanes };

    internal static Func<ReadOnlySpan2D<float>> Samples(IMTLTexture texture, PixelExtent extent, int lanes) {
        nint address = texture.Buffer!.Contents + (nint)texture.BufferOffset;
        int width = extent.Width * Stored(lanes);
        int pitch = (int)texture.BufferBytesPerRow / sizeof(float) - width;
        return () => new ReadOnlySpan2D<float>((void*)address, extent.Height, width, pitch);
    }

    internal static PixelFrame Read(IMTLTexture texture, PixelExtent size, int lanes, PixelContent content, Point origin = default, PixelExtent? extent = null) {
        int stored = Stored(lanes);
        Func<ReadOnlySpan2D<float>> samples = Samples(texture, size, lanes);
        return new(origin, size, extent ?? size, content, stored switch {
            4 => pixels => samples().CopyTo(pixels),
            _ => Expanded,
        });

        void Expanded(Span<float> pixels) {
            ReadOnlySpan2D<float> rows = samples();
            Span2D<float> target = pixels.AsSpan2D(size.Width * size.Height, 4);
            target[.., stored..].Clear();
            for (int row = 0; row < size.Height; row++)
                rows.GetRowSpan(row).AsSpan2D(size.Width, stored).CopyTo(target.Slice(row * size.Width, 0, size.Width, stored));
        }
    }
}
