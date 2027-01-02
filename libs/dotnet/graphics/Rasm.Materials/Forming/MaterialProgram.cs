using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Materials.Designs;
using Rasm.Materials.Maps;
using Rasm.Storage.Files;
using Rasm.Traversals;

namespace Rasm.Materials.Forming;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly record struct PictureKey(string Path, bool Color, int Page, Option<string> Layer, Option<FileStamp> Stamp) {
    internal static PictureKey Of(MaterialImage image) => new(image.Path, image.Color, image.Page, image.Layer, image.Picture.IsSome ? None : FileStamp.At(image.Path));
}

internal sealed class DesignTextures(Seq<PictureKey> order, HashMap<PictureKey, SurfaceTexture> textures) : IDisposable {
    internal Seq<SurfaceTexture> Textures => order.Choose(textures.Find);

    internal static IO<DesignTextures> Of(MaterialDesign design, MaterialLibrary library, Func<MaterialImage, IO<PixelFrame>> opened, params Seq<DesignTextures> known)
        => (from shown in IO.lift(() => design.Images.Map(static image => (Key: PictureKey.Of(image), Image: image)).Strict())
            from textures in shown.DistinctBy(static row => row.Key).MapM(row => use(known.Choose(held => held.Texture(row.Key)).Head.Match(
                Some: IO.pure,
                None: () => row.Image.Picture.Match(Some: IO.pure, None: () => opened(row.Image)).Bind(frame =>
                    library.Texture(row.Image.Color || frame.Content is PixelContent.Values ? frame : frame.As(new PixelContent.Values())))))
                .Map(texture => (row.Key, texture)))
            select new DesignTextures(shown.Map(static row => row.Key).Strict(), toHashMap(textures))).BracketFail();

    internal bool Shows(MaterialDesign design) => design.Images.Map(PictureKey.Of) == order;

    private Option<SurfaceTexture> Texture(PictureKey key) => textures.Find(key).Bind(static texture => texture.Retain());

    internal Unit Detached() => textures.Values.Iter(static texture => ignore(texture.Detached()));

    public void Dispose() => ignore(textures.Values.Iter(static texture => texture.Dispose()));
}

public sealed unsafe class MaterialProgram : IDisposable {
    internal delegate scheduling_status ProgramCall(material_program* program, void** error);

    private readonly Func<MaterialImage, IO<PixelFrame>> _opened;

    internal NativeResource Native { get; }
    internal DesignTextures Pictures { get; }
    public MaterialLibrary Library { get; }
    public MaterialDesign Design { get; }
    public UnitsNet.Length Width { get; }

    private MaterialProgram(nint program, MaterialLibrary library, MaterialDesign design, DesignTextures pictures, Func<MaterialImage, IO<PixelFrame>> opened) {
        (Library, Design, Pictures, _opened) = (library, design, pictures, opened);
        Native = new NativeResource(program, address => {
            library.Table->program_destroy((material_program*)address);
            pictures.Dispose();
            library.Dispose();
        }, library.Native);
        Width = UnitsNet.Length.FromMeters(Usual.placement.texel);
    }

    // --- [COMPILATION]

    internal static IO<MaterialProgram> Compiled(MaterialLibrary source, MaterialDesign design, Func<MaterialImage, IO<PixelFrame>> opened, params Seq<DesignTextures> known)
        => (from library in use(IO.lift(() => source.Active.Map(_ => source.Retained())))
            from own in IO.lift(design.Under(library))
            from held in IO.lift(own.Bound)
            from pictures in use(DesignTextures.Of(own, library, opened, known))
            from program in MaterialLibrary.Apart(_ => held.Retained(() => library.Created<material_program, MaterialProgram>((_, made, error) => {
                using PinnedMemory pins = new();
                nint[] textures = [.. pictures.Textures.Map(texture => (nint)library.Address(texture, pins))];
                return library.Table->design_compile(held.Native, (void**)pins.Of<nint>(textures), (nuint)textures.Length, null, made, error);
            }, own.Steps.Map(static step => step.Place), made => new MaterialProgram(made, library, own, pictures, opened))))
            select program).BracketFail();

    public IO<MaterialProgram> With(MaterialDesign design) => Compiled(Library, design, _opened, Pictures);

    internal bool Shows(MaterialDesign design) => Design == design && Pictures.Shows(design);

    internal Fin<Unit> Called(ProgramCall call, object subject)
        => Native.Retained(address => Library.Called((_, error) => (call((material_program*)address, error), unit), subject));

    // --- [FORMING]

    internal material_domain Usual => Domain(UnitsNet.Length.Zero, PixelExtent.Single);
    public IO<MaterialSpacings> Spacings => MaterialSpacings.Of(this);

    public Seq<UnitsNet.Length> Radii
        => Native.Retained(address => {
            nuint count = Library.Table->program_radii_read((material_program*)address, null, 0);
            float[] radii = new float[count];
            fixed (float* first = radii)
                _ = Library.Table->program_radii_read((material_program*)address, first, count);
            return toSeq(radii).Map(static radius => UnitsNet.Length.FromMeters(radius)).Strict();
        });

    internal material_domain Domain(UnitsNet.Length width, PixelExtent extent)
        => Native.Retained(address => Library.Table->program_domain_read((material_program*)address, (float)width.Meters, (uint)extent.Width, (uint)extent.Height));

    public IO<MaterialRaster> Raster(MaterialDomain domain, float memory = 0f, WorkPace? pace = null) => MaterialRaster.Of(this, domain, memory, pace ?? WorkPace.Shared);
    public IO<MaterialSampler> Sampler(MaterialDomain.Tile domain, ulong memory = 0ul, WorkPace? pace = null) => MaterialSampler.Of(this, domain, memory, pace ?? WorkPace.Frame);

    public IO<MaterialMaps> Bake(MaterialDomain domain, Seq<MaterialProperty> properties = default, float memory = 0f, WorkPace? pace = null, Option<IProgress<double>> progress = default)
        => use(Raster(domain, memory, pace)).Bind(raster => raster.Maps(properties, progress: progress)).Bracket();

    public IO<ImmutableArray<Vector4>> Sample(MaterialProperty property, ReadOnlyMemory<Vector3> metersInMaterial, UnitsNet.Length footprint)
        => MaterialLibrary.Apart(_ => {
            Vector4[] values = new Vector4[metersInMaterial.Length];
            return Called((program, error) => {
                fixed (Vector3* points = metersInMaterial.Span)
                fixed (Vector4* sampled = values)
                    return Library.Table->program_sample(program, points, (nuint)values.Length, (float)footprint.Meters, property, sampled, error);
            }, property).Map(_ => ImmutableCollectionsMarshal.AsImmutableArray(values));
        });

    // --- [CLEANUP]

    public void Dispose() => Native.Dispose();
}
