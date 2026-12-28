using System.ComponentModel;
using System.IO.Hashing;
using System.Runtime.InteropServices;
using Metal;
using MetalPerformanceShaders;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Video;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Storage.Digests;
using Rasm.Traversals;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Videos {
    internal static Work Played(PlayedFrame played, PixelExtent extent)
        => Work.Draw(played, extent, Drawn, stable: played.Interval.IsNone);

    private static IO<Unit> Drawn(CommandScope scope, PlayedFrame played, MPSImage destination)
        => from size in IO.lift(destination.Dimensions)
           from source in scope.Image(played.Picture)
           from given in IO.lift(source.Dimensions)
           from later in played.Later.Traverse(scope.Image).As()
           from drives in played.Drives.MapM(scope.Image).As()
           from wall in played.Wall.Traverse(scope.Image).As()
           from tile in played.Tile.Traverse(scope.Image).As()
           from stream in played.Interval.Traverse(_ => scope.Kept(typeof(PlayedFrame))).As()
           let video = played.Settings
           let sent = video.Path.Exists(static path => path.Standard.Raster.Lines > 0)
           from drawn in scope.Record(nameof(Planners.imaging_video_plan), _ => new imaging_video {
               seconds = played.Time.TotalSeconds, interval = (float)played.Interval.Map(static held => held.TotalSeconds).IfNone(0d), wear = video.Wear,
               path = video.Path.Map(static path => path.Parameters()).IfNone(default(Video_path)),
               display = video.Display.Map(static display => display.Parameters(Gamut.StandardRgb)).IfNone(default(imaging_display)),
               view = video.View.Map(static view => view.Parameters(refresh: 0u)).IfNone(default(Display_view)),
               width = sent ? 0u : (uint)given.Width, height = sent ? 0u : (uint)given.Height,
           }, size, ((uint)imaging_video_role.seen, destination), [
               ((uint)(sent ? imaging_video_role.picture : imaging_video_role.shown), Some(source)), ((uint)imaging_video_role.later, later),
               ((uint)imaging_video_role.wall, wall), ((uint)imaging_video_role.tile, tile),
               .. drives.Map(static (drive, index) => ((uint)imaging_video_role.first_drive + (uint)index, Some(drive))),
           ], stream)
           select drawn;

    // --- [DAMAGE]

    internal static Fin<Work> Damaged(ProceduralField.DamagedSignal signal, PixelExtent extent)
        => signal.Followed(extent).Map(chain => Work.Draw((signal, chain), extent, static (scope, held, destination) =>
            from size in IO.lift(destination.Dimensions)
            from codes in scope.Image(held.signal.Codes)
            from motion in held.signal.Motion.Traverse(way => scope.Image(way.Vectors)).As()
            from pictures in held.chain.Pictures.MapM(scope.Image)
            from sites in held.signal.Blocks.Sites.Traverse(scope.Image).As()
            from stream in held.signal.Blocks.Stream.Traverse(scope.Image).As()
            from torn in scope.Record([
                new PlannedOperation(BundledNativeLibrary.Export(nameof(Planners.imaging_glitch_plan)), pins => Torn(held.chain, Handle(sites), Handle(stream), pins), size, [
                    Given((uint)imaging_glitch_role.picture, codes), .. motion.Map(static way => Given((uint)imaging_glitch_role.motion, way)),
                    .. pictures.Map(static (picture, number) => Given((uint)imaging_glitch_role.followed + (uint)number, picture)),
                    Given((uint)imaging_glitch_role.torn, destination) with { Filled = false },
                ]) { Wanted = 1UL << (int)imaging_glitch_role.torn, Reached = (sites.ToSeq() + stream.ToSeq()).Map(static image => (IMTLResource)image.Texture).Strict() },
            ], nameof(Planners.imaging_glitch_plan))
            select unit));

    private static unsafe nint Torn(FieldChain<Picture> chain, metal_table_texture sites, metal_table_texture stream, PinnedMemory pins) {
        imaging_glitch stated = MemoryMarshal.Read<imaging_glitch>(chain.Record.Span);
        return (nint)pins.Of<imaging_glitch>(new[] {
            stated with { glitch = stated.glitch with { blocks = stated.glitch.blocks with { sites = sites, stream = stream } }, fields = chain.Bytes.IsEmpty ? null : pins.Of(chain.Bytes) },
        });
    }

    private static metal_table_texture Handle(Option<MPSImage> image) => image.Map(static held => new metal_table_texture { handle = held.Texture.GpuResourceId.Impl }).IfNone(default(metal_table_texture));

    private static PlannedResource Given(uint role, MPSImage image) => new(role, Some<IMTLResource>(image.Texture), Filled: true);
}

internal static class Codecs {
    [Description("Work of one picture. One that replays stands on the stream its renderer has brought to the picture before, and any other on what its viewer saw last")]
    internal static Work Coded(CodedFrame coded, PixelExtent extent, bool replays)
        => new Work.Render(
            hash => hash.Appended((new XxHash128().Integer(coded.Key), []), (coded.Picture, coded.Motion, coded.Drag, coded.Older, extent)),
            (scope, node) => scope.Produced(node, extent, shown => Followed(scope, coded, extent, shown)).Map(static image => new Made(image)), Stable: replays);

    private static IO<Unit> Followed(CommandScope scope, CodedFrame coded, PixelExtent extent, MPSImage shown)
        => (from stream in scope.Coding.Match(Some: IO.pure, None: () => scope.Kept(typeof(CodedFrame)))
            from picture in scope.Image(coded.Picture)
            from motion in coded.Motion.Traverse(held => scope.Image(held.Vectors)).As()
            from drag in coded.Drag.Traverse(held => scope.Image(held.Vectors)).As()
            from older in Stacked(scope, coded.Older, extent)
            from kept in scope.Scratch(extent, format: MPSImageFeatureChannelFormat.Float16)
            from followed in scope.Record(nameof(Planners.imaging_codec_plan), _ => new imaging_codec {
                stream = coded.Settings.Parameters(
                    motion_field: coded.Motion.Map(static held => held.Field).IfNone(default(motion_field)), motion_pace: 1f,
                    drag_field: coded.Drag.Map(static held => held.Field).IfNone(default(motion_field)), drag_pace: coded.Drag.Map(static held => held.Pace).IfNone(0f),
                    damage_seed: coded.Seed.Parameters(), interval: (float)coded.Interval.TotalSeconds, time: (float)coded.Time.TotalSeconds, frame: (uint)coded.Number),
            }, extent, ((uint)imaging_codec_role.shown, kept), [
                ((uint)imaging_codec_role.picture, Some(picture)), ((uint)imaging_codec_role.motion, motion), ((uint)imaging_codec_role.drag, drag), ((uint)imaging_codec_role.older, older),
            ], stream)
            from placed in scope.Dispatch(new KernelRecord(ShaderFunction.PresentCopy), shown, [kept])
            select placed).Bracket();

    private static IO<Option<MPSImage>> Stacked(CommandScope scope, Seq<Picture> pictures, PixelExtent extent)
        => pictures switch {
            [] => IO.pure(Option<MPSImage>.None),
            [var only] => Stacked(scope, [only, only], extent),
            _ => from stack in scope.Scratch(extent, 4 * pictures.Count, MPSImageFeatureChannelFormat.Float16)
                 from planes in scope.Slices(stack)
                 from drawn in pictures.Zip(planes).IterM(row => scope.Image(row.First).Bind(image => scope.Dispatch(new KernelRecord(ShaderFunction.PresentCopy), row.Second, [image])))
                 select Some<MPSImage>(stack),
        };

    // --- [JPEG]

    internal static unsafe IO<Unit> Saved(CommandScope scope, QuantizationScheme.Jpeg history, MPSImage source, MPSImage destination)
        => from extent in IO.lift(source.Dimensions)
           from saved in scope.Record(nameof(Planners.imaging_jpeg_plan), pins => new imaging_jpeg_history {
               copies = pins.Of<imaging_jpeg_copy>(history.Saves.Map(static save => new imaging_jpeg_copy {
                   save = new imaging_jpeg_save { coding = save.Coding.Parameters(), left = (uint)save.Cut.X, top = (uint)save.Cut.Y },
                   width = (uint)save.Size.Map(static size => size.Width).IfNone(0), height = (uint)save.Size.Map(static size => size.Height).IfNone(0),
               }).ToArray()),
               copy_count = (nuint)history.Saves.Count,
           }, extent, ((uint)imaging_jpeg_role.saved, destination), [((uint)imaging_jpeg_role.picture, Some(source))])
           select saved;
}
