using System.ComponentModel;
using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Materials.Designs;
using Rasm.Materials.Maps;
using Rasm.Traversals;

namespace Rasm.Materials.Forming;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly record struct PictureKey(string Path, bool Color, DateTime Written, long Length) {
    internal static PictureKey Of(MaterialImage image) => (image.Picture.IsSome, new FileInfo(image.Path)) switch {
        (false, { Exists: true } file) => new(image.Path, image.Color, file.LastWriteTimeUtc, file.Length),
        _ => new(image.Path, image.Color, default, 0L),
    };
}

internal sealed class MaterialPictures(Seq<PictureKey> order, HashMap<PictureKey, SurfaceTexture> textures) : IDisposable {
    [Description("One for each picture of the design, in its order")]
    internal Seq<SurfaceTexture> Textures => order.Map(key => textures[key]);

    internal static IO<MaterialPictures> Of(MaterialDesign design, MaterialLibrary library, Func<MaterialImage, IO<PixelFrame>> opened, params Seq<MaterialPictures> known)
        => (from shown in IO.lift(() => design.Images.Map(static image => (Key: PictureKey.Of(image), Image: image)).Strict())
            from textures in shown.DistinctBy(static row => row.Key).MapM(row => use(known.Choose(held => held.Texture(row.Key)).Head.Match(
                Some: IO.pure,
                None: () => row.Image.Picture.Match(Some: IO.pure, None: () => opened(row.Image)).Bind(frame =>
                    library.Texture(row.Image.Color || frame.Content is PixelContent.Values ? frame : frame.As(new PixelContent.Values())))))
                .Map(texture => (row.Key, texture)))
            select new MaterialPictures(shown.Map(static row => row.Key).Strict(), toHashMap(textures))).BracketFail();

    internal bool Shows(MaterialDesign design) => design.Images.Map(PictureKey.Of) == order;

    private Option<SurfaceTexture> Texture(PictureKey key) => textures.Find(key).Bind(static texture => texture.Retain());

    internal Unit Detached() => textures.Values.AsIterable().Iter(static texture => ignore(texture.Detached()));

    public void Dispose() => ignore(textures.Values.AsIterable().Iter(static texture => texture.Dispose()));
}

[Description("A design compiled for one library. Any number of domains are formed from it, at once if asked")]
public sealed unsafe class MaterialProgram : IDisposable {
    internal delegate material_status ProgramCall(material_program* program, material_error** error);

    private readonly Func<MaterialImage, IO<PixelFrame>> _opened;

    internal NativeResource Native { get; }
    internal MaterialPictures Pictures { get; }

    public MaterialLibrary Library { get; }

    [Description("As that library holds it")]
    public MaterialDesign Design { get; }

    [Description("Width at which the material shows itself")]
    public UnitsNet.Length Width { get; }

    private MaterialProgram(nint program, MaterialLibrary library, MaterialDesign design, MaterialPictures pictures, Func<MaterialImage, IO<PixelFrame>> opened) {
        (Library, Design, Pictures, _opened) = (library, design, pictures, opened);
        Native = new NativeResource(program, address => {
            library.Table->program_destroy((material_program*)address);
            pictures.Dispose();
        }, library.Native);
        Width = UnitsNet.Length.FromMeters(Usual.placement.texel);
    }

    public void Dispose() => Native.Dispose();

    // --- [COMPILATION]

    internal static IO<MaterialProgram> Compiled(MaterialLibrary library, MaterialDesign design, Func<MaterialImage, IO<PixelFrame>> opened, params Seq<MaterialPictures> known)
        => (from own in IO.lift(design.Under(library))
            from held in IO.lift(own.Bound)
            from pictures in use(MaterialPictures.Of(own, library, opened, known))
            from program in MaterialLibrary.Apart(_ => held.Retained(() => library.Created((_, error) => {
                using PinnedMemory pins = new();
                nint[] textures = [.. pictures.Textures.Map(texture => (nint)library.Address(texture, pins))];
                material_program* made = null;
                return (library.Table->design_compile(held.Native, (void**)pins.Of<nint>(textures), (nuint)textures.Length, null, &made, error), (nint)made);
            }, own.Steps.Map(static step => step.Place), made => new MaterialProgram(made, library, own, pictures, opened))))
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
        => Native.Retained(address => Library.Table->program_domain_read((material_program*)address, (float)width.Meters, (uint)extent.Width, (uint)extent.Height));

    [Description("Plans a domain and forms nothing yet. Memory is a share of what is free, a quarter where it is 0")]
    public IO<MaterialRaster> Raster(MaterialDomain domain, float memory = 0f, WorkPace? pace = null) => MaterialRaster.Of(this, domain, memory, pace ?? WorkPace.Shared);

    [Description("Lays the material on a part of its plane, to be formed at the points a view shows. Memory is in bytes, 256 MiB where it is 0. Less of it prepares coarser relief")]
    public IO<MaterialSampler> Sampler(MaterialDomain.Tile domain, ulong memory = 0ul, WorkPace? pace = null) => MaterialSampler.Of(this, domain, memory, pace ?? WorkPace.Frame);

    [Description("The regular patterns its design lays, and the tiles on which they close")]
    public IO<MaterialSpacings> Spacings => MaterialSpacings.Of(this);

    [Description("Radii within which its stages read convexity, the least first. Measure an object within these alone, and give a supply for each")]
    public Seq<UnitsNet.Length> Radii
        => Native.Retained(address => {
            nuint count = Library.Table->program_radii_read((material_program*)address, null, 0);
            float[] radii = new float[count];
            fixed (float* first = radii)
                _ = Library.Table->program_radii_read((material_program*)address, first, count);
            return toSeq(radii).Map(static radius => UnitsNet.Length.FromMeters(radius)).Strict();
        });

    [Description("Forms properties of a domain into memory at once, all stored ones where none is named")]
    public IO<MaterialMaps> Bake(MaterialDomain domain, Seq<material_property> properties = default, float memory = 0f, WorkPace? pace = null, Option<IProgress<double>> progress = default)
        => (from raster in use(Raster(domain, memory, pace))
            from maps in raster.Maps(properties, progress: progress)
            select maps).Bracket();

    // --- [SAMPLING]

    [Description("Reads single points of the material. Relief, weather and pictures without an extent of their own span the width the program shows itself at, from the origin on")]
    public IO<ImmutableArray<Vector4>> Sample(material_property property, ReadOnlyMemory<Vector3> metersInMaterial, UnitsNet.Length footprint)
        => MaterialLibrary.Apart(_ => {
            Vector4[] values = new Vector4[metersInMaterial.Length];
            return Called((program, error) => {
                fixed (Vector3* points = metersInMaterial.Span)
                fixed (Vector4* sampled = values)
                    return Library.Table->program_sample(program, points, (nuint)values.Length, (float)footprint.Meters, property, sampled, error);
            }, property).Map(_ => ImmutableCollectionsMarshal.AsImmutableArray(values));
        });
}
