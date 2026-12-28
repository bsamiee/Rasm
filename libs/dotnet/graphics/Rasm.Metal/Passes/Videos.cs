using MetalPerformanceShaders;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Video;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Videos {
    internal static Work Played(PlayedVideo video, PixelExtent extent)
        => Work.Draw(video, extent, Drawn, stable: video.Interval.IsNone);

    private static IO<Unit> Drawn(CommandScope scope, PlayedVideo video, MPSImage destination)
        => from size in IO.lift(destination.Dimensions)
           from source in scope.Image(video.Picture)
           from given in IO.lift(source.Dimensions)
           from later in video.Later.Traverse(scope.Image).As()
           from drives in video.Drives.MapM(scope.Image).As()
           from wall in video.Wall.Traverse(scope.Image).As()
           from tile in video.Tile.Traverse(scope.Image).As()
           from stream in video.Interval.Traverse(_ => scope.Kept(nameof(PlayedVideo))).As()
           let sent = video.Path.standard.raster.lines > 0u
           from played in scope.Record(nameof(Planners.imaging_video_plan), _ => new imaging_video {
               seconds = video.Time.TotalSeconds, path = video.Path, display = video.Display, view = video.View,
               interval = (float)video.Interval.Map(static held => held.TotalSeconds).IfNone(0d), wear = video.Wear,
               width = sent ? 0u : (uint)given.Width, height = sent ? 0u : (uint)given.Height,
           }, size, ((uint)imaging_video_role.seen, destination), [
               ((uint)(sent ? imaging_video_role.picture : imaging_video_role.shown), Some(source)), ((uint)imaging_video_role.later, later),
               ((uint)imaging_video_role.wall, wall), ((uint)imaging_video_role.tile, tile),
               .. drives.Map(static (drive, index) => ((uint)imaging_video_role.first_drive + (uint)index, Some(drive))),
           ], stream)
           select played;
}
