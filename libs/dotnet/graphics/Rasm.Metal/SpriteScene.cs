using System.ComponentModel;
using System.Numerics;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

public enum SpriteReading {
    [Description("The sprites over the scene")] Picture = (int)effect_sprites_role.picture,
    [Description("Meters along the view at which the picture turns half opaque, those of the scene where it does not")] Nearest = (int)effect_sprites_role.nearest,
    [Description("Normal of the spheres seen, toward the right, up and the eye, and the meters of sphere the ray crosses")] Surface = (int)effect_sprites_role.surface,
    [Description("Pixels to the right and down that what is seen moved while the shutter was open")] Motion = (int)effect_sprites_role.motion,
    [Description("Number of the sprite seen plus one, 0 for the scene")] Identity = (int)effect_sprites_role.identity,
}

[Description("Light of smoke, fog and fire up to each slice of distance from the eye, and what passes through them that far")]
public sealed record VolumeSlices(KernelVolume Light, KernelVolume Transmission, [property: Description("Distance of the far face of the last slice")] UnitsNet.Length Reach) {
    [Description("Exponent of distance over the slices. 1 keeps them even, 2 lengthens each by the same amount")] public float Growth { get; init; } = 1f;
    [Description("Light that arrives inside the volumes, which lights a sprite there in place of the sun and the sky")] public Option<KernelVolume> Fluence { get; init; }

    public effect_froxels Froxels => new() { reach = (float)Reach.Meters, growth = Growth };
}

[Description("Smoke, fog and fire around a scene, as they are seen in front of it")]
public sealed record SurroundingVolumes(Picture Light, Picture Transmission) {
    [Description("Without the slices they lie behind every sprite")] public Option<VolumeSlices> Slices { get; init; }
}

[Description("Sprites over a picture, near to far, streaked by an open shutter and inside the smoke around them. A particle system or a kernel of the caller's own writes an effect_sprite for each")]
public sealed record SpriteScene(Camera Camera, KernelRows Rows) {
    public Sprites Drawing { get; init; } = Sprites.Default;

    [Description("Direction in the world toward the light of the spheres. None lights them from the eye")] public Option<Vector3> Sun { get; init; }
    [Description("How many of the rows hold a sprite, where the GPU counted them. None draws them all")] public Option<KernelRows> Count { get; init; }
    [Description("Picture behind the sprites, linear and premultiplied")] public Option<Picture> Scene { get; init; }
    [Description("Meters along the view at each pixel, which hide the sprites beyond them")] public Option<Picture> Depth { get; init; }
    [Description("Array of the pictures and outlines sprites show")] public Option<KernelVolume> Pictures { get; init; }
    public Option<SurroundingVolumes> Volumes { get; init; }

    public Picture Picture => Run(SpriteReading.Picture).Picture();

    [Description("One drawing with what is asked of it, an output for each reading in their order")]
    public KernelRun Run(params Seq<SpriteReading> readings)
        => new(new KernelPlan(typeof(SpriteScene).Assembly, BundledNativeLibrary.Export(nameof(Planners.effect_sprites_plan)), Camera.Lens.Extent, Stated) {
            Reads = Seq<(effect_sprites_role Role, Option<KernelResource> Resource)>(
                    (effect_sprites_role.sprites, Rows), (effect_sprites_role.count, Count.Map(static rows => (KernelResource)rows)), (effect_sprites_role.scene, Scene.Map(static picture => (KernelResource)picture)),
                    (effect_sprites_role.depth, Depth.Map(static picture => (KernelResource)picture)), (effect_sprites_role.pictures, Pictures.Map(static pictures => (KernelResource)pictures)),
                    (effect_sprites_role.light, Volumes.Map(static held => (KernelResource)held.Light)), (effect_sprites_role.transmission, Volumes.Map(static held => (KernelResource)held.Transmission)),
                    (effect_sprites_role.froxel_light, Slices.Map(static slices => (KernelResource)slices.Light)), (effect_sprites_role.froxel_transmission, Slices.Map(static slices => (KernelResource)slices.Transmission)))
                .Choose(static row => row.Resource.Map(resource => ((uint)row.Role, resource))).Strict(),
            Writes = readings.Map(static reading => (uint)reading).Strict(),
        }, readings.Map(KernelOutput (reading) => reading is SpriteReading.Picture ? new KernelOutput.Picture(Camera.Lens.Extent) : new KernelOutput.Picture(Channels: 1)));

    private Option<VolumeSlices> Slices => Volumes.Bind(static held => held.Slices);

    private unsafe (nint Address, IDisposable Owner) Stated() {
        PinnedMemory pins = new();
        Matrix4x4 eye = Camera.ViewToWorld;
        return ((nint)pins.Of<effect_sprites>(new[] {
            Drawing.Parameters(
                capacity: (uint)Rows.Count, view: Camera.Metric(), froxels: Slices.Map(static slices => slices.Froxels).IfNone(default(effect_froxels)),
                sun: Sun.Map(way => Vector3.Normalize(new Vector3(Vector3.Dot(way, eye.X.AsVector3()), Vector3.Dot(way, eye.Y.AsVector3()), Vector3.Dot(way, eye.Z.AsVector3())))).IfNone(Vector3.UnitZ)),
        }), pins);
    }
}
