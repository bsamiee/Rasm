using Rasm.Imaging.Filters;
using Rasm.Imaging.Media;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Burns {
    internal static IO<Unit> Burned(Target target, ImageFilter.Burned pass) {
        double seconds = pass.Time.TotalSeconds;
        Film_gauge gauge = pass.Burn.Gauge.Parameters();
        imaging_film_stop stop = pass.Burn.Stop.Parameters();
        Film_frame shown = FilmTypes.film_frame_shown(gauge, (uint)target.Extent.Width, (uint)target.Extent.Height, seconds - FilmTypes.imaging_film_stood(stop, seconds));
        return target.Scope.Record(nameof(Planners.imaging_film_burn_plan), _ => new Imaging_film_burning {
            seconds = seconds, burn = pass.Burn.Parameters(), stop = stop, frame = shown with { reel = unchecked((uint)pass.Strip.Seed) ^ pass.Strip.Stream },
            stopped = FilmTypes.film_frame_index(gauge, stop.start),
        }, target.Extent, ((uint)Imaging_film_burn_role.transmitted, target.Destination), [((uint)Imaging_film_burn_role.picture, Some(target.Source))]);
    }
}
