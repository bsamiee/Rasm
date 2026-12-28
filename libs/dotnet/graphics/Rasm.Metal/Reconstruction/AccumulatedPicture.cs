using System.Numerics;
using Metal;
using MetalPerformanceShaders;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Reconstruction;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Reconstruction;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static unsafe class AccumulatedPicture {
    internal static IO<Unit> Encode(CommandScope scope, Picture.Reconstructed pass, ViewReconstruction.Accumulated layer, MPSImage source, MPSImage destination)
        => from extent in IO.lift(destination.Dimensions)
           from guides in Guides(layer).MapM(guide => scope.Image(guide.Picture).Map(image => Given(guide.Role, image.Texture)))
           from objects in (layer.Motion is CameraMotion { Moved: var moved } ? moved.Map(static held => held.Objects).Filter(static rows => !rows.IsEmpty).ToSeq() : [])
               .MapM(rows => Rows(scope, rows))
           from stream in scope.Step(ReconstructedPicture.Layer(pass), GraphicsStream.Create)
           from cleared in when(!stream.Continues, IO.lift(stream.State.Cleared)).As()
           let operation = new PlannedOperation(
               BundledNativeLibrary.Export(nameof(Planners.reconstruction_history_plan)), pins => (nint)pins.Of<Frame_history>(new[] { Record(layer) }), extent,
               [Given(history_role.light, source.Texture), .. guides, .. objects, Given(history_role.picture, destination.Texture) with { Filled = false }]) {
               Wanted = 1UL << (int)history_role.picture, Stream = Some(stream.State),
           }
           from recorded in scope.Record([operation], pass)
           select unit;

    // --- [INPUTS]

    private static PlannedResource Given(history_role role, IMTLResource resource) => new((uint)role, Some(resource), Filled: true);

    private static Seq<(history_role Role, Picture Picture)> Guides(ViewReconstruction.Accumulated layer)
        => (Seq((Role: history_role.depth, Picture: Some(layer.Depth)), (history_role.normal, layer.Normal), (history_role.diffuse_albedo, layer.DiffuseAlbedo),
                (history_role.specular_albedo, layer.SpecularAlbedo)) + layer.Motion switch {
                    Picture motion => Seq((Role: history_role.motion, Picture: Some(motion))),
                    CameraMotion cameras => Seq((Role: history_role.changes, Picture: cameras.Changes), (history_role.identifiers, cameras.Moved.Map(static moved => moved.Identifiers)),
                        (history_role.reflected, cameras.Mirrored.Map(static mirrored => mirrored.Light)),
                        (history_role.reflections, cameras.Mirrored.Bind(static mirrored => mirrored.Distances)),
                        (history_role.roughness, cameras.Mirrored.Bind(static mirrored => mirrored.Roughness))),
                })
            .Choose(static guide => guide.Picture.Map(picture => (guide.Role, Picture: picture)));

    private static IO<PlannedResource> Rows(CommandScope scope, Seq<ObjectMotion> objects)
        => IO.lift(() => Optional(scope.Renderer.Device.CreateBuffer<Object_motion>(
                [.. objects.OrderBy(static moved => moved.First).Select(static moved => new Object_motion {
                    previous_from_current = moved.PreviousFromCurrent, first = moved.First, count = moved.Count, reactivity = moved.Reactivity,
                })], MTLResourceOptions.StorageModeShared)).ToFin(Fault.Of(MetalReason.Refused, objects.Count)))
            .Map(buffer => Given(history_role.objects, scope.Stream.Resources.Hold(buffer)));

    // --- [SETTINGS]

    private static Frame_history Record(ViewReconstruction.Accumulated layer) {
        Accumulation settings = layer.Settings;
        return new Frame_history {
            accumulation = new metal_accumulation {
                interval = (float)layer.Interval.TotalSeconds, half_life = settings.HalfLife.Map(static time => (float)time.TotalSeconds).IfNone(float.PositiveInfinity),
                response = (float)settings.Response.TotalSeconds, clip = settings.Clip, certainty = settings.Certainty, separation = settings.Separation,
                turn = (float)settings.Turn.Radians, exposure = layer.Exposure,
            },
            view = layer.Motion switch {
                Picture => new Frame_motion { current = new metal_depth_view { depth = ShaderTypes.Metered } },
                CameraMotion cameras => new Frame_motion {
                    current = cameras.Current.Metric() with { jitter = cameras.Jitter }, previous = cameras.Previous.Parameters(),
                    objects = cameras.Moved.Map(static moved => (uint)moved.Objects.Count).IfNone(0u),
                },
            },
            motion = new motion_field { across = Vector2.UnitX, down = Vector2.UnitY, span = -1f, confident = 1u },
            frames = settings.Frames, settled = settings.Settled, rounds = (uint)settings.Rounds, antialiasing = (float)layer.Antialiasing.TotalSeconds,
        };
    }
}
