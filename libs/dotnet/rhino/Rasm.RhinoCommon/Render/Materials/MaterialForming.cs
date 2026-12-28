using System.Numerics;
using System.Runtime.Versioning;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Pixels;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.Materials.Metal;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class MaterialForming(TimeProvider clock) : IDesignForming {
    private static readonly DesignMaps s_maps = new(static design => MetalMaterials.For(design).Map<MaterialLibrary>(static library => library));

    // --- [DESIGNS]

    public Seq<string> Shaders(MaterialDesign design)
        => design.Library.ToOption().Bind(static library => Optional(library as MetalMaterials)).Map(static library => library.ShaderLibraries).IfNone([]);

    public IO<MaterialDesign> Open(string text, Seq<string> shaders, Option<string> origin)
        => MetalMaterials.Default.Bind(standard => Scopes.Transfer(MetalMaterials.Open(standard.Device, shaderLibraries: shaders), library => IO.lift(() => library.Design(text, origin))));

    // --- [MAPS]

    public IO<FinishMaps> Maps(MaterialFinish finish) => s_maps.Maps(finish);

    [SupportedOSPlatform("macos")]
    public IO<FinishMaps> Maps(MaterialFinish finish, LaidObject surface) => s_maps.Maps(finish, surface);

    public IO<Unit> Write(MaterialFinish finish, int texels, Stream stream) => s_maps.Write(finish, texels, stream);

    // --- [PREVIEW]

    public IO<ISurfacePainter> Painter(RhinoDoc document) => MaterialPainter.Open(document, clock);

    // --- [PICTURES]

    public IO<Option<PixelFrame>> Picture(MaterialDesign design, DesignPicture asked)
        => (from library in MetalMaterials.For(design)
            from scene in IO.lift(() => Scene(design, asked))
            from drawn in asked.Subject.Match(
                Some: subject => library.Scenes.Follow(subject, scene, asked.Extent),
                None: () => library.Scenes.Draw(scene, asked.Extent).Map(static frame => Some(frame)))
            from picture in drawn.Traverse(frame => use(() => frame).Bind(static held => held.Pixels)).As()
            select picture).Bracket();

    private static Fin<MaterialScene> Scene(MaterialDesign design, DesignPicture asked) {
        MaterialScene scene = MaterialScene.Swatch(design, asked.Width, asked.Extent, asked.Margin) with {
            Sampling = asked.Samples.Map(static samples => new SceneSampling { Samples = samples }).IfNone(static () => new SceneSampling()),
        };
        return asked.Orthographic
            ? ViewWindow.Centered((float)asked.Width.Meters.ToDouble(), asked.Extent).Map(window => scene with {
                Cameras = [new SceneCamera.Placed(new Camera(Matrix4x4.CreateTranslation(Vector3.UnitZ), new Projection.Orthographic(asked.Extent, window), None))],
            })
            : scene;
    }
}
