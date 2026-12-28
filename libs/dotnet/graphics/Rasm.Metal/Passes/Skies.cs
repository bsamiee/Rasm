using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Skies {
    internal static Work Encode(ProceduralField.SkyProfile profile, PixelExtent extent)
        => Work.Draw(profile, extent, static (scope, held, destination)
            => Found(scope, (imaging_sky_role.profile, destination), new imaging_sky { band = held.Band }, held.Input, [(imaging_sky_role.matte, held.Matte)]));

    internal static Work Encode(ProceduralField.SkyKey sky, PixelExtent extent)
        => Work.Draw(sky, extent, static (scope, held, destination)
            => Found(scope, (imaging_sky_role.sky, destination), new imaging_sky { band = 1f, retention = held.ReachRetention }, held.Input, [
                (imaging_sky_role.matte, held.Matte), (imaging_sky_role.profile, Some(held.Profile)),
            ]));

    private static IO<Unit> Found(
        CommandScope scope, (imaging_sky_role Role, MPSImage Image) written, imaging_sky asked, Picture input, Seq<(imaging_sky_role Role, Option<Picture> Picture)> beside)
        => from picture in scope.Image(input)
           from extent in picture.Colored
           from read in beside.MapM(row => row.Picture.Traverse(scope.Image).As().Map(image => ((uint)row.Role, image)))
           from found in scope.Record(nameof(Planners.imaging_sky_plan), _ => asked, extent, ((uint)written.Role, written.Image), ((uint)imaging_sky_role.picture, Some(picture)).Cons(read))
           select found;
}
