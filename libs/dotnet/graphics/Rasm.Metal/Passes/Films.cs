using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Tone;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;
using UnitsNet;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Films {
    // --- [RECORDS]

    internal static Film_format Format(Length pixel, film_stage_code stage) => new() { pixel = (float)pixel.Micrometers, stage = stage };

    internal static Film_grain Grain(Film_format format, Point origin, HashSeed seed, Vector3 amount)
        => new() { format = format, origin = Placed(origin), seed = seed.Parameters(), amount = amount };

    private static metal_grid_origin Placed(Point origin) => new() { x = uint.CreateSaturating(origin.X), y = uint.CreateSaturating(origin.Y) };

    private static Film_development Bath(FilmDevelopment bath) => new() { push = bath.Push, retained_silver = bath.RetainedSilver, inhibition = bath.Inhibition };

    internal static Work Table(FilmProcess process)
        => KernelPrograms.Dispatch(new Film_tables {
            camera = process.Camera.Code(), print = process.Print.Map(static stock => stock.Code()).IfNone(film_stock_code.none), exposure = process.Exposure,
            illuminant = (float)process.Illuminant.Map(static light => light.Kelvins).IfNone(0), flash = process.Flash, backing = process.Backing,
            negative = Bath(process.Negative), positive = Bath(process.Positive), printer_points = process.PrinterPoints, timing = process.Timing, tracking = process.Tracking,
            lamp = (float)process.Lamp.Kelvins, adaptation = process.Adaptation, projection = process.Projection, flare = process.Flare, lens = (float)process.Lens.Micrometers,
            working = new metal_working_gamut { to_xyz = process.Working.ToXyz.Packed(), from_xyz = process.Working.FromXyz.Packed() },
        }, [], taps: 1L << 14);

    private static Film_marks Marks(FilmMarks marks, float amount)
        => new() {
            shape = marks.Shape.Code(), place = marks.Single.IsSome ? film_place_code.frame : marks.InGate ? film_place_code.gate : film_place_code.strip,
            density = marks.Density * amount, gathering = marks.Gathering, burst = (float)marks.Burst.Micrometers, size = (float)marks.Size.Micrometers, size_spread = marks.SizeSpread,
            width = (float)marks.Thickness.Micrometers, taper = marks.Taper, roughness = marks.Roughness, angle = (float)marks.Direction.Radians,
            angle_spread = (float)marks.DirectionSpread.Radians, curl = (float)marks.Curl.Radians, depth = (float)marks.Depth.Micrometers, depth_spread = marks.DepthSpread,
            opacity = marks.Opacity, height = (float)marks.Height.Micrometers, shadow = marks.Shadow,
            position = marks.Single.Map(static place => new Vector2((float)place.Across.Micrometers, (float)place.Along.Micrometers)).IfNone(Vector2.Zero),
            frame = uint.CreateSaturating(marks.Single.Map(static place => place.Frame).IfNone(0)), seed = HashSeed.Of<FilmMarks>(marks.Seed).Parameters(),
        };

    private static Film_damage Damage(FilmWear wear, FilmFrame frame, Film_format format, PixelExtent extent, Point origin)
        => new() {
            format = format, origin = Placed(origin), frame = new Vector2(extent.Width, extent.Height) * format.pixel, pitch = (float)frame.Pitch.Micrometers,
            index = uint.CreateSaturating(frame.Index), defocus = wear.Defocus, lamp = wear.Lamp, fading = wear.Fading, unevenness = wear.Unevenness,
            unevenness_size = (float)wear.UnevennessSize.Micrometers, seed = HashSeed.Of<FilmWear>(frame.Seed).Parameters(), populations = (uint)wear.Marks.Count,
        };

    private static Parameters Worn<T>(T record, FilmWear wear) where T : unmanaged
        => Parameters.Of(record, payload: MemoryMarshal.AsBytes<Film_marks>([.. wear.Marks.Map(marks => Marks(marks, wear.Amount))]));

    internal static Parameters Damaged(PositionalOperation.PictureDamage damage)
        => Worn(new Picture_damage {
            damage = Damage(damage.Wear, damage.Frame, Format(damage.Frame.Width / damage.Extent.Width, film_stage_code.print), damage.Extent, damage.Origin), stock = damage.Stock.Code(),
        }, damage.Wear);

    // --- [PHOTOGRAPHS]

    internal static IO<Unit> Photographed(Target target, ImageFilter.Film film)
        => (from table in target.Scope.Image(film.Table)
            let run = new Roll(target, film.Frame, table)
            from light in target.Scratch
            from exposed in target.Scope.Dispatch(new Film_exposure { flicker = film.Frame.Flicker }, light, [target.Source, table])
            from camera in run.Developed(light, film_stage_code.camera, film.Frame.CameraGrain, film.Frame.CameraWear)
            from shown in film.Printed ? run.Printed(camera) : IO.pure((Dyes: camera, Stage: film_stage_code.camera))
            from projected in target.Scope.Dispatch(run.Called("film_projection", run.Format(shown.Stage)), light, [shown.Dyes, table])
            from focused in run.Spread(light, film_spread_code.lens, shown.Stage)
            from gated in film.Frame.Gate.Match(
                Some: gate => target.Scope.Dispatch(run.Gate(gate), target.Destination, [focused], workUnits: 16L), None: () => target.Scope.Copy(focused, target.Destination, target.Extent))
            select gated).Bracket();

    private sealed record Roll(Target Target, FilmFrame Frame, MPSImage Table) {
        private Length Pixel => Frame.Width / Target.Extent.Width;

        internal Film_format Format(film_stage_code stage) => Films.Format(Pixel, stage);

        internal KernelDispatch Called<T>(string entry, T record, long taps = 1L) where T : unmanaged => Parameters.Of(record).Called(entry, taps);

        internal Film_gate Gate(FilmGate gate)
            => new() {
                format = Format(film_stage_code.print), frame = new Vector2(Target.Extent.Width, Target.Extent.Height) * (float)Pixel.Micrometers * gate.Opening, corner = (float)gate.Corner.Micrometers,
                edge = (float)gate.Edge.Micrometers, weave = new Vector2((float)gate.Across.Micrometers, (float)gate.Along.Micrometers), phase = gate.Time * gate.Rate,
                jump = (float)gate.Jump.Micrometers, breathing = (float)gate.Breathing.Micrometers, defocus = gate.Defocus, focal_length = (float)gate.FocalLength.Micrometers,
                index = uint.CreateSaturating(Frame.Index), seed = HashSeed.Of<FilmGate>(Frame.Seed).Parameters(),
            };

        internal IO<MPSImage> Spread(MPSImage light, film_spread_code cause, film_stage_code stage)
            => from across in Target.Scratch
               from down in Target.Scratch
               from first in Target.Scope.Dispatch(new Film_spread { format = Format(stage), cause = cause }, across, [light, Table])
               from second in Target.Scope.Dispatch(new Film_spread { format = Format(stage), cause = cause, vertical = 1u }, down, [across, Table])
               select (MPSImage)down;

        internal IO<(MPSImage Dyes, film_stage_code Stage)> Printed(MPSImage camera)
            => from paper in Target.Scratch
               from lit in Target.Scope.Dispatch(Parameters.NoArguments.Called("film_printing"), paper, [camera, Table])
               from print in Developed(paper, film_stage_code.print, Frame.PrintGrain, Frame.PrintWear)
               select (print, film_stage_code.print);

        internal IO<MPSImage> Developed(MPSImage light, film_stage_code stage, Vector3 grain, Option<FilmWear> wear)
            => from soft in Spread(light, film_spread_code.light, stage)
               from halo in Halo(light, stage)
               from formed in Target.Scratch
               from inhibited in Target.Scope.Dispatch(Called("film_inhibition", Format(stage)), formed, [soft, Table])
               from inhibitor in Spread(formed, film_spread_code.inhibitor, stage)
               from dyes in Target.Scratch
               from developed in Target.Scope.Dispatch(Called("film_dyes", Format(stage)), dyes, [soft, halo, inhibitor, Table])
               from grained in grain == Vector3.Zero ? IO.pure<MPSImage>(dyes) : Grained(dyes, stage, grain)
               from worn in wear.Match(Some: held => Worn(grained, held, stage), None: () => IO.pure(grained))
               select worn;

        private IO<MPSImage> Halo(MPSImage light, film_stage_code stage)
            => from pyramid in Resampling.Pyramid(Target.Extent, light, Halvings(Target.Extent.Width), Halvings(Target.Extent.Height), (image, size, _) =>
                   from coarse in Target.Scope.Scratch(size)
                   from halved in Target.Scope.Dispatch(Parameters.NoArguments.Called("film_reduction", 4L), coarse, [image])
                   select (MPSImage)coarse)
               let smallest = pyramid[^1]
               from halo in Target.Scope.Scratch(smallest.Extent)
               from spread in Target.Scope.Dispatch(Called("film_halation", Films.Format(Frame.Width / smallest.Extent.Width, stage), 128L), halo, [smallest.Image, Table])
               select (MPSImage)halo;

        private int Halvings(int side) => int.Clamp((int)double.Floor(double.Log2(double.Max(Length.FromMicrometers(125) / Pixel / 2d, 1d))), 0, int.Log2(side));

        private IO<MPSImage> Grained(MPSImage dyes, film_stage_code stage, Vector3 amount)
            => from fast in Target.Scratch
               from medium in Target.Scratch
               from slow in Target.Scratch
               from drawn in Target.Scope.Dispatch(Parameters.Of(Grain(Format(stage), Point.Empty, HashSeed.Of<FilmFrame>(Frame.Seed, uint.CreateSaturating(2 * Frame.Index + (int)stage)), amount))
                   .Called("film_grain", 16L), fast, [dyes, Table], additionalDestinations: [medium, slow])
               from clouds in Target.Scratch
               from mediumClouds in Target.Scratch
               from slowClouds in Target.Scratch
               from spread in Target.Scope.Dispatch(Called("film_clouds", Format(stage), 9L), clouds, [fast, medium, slow, Table], additionalDestinations: [mediumClouds, slowClouds])
               from image in Target.Scratch
               from joined in Target.Scope.Dispatch(Called("film_image", Format(stage), 9L), image, [dyes, clouds, mediumClouds, slowClouds, Table])
               select (MPSImage)image;

        private IO<MPSImage> Worn(MPSImage dyes, FilmWear wear, film_stage_code stage)
            => from marked in Target.Scratch
               from worn in Target.Scope.Dispatch(Films.Worn(Damage(wear, Frame, Format(stage), Target.Extent, Point.Empty), wear).Called("film_damage", 8L * int.Max(wear.Marks.Count, 1)), marked, [dyes, Table])
               select (MPSImage)marked;
    }
}
