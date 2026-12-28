using System.Numerics;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Skies;
using Rasm.Imaging.Shading;
using Rasm.Metal.Commands;
using Rasm.Metal.Passes;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

public enum SpriteReading {
    None,
    Picture = (int)effect_sprites_role.picture,
    Nearest = (int)effect_sprites_role.nearest,
    Surface = (int)effect_sprites_role.surface,
    Motion = (int)effect_sprites_role.motion,
    Identity = (int)effect_sprites_role.identity,
}

public sealed record VolumeSlices(KernelVolume Light, KernelVolume Transmission, UnitsNet.Length Reach) {
    public float Growth { get; init; } = 1f;
    public Option<KernelVolume> Fluence { get; init; }

    public effect_froxels Froxels => new() { reach = (float)Reach.Meters, growth = Growth };
}

public sealed record SurroundingVolumes(Picture Light, Picture Transmission) {
    public Option<VolumeSlices> Slices { get; init; }
    public Option<Picture> Behind { get; init; }
    internal Option<DrawnSlices> Drawn { get; init; }
}

public sealed record SpriteScene(Camera Camera, KernelRows Rows) {
    public Sprites Drawing { get; init; } = Sprites.Default;

    public Option<Vector3> Sun { get; init; }
    public Option<KernelRows> Count { get; init; }
    public Option<Picture> Scene { get; init; }
    public Option<Picture> Depth { get; init; }
    public Option<KernelVolume> Pictures { get; init; }
    public Option<SurroundingVolumes> Volumes { get; init; }

    public Picture Picture => Run(SpriteReading.Picture).Picture();

    public static Fin<SpriteScene> Projected(SplatPicture scan)
        => from section in Models.Sectioned(scan.Section)
           let bounds = scan.Bounds.IfNone((new Vector3(float.NegativeInfinity), new Vector3(float.PositiveInfinity)))
           let settings = scan.Projection.Parameters(capacity: (uint)scan.Rows.Count, lower: bounds.Lower, upper: bounds.Upper, view: scan.Camera.Metric(), cut: Models.Cut(scan.Section, scan.Origin))
           let rows = PlannedOperation.Of(nameof(Planners.effect_splat_sprites_plan), settings, effect_splats_role.sprites,
               [(effect_splats_role.splats, scan.Rows), (effect_splats_role.harmonics, scan.Harmonics)])
               .Run(scan.Camera.Lens.Extent, version: None, KernelOutput.Rows.Of<effect_sprite>(scan.Rows.Count)).Rows()
           select new SpriteScene(scan.Camera, rows) { Drawing = scan.Drawing, Depth = scan.Depth, Scene = scan.Scene };

    public KernelRun Run(params Seq<SpriteReading> readings) {
        Seq<SpriteReading> outputs = readings.Filter(static reading => reading is not SpriteReading.None).Strict();
        return PlannedOperation.Of(nameof(Planners.effect_sprites_plan), _ => Stated(), outputs.Map(static reading => (effect_sprites_role)reading), [
            (effect_sprites_role.sprites, Rows), (effect_sprites_role.count, PlannedSource.Of(Count)), (effect_sprites_role.scene, Scene), (effect_sprites_role.depth, Depth),
            (effect_sprites_role.pictures, PlannedSource.Of(Pictures)), (effect_sprites_role.light, Volumes.Map(static held => held.Light)), (effect_sprites_role.transmission, Volumes.Map(static held => held.Transmission)),
            (effect_sprites_role.froxel_light, PlannedSource.Of(Slices.Map(static slices => slices.Light))), (effect_sprites_role.froxel_transmission, PlannedSource.Of(Slices.Map(static slices => slices.Transmission))),
        ]).Run(Camera.Lens.Extent, version: None, outputs.Map(KernelOutput (reading) => reading is SpriteReading.Picture ? new KernelOutput.Picture(Camera.Lens.Extent) : new KernelOutput.Picture(Channels: 1)));
    }

    private Option<VolumeSlices> Slices => Volumes.Bind(static held => held.Slices);

    private effect_sprites Stated() {
        Matrix4x4 eye = Camera.ViewToWorld;
        return Drawing.Parameters(
            capacity: (uint)Rows.Count,
            sun: Sun.Map(way => Vector3.Normalize(new Vector3(Vector3.Dot(way, eye.X.AsVector3()), Vector3.Dot(way, eye.Y.AsVector3()), Vector3.Dot(way, eye.Z.AsVector3())))).IfNone(Vector3.UnitZ),
            view: Camera.Metric(), froxels: Slices.Map(static slices => slices.Froxels).IfNone(default(effect_froxels)),
            bokeh_iris_circumradius: Drawing.Bokeh.Iris.Circumradius, focus: Camera.Focus.Map(static focus => focus.Parameters()).IfNone(default(imaging_lens_focus)));
    }
}
