using System.ComponentModel;
using System.Numerics;
using Rasm.ClangSharp;
using Rasm.Imaging.Shading;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Film;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record MarkRows(imaging_film_marks[] Marks, imaging_film_event[] Events, imaging_film_point[] Points) {
    [Description("Rows of a wear whose drawings follow so many others")]
    internal static MarkRows Of(FilmWear wear, int drawings = 0)
        => new(
            [.. wear.Marks.Zip(wear.Marks.Scan(0u, static (first, marks) => first + (uint)marks.Points.Count)).Map(static row => row.First.Parameters(row.Second, (uint)row.First.Points.Count))
                .Map(marks => marks with { drawing = marks.drawing is 0u ? 0u : marks.drawing + (uint)drawings })],
            [.. wear.Events.Map(static held => held.Parameters())],
            [.. wear.Marks.Bind(static marks => marks.Points).Map(static point => new imaging_film_point { across = point.Across, along = point.Along, width = point.Width, pressure = point.Pressure })]);

    internal unsafe imaging_film_wear Pinned(PinnedMemory pins)
        => new() {
            marks = pins.Of<imaging_film_marks>(Marks), mark_count = (nuint)Marks.Length, events = pins.Of<imaging_film_event>(Events), event_count = (nuint)Events.Length,
            points = pins.Of<imaging_film_point>(Points), point_count = (nuint)Points.Length,
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Films {
    // --- [PROCESSES]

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

    // --- [FRAMES]

    [Description("Where the frame that shows lies on its strip")]
    private static imaging_film_frame Placed(FilmGauge gauge, FilmRun run, Option<FilmStop> stop, int first, imaging_film_stage_kind stage) {
        double stood = stop.Map(held => FilmTypes.imaging_film_stood(held.Parameters(), run.Time.TotalSeconds)).IfNone(0d);
        imaging_film_frame shown = FilmTypes.imaging_film_frame_shown(gauge.Parameters(), (uint)run.Extent.Width, (uint)run.Extent.Height, run.Time.TotalSeconds - stood);
        return shown with { index = int.CreateSaturating((long)shown.index + first), stage = stage, reel = run.Reel, origin = run.Origin.Parameters() };
    }

    // --- [WORN_PICTURES]

    [Description("A finished picture as worn film shows it: light that leaked in, then age and dirt, then the gate")]
    internal static PlannedOperation Stated(FilmWearFilter worn, Picture input)
        => PlannedOperation.Of(nameof(Planners.imaging_film_wear_plan), pins => Wearing(pins, worn), imaging_film_wear_role.shown, [
            (imaging_film_wear_role.picture, input), (imaging_film_wear_role.drawings, Drawings(worn.Run)), (imaging_film_wear_role.guide, worn.Run.Guide),
        ]).Asking(beside: [imaging_film_wear_role.drawings]);

    [Description("What the plan places by the frame that shows. The gate has crept on where film sticks in it")]
    private static unsafe imaging_film_wearing Wearing(PinnedMemory pins, FilmWearFilter worn) {
        (WornFilm film, FilmRun run) = (worn.Film, worn.Run);
        imaging_film_frame placed = Placed(film.Gauge, run, film.Stop, film.First, film.Negative ? imaging_film_stage_kind.camera : imaging_film_stage_kind.print);
        return new() {
            frame = placed, stock = pins.Of<imaging_film_stock>(new[] { film.Stock.Parameters() }), leaks = Leaked(pins, film.Leaks, worn.Working), leak_count = (nuint)film.Leaks.Count,
            damage = Damaged(pins, film.Wear), wear = MarkRows.Of(film.Wear).Pinned(pins),
            gate = pins.Of(film.Wear.Gate.Map(gate => gate.Parameters(placed, 0u, 0u, stood: 0)).Map(running => film.Stop
                .Map(stop => FilmTypes.imaging_film_gate_stopped(running, stop.Parameters(), placed.gauge.rate, run.Time.TotalSeconds)).IfNone(running))),
        };
    }

    [Description("Age and dirt of a strip, none for a clean one. A plan places them")]
    private static unsafe imaging_film_damage* Damaged(PinnedMemory pins, FilmWear wear)
        => pins.Of(Some(wear.Damage).Filter(_ => wear.Wears).Map(static held => held.Parameters(default(imaging_film_frame), 0u, 0u, Vector3.Zero, pictured: 0u)));

    private static unsafe imaging_light_leak* Leaked(PinnedMemory pins, Seq<LightLeak> leaks, Gamut working)
        => pins.Of<imaging_light_leak>(leaks.Map(leak => leak.Parameters(default(imaging_film_frame), working)).ToArray());

    [Description("The pictures marks take, with the smaller copies a mark far off reads")]
    private static PictureCopies Drawings(FilmRun run) => new(run.Drawings) { Layered = true, Mipmapped = true };

    // --- [PHOTOGRAPHS]

    internal static PlannedOperation Stated(FilmFilter film, Picture input)
        => PlannedOperation.Of(nameof(Planners.imaging_film_plan), pins => Photograph(pins, film), Stated(film.Wanted), [
            (imaging_film_role.scene, input), (imaging_film_role.drawings, Drawings(film.Run)), (imaging_film_role.spectrum, film.Light is FilmLight.Spectrum { Slices: var slices } ? Some(slices) : None),
            (imaging_film_role.guide, film.Run.Guide), (imaging_film_role.dodging, film.Dodging), .. film.Held.AsIterable().Map(static row => (Stated(row.Key), new PlannedSource(row.Value))),
        ]).Asking(beside: [imaging_film_role.drawings]) with { Resizes = film.Wanted is FilmRole.Heat or FilmRole.Returned or FilmRole.PrintReturned };

    private static imaging_film_role Stated(FilmRole role)
        => role switch {
            FilmRole.Exposed => imaging_film_role.exposed,
            FilmRole.Table => imaging_film_role.table,
            FilmRole.Light => imaging_film_role.light,
            FilmRole.Negative => imaging_film_role.negative,
            FilmRole.Print => imaging_film_role.print,
            FilmRole.Transmitted => imaging_film_role.transmitted,
            FilmRole.Projected => imaging_film_role.projected,
            FilmRole.Picture => imaging_film_role.picture,
            FilmRole.Heat => imaging_film_role.heat,
            FilmRole.Returned => imaging_film_role.returned,
            FilmRole.PrintReturned => imaging_film_role.print_returned,
        };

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
            stop = pins.Of(film.Sticks.Map(static held => held.Parameters())), burn = pins.Of(film.Burn.Map(static held => held.Parameters())),
            finish = new imaging_film_finish { color = film.Color }, straight = pass.Straight.Flag, camera = camera, print = print, taking = taking, showing = showing,
            leaks = Leaked(pins, film.Leaks, pass.Working), leak_count = (nuint)film.Leaks.Count,
        };
    }

    [Description("A strip and the gate it runs through. The plan places both")]
    private static unsafe (imaging_film_strip Strip, imaging_film_passage Passage) Stated(PinnedMemory pins, FilmWear wear, Vector3 grain, uint reel, int drawings) {
        imaging_film_wear rows = MarkRows.Of(wear, drawings).Pinned(pins);
        return (
            new imaging_film_strip {
                grain = grain, reel = reel, wear = rows,
                damage = Damaged(pins, wear),
            },
            new imaging_film_passage { wear = rows, gate = pins.Of(wear.Gate.Map(static held => held.Parameters(default(imaging_film_frame), 0u, 0u, stood: 0))) });
    }

    // --- [BURNS]

    internal static PlannedOperation Stated(FilmBurnFilter film, Picture input) {
        imaging_film_burning shown = FilmTypes.imaging_film_burning_shown(film.Burn.Parameters(), film.Burn.Stop.Parameters(), film.Burn.Gauge.Parameters(),
            (uint)film.Run.Extent.Width, (uint)film.Run.Extent.Height, film.Run.Time.TotalSeconds);
        return PlannedOperation.Of(nameof(Planners.imaging_film_burn_plan), shown with { frame = shown.frame with { reel = film.Run.Reel, origin = film.Run.Origin.Parameters() } },
            film.Heats ? imaging_film_burn_role.heat : imaging_film_burn_role.transmitted, [(imaging_film_burn_role.picture, input), (imaging_film_burn_role.heat, film.Heat)]) with { Resizes = film.Heats };
    }
}
