using System.Numerics;
using Rasm.ClangSharp;
using Rasm.Imaging.Shading;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Film;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Traversals;
using Riok.Mapperly.Abstractions;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

[Mapper(EnumMappingStrategy = EnumMappingStrategy.ByName, EnumMappingIgnoreCase = true, RequiredEnumMappingStrategy = RequiredMappingStrategy.Source, AutoUserMappings = false)]
internal static partial class Films {
    internal static ColorStep Grained(PictureGrain grain)
        => ColorStep.Of(imaging_color_step_code.picture_grain, bind => new imaging_picture_grain {
            scan = grain.Scan.Map(plane => bind(plane)).IfNone(default(shading_texture_table)), chroma = grain.Chroma,
            grain = new imaging_film_grain {
                frame = new imaging_film_frame {
                    stage = imaging_film_stage_kind.camera, index = unchecked((int)grain.Seed.Draw), reel = unchecked((uint)grain.Seed.Seed) ^ grain.Seed.Stream,
                    pixel = (float)grain.Pixel.Micrometers, origin = grain.Origin.Parameters(),
                },
                amount = grain.Amount, crystals = FilmTypes.imaging_film_crystals_of(grain.Stage.Parameters(Gamut.StandardRgb)),
            },
        });

    internal static PlannedOperation Stated(FilmWearFilter worn, Picture input)
        => PlannedOperation.Of(nameof(Planners.imaging_film_wear_plan), pins => Wearing(pins, worn), imaging_film_wear_role.shown, [
            (imaging_film_wear_role.picture, input), (imaging_film_wear_role.drawings, Drawings(worn.Run)), (imaging_film_wear_role.guide, worn.Run.Guide),
        ]).Asking(beside: [imaging_film_wear_role.drawings]);

    private static unsafe imaging_film_wearing Wearing(PinnedMemory pins, FilmWearFilter worn) {
        (WornFilm film, FilmRun run) = (worn.Film, worn.Run);
        imaging_film_frame placed = Placed(film.Gauge, run, film.Stop, film.First, film.Negative ? imaging_film_stage_kind.camera : imaging_film_stage_kind.print);
        return new() {
            frame = placed, stock = pins.Of<imaging_film_stock>(film.Stock.Parameters()), leaks = Leaked(pins, film.Leaks, worn.Working), leak_count = (nuint)film.Leaks.Count,
            damage = Damaged(pins, film.Wear), wear = Pinned(pins, film.Wear),
            gate = pins.Of(film.Wear.Gate.Map(gate => gate.Parameters(placed, 0u, 0u, stood: 0)).Map(running => film.Stop
                .Map(stop => FilmTypes.imaging_film_gate_stopped(running, stop.Parameters(), placed.gauge.rate, run.Time.TotalSeconds)).IfNone(running)).ToNullable()),
        };
    }

    internal static PlannedOperation Stated(FilmFilter film, Picture input)
        => PlannedOperation.Of(nameof(Planners.imaging_film_plan), pins => Photograph(pins, film), Stated(film.Wanted), [
            (imaging_film_role.scene, input), (imaging_film_role.drawings, Drawings(film.Run)), (imaging_film_role.spectrum, film.Light is FilmLight.Spectrum { Slices: var slices } ? Some(slices) : None),
            (imaging_film_role.guide, film.Run.Guide), (imaging_film_role.dodging, film.Dodging), .. film.Held.AsIterable().Map(static row => (Stated(row.Key), new PlannedSource(row.Value))),
        ]).Asking(beside: [imaging_film_role.drawings]) with { Resizes = film.Wanted is FilmRole.Heat or FilmRole.Returned or FilmRole.PrintReturned };

    [MapEnumValue(FilmRole.PrintReturned, imaging_film_role.print_returned)]
    private static partial imaging_film_role Stated(FilmRole role);

    private static unsafe imaging_film_photograph Photograph(PinnedMemory pins, FilmFilter pass) {
        (FilmPhotograph film, FilmRun run) = (pass.Film, pass.Run);
        imaging_film_exposure exposure = pass.Light switch {
            FilmLight.Color => new() { light = imaging_film_light.color },
            FilmLight.Layers => new() { light = imaging_film_light.layers },
            FilmLight.Spectrum spectrum => new() {
                light = spectrum.Radiant ? imaging_film_light.radiance : imaging_film_light.reflectance, shortest = (float)spectrum.Shortest.Micrometers, interval = (float)spectrum.Interval.Micrometers,
            },
        };
        imaging_film_frame negative = Placed(film.Gauge, run, film.Sticks, film.First, imaging_film_stage_kind.camera);
        (imaging_film_strip camera, imaging_film_passage taking) = Stated(pins, film.Camera, film.CameraGrain, run.Reel, drawings: 0);
        (imaging_film_strip print, imaging_film_passage showing) = Stated(pins, film.Print, film.PrintGrain, run.Reel, film.Camera.Drawings.Count);
        return new() {
            process = film.Process.Parameters(pass.Working), gauge = film.Gauge.Parameters(), print_gauge = film.PrintGauge.Map(static gauge => gauge.Parameters()).IfNone(default(imaging_film_gauge)),
            exposure = exposure with { flicker = film.Flicker * FilmTypes.imaging_film_drift(negative, stream: 1u, float.Abs(negative.gauge.rate)) },
            seconds = run.Time.TotalSeconds, first = film.First, starting = film.Starting, settling = film.Settling, length = (uint)film.Length, ending = film.Ending, slowing = film.Slowing,
            origin = run.Origin.Parameters(), whole = new shading_kernel_origin { x = (uint)run.Extent.Width, y = (uint)run.Extent.Height },
            stop = pins.Of(film.Sticks.Map(static held => held.Parameters()).ToNullable()), burn = pins.Of(film.Burn.Map(static held => held.Parameters()).ToNullable()),
            finish = new imaging_film_finish { color = film.Color }, straight = pass.Straight.Flag, camera = camera, print = print, taking = taking, showing = showing,
            leaks = Leaked(pins, film.Leaks, pass.Working), leak_count = (nuint)film.Leaks.Count,
        };
    }

    private static unsafe (imaging_film_strip Strip, imaging_film_passage Passage) Stated(PinnedMemory pins, FilmWear wear, Vector3 grain, uint reel, int drawings) {
        imaging_film_wear rows = Pinned(pins, wear, drawings);
        return (
            new imaging_film_strip {
                grain = grain, reel = reel, wear = rows,
                damage = Damaged(pins, wear),
            },
            new imaging_film_passage { wear = rows, gate = pins.Of(wear.Gate.Map(static held => held.Parameters(default, 0u, 0u, stood: 0)).ToNullable()) });
    }

    internal static PlannedOperation Stated(FilmBurnFilter film, Picture input) {
        imaging_film_burning shown = FilmTypes.imaging_film_burning_shown(film.Burn.Parameters(), film.Burn.Stop.Parameters(), film.Burn.Gauge.Parameters(),
            (uint)film.Run.Extent.Width, (uint)film.Run.Extent.Height, film.Run.Time.TotalSeconds);
        return PlannedOperation.Of(nameof(Planners.imaging_film_burn_plan), shown with { frame = shown.frame with { reel = film.Run.Reel, origin = film.Run.Origin.Parameters() } },
            film.Heats ? imaging_film_burn_role.heat : imaging_film_burn_role.transmitted, [(imaging_film_burn_role.picture, input), (imaging_film_burn_role.heat, film.Heat)]) with { Resizes = film.Heats };
    }

    private static imaging_film_frame Placed(FilmGauge gauge, FilmRun run, Option<FilmStop> stop, int first, imaging_film_stage_kind stage) {
        double stood = stop.Map(held => FilmTypes.imaging_film_stood(held.Parameters(), run.Time.TotalSeconds)).IfNone(0d);
        imaging_film_frame shown = FilmTypes.imaging_film_frame_shown(gauge.Parameters(), (uint)run.Extent.Width, (uint)run.Extent.Height, run.Time.TotalSeconds - stood);
        return shown with { index = int.CreateSaturating((long)shown.index + first), stage = stage, reel = run.Reel, origin = run.Origin.Parameters() };
    }

    private static unsafe imaging_film_wear Pinned(PinnedMemory pins, FilmWear wear, int drawings = 0) {
        imaging_film_marks[] marks = [.. wear.Marks.Offsets(0u, static (first, mark) => first + (uint)mark.Points.Count, static (mark, first) => mark.Parameters(first, (uint)mark.Points.Count))
            .Map(mark => mark.drawing is 0u ? mark : mark with { drawing = mark.drawing + (uint)drawings })];
        imaging_film_point[] points = [.. wear.Marks.Bind(static mark => mark.Points).Map(static point => point.Parameters())];
        return new() {
            marks = pins.Of<imaging_film_marks>(marks), mark_count = (nuint)marks.Length, points = pins.Of<imaging_film_point>(points), point_count = (nuint)points.Length,
            events = pins.Of<imaging_film_event>(wear.Events.Map(static held => held.Parameters()).ToArray()), event_count = (nuint)wear.Events.Count,
        };
    }

    private static unsafe imaging_film_damage* Damaged(PinnedMemory pins, FilmWear wear)
        => wear.Wears ? pins.Of<imaging_film_damage>(wear.Damage.Parameters(default, 0u, 0u, Vector3.Zero, pictured: 0u)) : null;

    private static unsafe imaging_light_leak* Leaked(PinnedMemory pins, Seq<LightLeak> leaks, Gamut working)
        => pins.Of<imaging_light_leak>(leaks.Map(leak => leak.Parameters(default, working)).ToArray());

    private static PictureCopies Drawings(FilmRun run) => new(run.Drawings) { Layered = true, Mipmapped = true };
}
