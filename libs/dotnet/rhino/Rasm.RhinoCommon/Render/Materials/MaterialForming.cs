using System.IO.Hashing;
using System.Numerics;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Pixels;
using Rasm.Materials;
using Rasm.Materials.Maps;
using Rasm.Materials.Metal;
using Rasm.Storage.Digests;
using Rhino;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class MaterialForming(TimeProvider clock) : IDesignForming {

    // --- [MAPS]

    public IO<FinishMaps> Maps(MaterialFinish finish)
        => from library in IO.lift(finish.Design.Library)
           from assets in finish.Design.AssetDigest
           select new FinishMaps(
               new XxHash128().Id(typeof(MaterialLibrary).Assembly.ManifestModule.ModuleVersionId).Integer(library.ShaderDigest)
                   .Text(finish.Design.To()).Number(finish.Formed.Meters.ToDouble()).Integer(assets).GetCurrentHashAsUInt128(),
               (texels, properties) => (from extent in IO.lift(PixelExtent.Validated(texels, texels))
                                        from program in use(library.Compile(finish.Design))
                                        from maps in program.Bake(Repeat(finish, extent), properties)
                                        select maps).Bracket());

    public IO<Unit> Write(MaterialFinish finish, int texels, Stream stream)
        => (from library in IO.lift(finish.Design.Library)
            from extent in IO.lift(PixelExtent.Validated(texels, texels))
            from program in use(library.Compile(finish.Design))
            from raster in use(program.Raster(Repeat(finish, extent)))
            from written in raster.Archive(stream, placement: Some<MapPlacement>(new MapPlacement.Tile(Some(finish.Width))))
            select written).Bracket();

    internal static MaterialDomain.Tile Repeat(MaterialFinish finish, PixelExtent extent) => new(extent) { Width = Some(finish.Formed) };

    // --- [PREVIEW]

    public IO<ISurfacePainter> Painter(RhinoDoc document) => MaterialPainter.Open(document, clock);

    // --- [PICTURES]

    public IO<Option<PixelFrame>> Picture(MaterialDesign design, DesignPicture asked)
        => (from library in IO.lift(design.Library)
            from scene in IO.lift(() => Scene(design, asked))
            from drawn in asked.Subject.Match(
                Some: subject => library.Scenes.Follow(subject, scene, asked.Extent),
                None: () => library.Scenes.Draw(scene, asked.Extent).Map(static frame => Some(frame)))
            from picture in drawn.Traverse(frame => use(() => frame).Bind(static held => held.Pixels)).As()
            select picture).Bracket();

    private static Fin<MaterialScene> Scene(MaterialDesign design, DesignPicture asked) {
        MaterialScene scene = MaterialScene.Swatch(design, asked.Width, asked.Extent, asked.Margin) with { Sampling = new SceneSampling { Samples = asked.Samples } };
        return asked.Orthographic
            ? ViewWindow.Centered((float)asked.Width.Meters.ToDouble(), asked.Extent).Map(window => scene with {
                Cameras = [new SceneCamera.Placed(new Camera(Matrix4x4.CreateTranslation(Vector3.UnitZ), new Projection.Orthographic(asked.Extent, window), None))],
            })
            : scene;
    }
}
