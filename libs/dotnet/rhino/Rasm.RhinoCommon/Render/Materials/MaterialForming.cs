using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Pixels;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.Materials.Metal;
using Rhino;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Forms designs on the graphics processor of a Mac, lights their pictures as a photographer does and draws a preview at the pixels a view shows")]
public sealed class MaterialForming(TimeProvider clock) : DesignForming {
    public override IO<MaterialLibrary> Library(MaterialDesign design) => MetalMaterials.For(design).Map<MaterialLibrary>(static library => library);

    public override IO<MaterialLibrary> Open(Seq<string> shaderLibraries)
        => MetalMaterials.Default.Bind(standard => MetalMaterials.Open(standard.Device, shaderLibraries: shaderLibraries)).Map<MaterialLibrary>(static library => library);

    public override Option<Func<RhinoDoc, IO<ISurfacePainter>>> Painter => Some<Func<RhinoDoc, IO<ISurfacePainter>>>(document => MaterialPainter.Open(document, clock));

    // --- [PICTURES]

    public override IO<Option<PixelFrame>> Picture(MaterialDesign design, DesignPicture asked)
        => (from library in MetalMaterials.For(design)
            from scene in IO.lift(() => Scene(design, asked))
            let sampling = asked.Samples.Map(static samples => new SceneSampling { Samples = samples }).IfNone(static () => new SceneSampling())
            from drawn in asked.Subject.Match(
                Some: subject => library.Scenes.Follow(subject, scene, asked.Extent, sampling: sampling),
                None: () => library.Scenes.Draw(scene, asked.Extent, sampling).Map(static frame => Some(frame)))
            from picture in drawn.Traverse(frame => use(() => frame).Bind(static held => held.Pixels)).As()
            select picture).Bracket();

    private static Fin<MaterialScene> Scene(MaterialDesign design, DesignPicture asked) {
        MaterialScene scene = MaterialScene.Swatch(design, asked.Width, asked.Extent, asked.Margin);
        return asked.Orthographic
            ? ViewWindow.Centered((float)asked.Width.Meters.ToDouble(), asked.Extent).Map(window => scene with {
                Cameras = [new Camera(Matrix4x4.CreateTranslation(Vector3.UnitZ), new LensProjection.Orthographic(asked.Extent, window), None)],
            })
            : scene;
    }
}
