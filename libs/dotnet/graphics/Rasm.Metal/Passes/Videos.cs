using System.ComponentModel;
using System.Runtime.InteropServices;
using Metal;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Video;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Videos {
    [Description("Display values, which an effect hands over in the transfer of its display. Native takes them as they stand")]
    private static readonly shading_color_pixel s_codes = new() { encoding = new() { transfer = shading_color_transfer.srgb }, alpha = shading_color_alpha.premultiplied };

    // --- [PLAYBACK]

    internal static PlannedOperation Stated(PlayedFrame played, PixelExtent given, double interval)
        => PlannedOperation.Of(nameof(Planners.imaging_video_plan), Parameters(played, given, interval), imaging_video_role.seen, [
            (Given(played), played.Picture), (imaging_video_role.later, played.Later), (imaging_video_role.wall, played.Wall), (imaging_video_role.tile, PictureCopies.WithMipmaps(played.Tile)),
            .. played.Drives.Map(static (drive, index) => (imaging_video_role.first_drive + (uint)index, new PlannedSource(drive))),
        ]).Asking(beside: [imaging_video_role.later, imaging_video_role.wall, imaging_video_role.tile]);

    [Description("What the picture is given as: what the camera sees, or what the display shows where no path leads there")]
    private static imaging_video_role Given(PlayedFrame played)
        => played.Settings.Path.Exists(static path => path.Standard.Raster.Lines > 0) ? imaging_video_role.picture : imaging_video_role.shown;

    private static imaging_video Parameters(PlayedFrame played, PixelExtent given, double interval) {
        PlayedVideo video = played.Settings;
        imaging_display_viewing view = video.View.Map(static seen => seen.Parameters(refresh: 0u)).IfNone(default(imaging_display_viewing));
        (int width, int height) = Given(played) is imaging_video_role.shown ? (given.Width, given.Height) : (0, 0);
        return new() {
            seconds = played.Held.TotalSeconds, interval = (float)interval, wear = video.Wear,
            path = video.Path.Map(static path => path.Parameters()).IfNone(default(imaging_video_path)),
            display = video.Display.Map(static display => display.Parameters(Gamut.StandardRgb)).IfNone(default(imaging_display)),
            view = view with { opening = view.opening + (float)played.Since.TotalSeconds },
            width = (uint)width, height = (uint)height, origin = played.Window.Corner, whole = played.Window.Size,
        };
    }

    // --- [CODING]

    internal static PlannedOperation Stated(CodedFrame coded, double interval)
        => PlannedOperation.Of(nameof(Planners.imaging_codec_plan), new imaging_codec {
            stream = (coded.Settings with { Drag = coded.Settings.Drag with { Pace = coded.Settings.Drag.Pace * coded.Drag.Map(static held => held.Pace).IfNone(0f) } }).Parameters(
                shading_motion_field: coded.Motion.Map(static held => held.Field).IfNone(default(shading_motion_field)),
                drag_field: coded.Drag.Map(static held => held.Field).IfNone(default(shading_motion_field)),
                damage_seed: coded.Seed.Parameters(), interval: (float)interval, time: (float)coded.Time.TotalSeconds, frame: (uint)coded.Number),
            pixels = s_codes,
        }, imaging_codec_role.shown, [
            (imaging_codec_role.picture, coded.Picture), (imaging_codec_role.motion, coded.Motion.Map(static held => held.Vectors)),
            (imaging_codec_role.drag, coded.Drag.Map(static held => held.Vectors)), (imaging_codec_role.older, new PictureCopies(coded.Older) { Layered = true }),
        ]).Asking(beside: [imaging_codec_role.motion, imaging_codec_role.drag, imaging_codec_role.older]);

    // --- [JPEG]

    internal static unsafe PlannedOperation Saved(QuantizationScheme.Jpeg history, Picture input)
        => PlannedOperation.Of(nameof(Planners.imaging_jpeg_plan), pins => new imaging_jpeg_history {
            copies = pins.Of<imaging_jpeg_copy>(history.Saves.Map(static save => new imaging_jpeg_copy {
                coding = save.Coding.Parameters(), left = (uint)save.Cut.X, top = (uint)save.Cut.Y,
                width = (uint)save.Size.Map(static size => size.Width).IfNone(0), height = (uint)save.Size.Map(static size => size.Height).IfNone(0),
            }).ToArray()),
            copy_count = (nuint)history.Saves.Count, pixels = s_codes,
        }, imaging_jpeg_role.saved, [(imaging_jpeg_role.picture, input)]);

    // --- [DAMAGE]

    internal static Fin<Work> Damaged(ProceduralField.DamagedSignal signal, PixelExtent extent)
        => signal.Followed(extent).Map(chain => Work.Operation((Signal: signal, Chain: chain), extent, static (held, _, textures) =>
            from sites in held.Signal.Blocks.Sites.Traverse(textures).As()
            from stream in held.Signal.Blocks.Stream.Traverse(textures).As()
            select PlannedOperation.Of(nameof(Planners.imaging_glitch_plan), pins => Torn(held.Chain, Handle(sites), Handle(stream), pins),
                held.Signal.Moves ? imaging_glitch_role.moves : imaging_glitch_role.torn, [
                    (imaging_glitch_role.picture, held.Signal.Codes), (imaging_glitch_role.motion, held.Signal.Motion.Map(static way => way.Vectors)),
                    .. held.Chain.Pictures.Map(static (picture, number) => (imaging_glitch_role.followed + (uint)number, new PlannedSource(picture))),
                ]) with { Reached = (sites.ToSeq() + stream.ToSeq()).Map(static texture => new PlannedSource(Some(texture))).Strict() }));

    private static unsafe imaging_glitch Torn(FieldChain chain, shading_texture_table sites, shading_texture_table stream, PinnedMemory pins) {
        imaging_glitch stated = MemoryMarshal.Read<imaging_glitch>(chain.Record.Span);
        return stated with { glitch = stated.glitch with { blocks = stated.glitch.blocks with { sites = sites, stream = stream } }, fields = pins.Of(chain.Bytes), pixels = s_codes };
    }

    private static shading_texture_table Handle(Option<IMTLTexture> texture) => texture.Map(static held => new shading_texture_table { handle = held.GpuResourceId.Impl }).IfNone(default(shading_texture_table));
}
