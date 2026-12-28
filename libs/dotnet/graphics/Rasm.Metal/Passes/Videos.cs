using System.ComponentModel;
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
using Rasm.Traversals;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Videos {
    [Description("Display values, which an effect hands over in the transfer of its display. Native takes them as they stand")]
    private static readonly metal_pixel_encoding s_codes = new() { encoding = new() { transfer = shading_color_transfer.srgb }, alpha = metal_pixel_alpha.premultiplied };

    // --- [PLAYBACK]

    [Description("Plays one picture. One that goes on from what its viewer saw last measures the time since then")]
    internal static IO<Unit> Played(CommandScope scope, PlayedFrame played, MPSImage destination, bool keeps)
        => from given in scope.Extent(played.Picture)
           from interval in keeps && scope.Coding.IsNone ? scope.Elapsed(nameof(imaging_video), played.Time.TotalSeconds) : IO.pure(Interval(played))
           from tile in played.Tile.Traverse(picture => scope.Leveled(picture)).As()
           from drawn in scope.Record(nameof(Planners.imaging_video_plan), _ => Stated(played, given, interval), (imaging_video_role.seen, destination), [
               (Given(played), played.Picture), (imaging_video_role.later, played.Later), (imaging_video_role.wall, played.Wall), (imaging_video_role.tile, tile),
               .. played.Drives.Map(static (drive, index) => (imaging_video_role.first_drive + (uint)index, new PlannedSource(drive))),
           ], keeps: keeps)
           select drawn;

    internal static PlannedOperation Asked(PlayedFrame played, PixelExtent extent)
        => PlannedOperation.Asked(nameof(Planners.imaging_video_plan), _ => Stated(played, extent, Interval(played)), extent, imaging_video_role.seen, [
            Given(played), .. played.Drives.Map(static (_, index) => imaging_video_role.first_drive + (uint)index),
        ]);

    private static double Interval(StreamFrame frame) => frame.Interval.Map(static held => held.TotalSeconds).IfNone(0d);

    [Description("What the picture is given as: what the camera sees, or what the display shows where no path leads there")]
    private static imaging_video_role Given(PlayedFrame played)
        => played.Settings.Path.Exists(static path => path.Standard.Raster.Lines > 0) ? imaging_video_role.picture : imaging_video_role.shown;

    private static imaging_video Stated(PlayedFrame played, PixelExtent given, double interval) {
        PlayedVideo video = played.Settings;
        Display_view view = video.View.Map(static seen => seen.Parameters(refresh: 0u)).IfNone(default(Display_view));
        (int width, int height) = Given(played) is imaging_video_role.shown ? (given.Width, given.Height) : (0, 0);
        return new() {
            seconds = played.Held.TotalSeconds, interval = (float)interval, wear = video.Wear,
            path = video.Path.Map(static path => path.Parameters()).IfNone(default(Video_path)),
            display = video.Display.Map(static display => display.Parameters(Gamut.StandardRgb)).IfNone(default(imaging_display)),
            view = view with { opening = view.opening + (float)played.Since.TotalSeconds },
            width = (uint)width, height = (uint)height, origin = played.Window.Corner, whole = played.Window.Size,
        };
    }

    // --- [CODING]

    internal static IO<Unit> Decoded(CommandScope scope, CodedFrame coded, PixelExtent extent, MPSImage shown, bool keeps)
        => (from older in Stacked(scope, coded.Older, extent)
            from kept in scope.Scratch(extent, format: MPSImageFeatureChannelFormat.Float16)
            from followed in scope.Record(nameof(Planners.imaging_codec_plan), _ => Stated(coded), (imaging_codec_role.shown, kept), [
                (imaging_codec_role.picture, coded.Picture), (imaging_codec_role.motion, coded.Motion.Map(static held => held.Vectors)),
                (imaging_codec_role.drag, coded.Drag.Map(static held => held.Vectors)), (imaging_codec_role.older, older),
            ], keeps: keeps)
            from placed in scope.Dispatch(new KernelRecord(ShaderFunction.ImagingPresentCopy), shown, [kept])
            select placed).Bracket();

    internal static PlannedOperation Asked(CodedFrame coded, PixelExtent extent)
        => PlannedOperation.Asked(nameof(Planners.imaging_codec_plan), _ => Stated(coded), extent, imaging_codec_role.shown, [imaging_codec_role.picture]);

    private static imaging_codec Stated(CodedFrame coded)
        => new() {
            stream = (coded.Settings with { Drag = coded.Settings.Drag with { Pace = coded.Settings.Drag.Pace * coded.Drag.Map(static held => held.Pace).IfNone(0f) } }).Parameters(
                motion_field: coded.Motion.Map(static held => held.Field).IfNone(default(motion_field)),
                drag_field: coded.Drag.Map(static held => held.Field).IfNone(default(motion_field)),
                damage_seed: coded.Seed.Parameters(), interval: (float)Interval(coded), time: (float)coded.Time.TotalSeconds,
                frame: (uint)coded.Number),
            pixels = s_codes,
        };

    private static IO<Option<MPSImage>> Stacked(CommandScope scope, Seq<Picture> pictures, PixelExtent extent)
        => pictures switch {
            [] => IO.pure(Option<MPSImage>.None),
            [var only] => Stacked(scope, [only, only], extent),
            _ => from stack in scope.Scratch(extent, 4 * pictures.Count, MPSImageFeatureChannelFormat.Float16)
                 from planes in scope.Slices(stack)
                 from drawn in pictures.Zip(planes).IterM(row => scope.Image(row.First).Bind(image => scope.Dispatch(new KernelRecord(ShaderFunction.ImagingPresentCopy), row.Second, [image])))
                 select Some<MPSImage>(stack),
        };

    // --- [JPEG]

    internal static unsafe IO<Unit> Saved(CommandScope scope, QuantizationScheme.Jpeg history, MPSImage source, MPSImage destination)
        => scope.Record(nameof(Planners.imaging_jpeg_plan), pins => new imaging_jpeg_history {
            copies = pins.Of<imaging_jpeg_copy>(history.Saves.Map(static save => new imaging_jpeg_copy {
                coding = save.Coding.Parameters(), left = (uint)save.Cut.X, top = (uint)save.Cut.Y,
                width = (uint)save.Size.Map(static size => size.Width).IfNone(0), height = (uint)save.Size.Map(static size => size.Height).IfNone(0),
            }).ToArray()),
            copy_count = (nuint)history.Saves.Count, pixels = s_codes,
        }, (imaging_jpeg_role.saved, destination), [(imaging_jpeg_role.picture, source)]);

    // --- [DAMAGE]

    internal static Fin<Work> Damaged(ProceduralField.DamagedSignal signal, PixelExtent extent)
        => signal.Followed(extent).Map(chain => Work.Draw((signal, chain), extent, static (scope, held, destination) =>
            from size in IO.lift(destination.Dimensions)
            from sites in held.signal.Blocks.Sites.Traverse(scope.Texture).As()
            from stream in held.signal.Blocks.Stream.Traverse(scope.Texture).As()
            from torn in scope.Record(nameof(Planners.imaging_glitch_plan), pins => Torn(held.chain, Handle(sites), Handle(stream), pins), size,
                [(held.signal.Moves ? imaging_glitch_role.moves : imaging_glitch_role.torn, destination)], [
                (imaging_glitch_role.picture, held.signal.Codes), (imaging_glitch_role.motion, held.signal.Motion.Map(static way => way.Vectors)),
                .. held.chain.Pictures.Map(static (picture, number) => (imaging_glitch_role.followed + (uint)number, new PlannedSource(picture))),
            ], reached: [sites, stream])
            select unit));

    private static unsafe imaging_glitch Torn(FieldChain<Picture> chain, metal_table_texture sites, metal_table_texture stream, PinnedMemory pins) {
        imaging_glitch stated = MemoryMarshal.Read<imaging_glitch>(chain.Record.Span);
        return stated with { glitch = stated.glitch with { blocks = stated.glitch.blocks with { sites = sites, stream = stream } }, fields = chain.Bytes.IsEmpty ? null : pins.Of(chain.Bytes), pixels = s_codes };
    }

    private static metal_table_texture Handle(Option<IMTLTexture> texture) => texture.Map(static held => new metal_table_texture { handle = held.GpuResourceId.Impl }).IfNone(default(metal_table_texture));
}
