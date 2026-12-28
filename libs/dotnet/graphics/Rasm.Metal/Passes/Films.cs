using System.ComponentModel;
using System.Numerics;
using System.Runtime.InteropServices;
using MetalPerformanceShaders;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Film;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;
using Rasm.Traversals;

namespace Rasm.Metal.Passes;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record MarkRows(Film_marks[] Marks, Film_event[] Events, Film_point[] Points) {
    [Description("Rows of a wear whose drawings follow so many others")]
    internal static MarkRows Of(FilmWear wear, int drawings = 0)
        => new(
            [.. wear.Marks.Zip(wear.Marks.Scan(0u, static (first, marks) => first + (uint)marks.Points.Count)).Map(static row => row.First.Parameters(row.Second, (uint)row.First.Points.Count))
                .Map(marks => marks with { drawing = marks.drawing is 0u ? 0u : marks.drawing + (uint)drawings })],
            [.. wear.Events.Map(static held => held.Parameters())],
            [.. wear.Marks.Bind(static marks => marks.Points).Map(static point => new Film_point { across = point.Across, along = point.Along, width = point.Width, pressure = point.Pressure })]);

    internal unsafe Film_wear Pinned(PinnedMemory pins)
        => new() {
            marks = pins.Of<Film_marks>(Marks), mark_count = (nuint)Marks.Length, events = pins.Of<Film_event>(Events), event_count = (nuint)Events.Length,
            points = pins.Of<Film_point>(Points), point_count = (nuint)Points.Length,
        };

    [Description("A record with the rows right behind it, as its kernel reads them")]
    internal KernelRecord Behind<T>(T record, ShaderFunction function) where T : unmanaged
        => new(function) {
            Buffers = [KernelRecord.Rows<byte>([
                .. MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in record)), .. MemoryMarshal.AsBytes<Film_marks>(Marks), .. MemoryMarshal.AsBytes<Film_event>(Events),
                .. MemoryMarshal.AsBytes<Film_point>(Points),
            ])],
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Films {
    // --- [PROCESSES]

    internal static KernelRecord Grained(PositionalOperation.PictureGrain grain)
        => KernelRecord.Of(bind => new Picture_grain {
            scan = grain.Scan.Map(plane => bind(plane)).IfNone(default(metal_table_texture)), chroma = grain.Chroma,
            grain = new Film_grain {
                frame = new Film_frame {
                    stage = film_stage_code.camera, index = unchecked((int)grain.Seed.Draw), reel = unchecked((uint)grain.Seed.Seed) ^ grain.Seed.Stream,
                    pixel = (float)grain.Pixel.Micrometers, origin = grain.Origin.Parameters(),
                },
                amount = grain.Amount, crystals = FilmTypes.film_crystals(grain.Stage.Parameters(Gamut.StandardRgb)),
            },
        }).Called(ShaderFunction.ImagingPictureGrain);

    // --- [FRAMES]

    [Description("Where the frame that shows lies on its strip")]
    private static Film_frame Placed(FilmGauge gauge, FilmRun run, Option<FilmStop> stop, int first, film_stage_code stage) {
        double stood = stop.Map(held => FilmTypes.imaging_film_stood(held.Parameters(), run.Time.TotalSeconds)).IfNone(0d);
        Film_frame shown = FilmTypes.film_frame_shown(gauge.Parameters(), (uint)run.Extent.Width, (uint)run.Extent.Height, run.Time.TotalSeconds - stood);
        return shown with { index = shown.index + first, stage = stage, reel = run.Reel, origin = run.Origin.Parameters() };
    }

    private static Film_frame Placed(ImageFilter.Worn worn)
        => Placed(worn.Film.Gauge, worn.Run, worn.Film.Stop, worn.Film.First, worn.Film.Negative ? film_stage_code.camera : film_stage_code.print);

    [Description("Gate a worn picture shows through, moved by the creep of film that sticks in it")]
    private static Film_gate Gated(ImageFilter.Worn worn, FilmGate gate, uint marks, uint events) {
        Film_frame placed = Placed(worn);
        Film_gate running = gate.Parameters(placed, marks, events, stood: 0);
        return worn.Film.Stop.Map(stop => FilmTypes.imaging_film_gate_stopped(running, stop.Parameters(), placed.gauge.rate, worn.Run.Time.TotalSeconds)).IfNone(running);
    }

    // --- [REACH]

    internal static Fin<EffectReach> Reach(ImageFilter.Worn worn)
        => worn.Film.Wear.Gate.Map(gate => Gated(worn, gate, 0u, 0u)).Map(static gate => FilmTypes.imaging_film_gate_reach(gate) / gate.marking.frame.pixel).Match(
            Some: static texels => Fault.Unless(float.IsFinite(texels.X), ImagingReason.Unsupported, nameof(ImageFilter.Worn))
                .Map(_ => new EffectReach(int.CreateSaturating(float.Ceiling(float.Max(texels.X, texels.Y))) + 1)),
            None: static Fin<EffectReach> () => new EffectReach(0));

    // --- [WORN_PICTURES]

    internal static Fin<Work> Worn(Picture input, ImageFilter.Worn worn) {
        WornFilm film = worn.Film;
        return Fault.Unless(
                film.Leaks.Count <= (int)Light_leak_limit.leaks && film.Wear.Marks.Count <= (int)Film_damage_limit.populations && film.Wear.Events.Count <= (int)Film_damage_limit.events
                    && film.Wear.Marks.ForAll(static held => held.Points.Count <= (int)Film_damage_limit.points), ImagingReason.Range, (film.Leaks.Count, film.Wear))
            .Map(_ => Work.Transform(input, worn, static (scope, held, source, destination) => Drawn(scope, held, source, destination)));
    }

    private static IO<Unit> Drawn(CommandScope scope, ImageFilter.Worn worn, MPSImage source, MPSImage destination) {
        WornFilm film = worn.Film;
        MarkRows rows = MarkRows.Of(film.Wear);
        (uint marks, uint events) = ((uint)rows.Marks.Length, (uint)rows.Events.Length);
        Film_frame placed = Placed(worn);
        Seq<KernelRecord> drawn = [
            .. film.Leaks.IsEmpty ? Seq<KernelRecord>() : [new KernelRecord(ShaderFunction.ImagingLightLeak) {
                Buffers = [
                    KernelRecord.Rows<Light_leak>([.. film.Leaks.Map(leak => leak.Parameters(placed with { stage = film_stage_code.camera }, worn.Working))]),
                    KernelRecord.Rows<uint>((uint)film.Leaks.Count),
                ],
            }],
            .. film.Wear.Wears
                ? [rows.Behind(film.Wear.Damage.Parameters(placed, marks, events, FilmTypes.film_dye_depths(film.Stock.Parameters()), pictured: 1u), ShaderFunction.ImagingFilmDamage)] : Seq<KernelRecord>(),
            .. film.Wear.Gate.ToSeq().Map(gate => rows.Behind(Gated(worn, gate, marks, events), ShaderFunction.ImagingFilmGate)),
        ];
        return (from extent in IO.lift(source.Dimensions)
                from guide in worn.Run.Guide.Traverse(scope.Image).As()
                from stack in scope.Copied(Drawings(worn.Run))
                from drawings in stack.Traverse(scope.Wrap).As()
                from whole in when(drawn.IsEmpty, scope.Copy(source, destination, extent)).As()
                from last in drawn.Map(static (record, at) => (Record: record, At: at)).FoldM(source, (held, step) =>
                    from output in step.At == drawn.Count - 1 ? IO.pure(destination) : scope.Scratch(extent).Map<MPSImage>(static image => image)
                    from written in scope.Dispatch(step.Record, output, [Some(held), drawings, guide])
                    select output)
                select unit).Bracket();
    }

    [Description("The pictures marks take, with the smaller copies a mark far off reads")]
    private static PictureCopies Drawings(FilmRun run) => new(run.Drawings) { Layered = true, Mipmapped = true };

    // --- [PHOTOGRAPHS]

    internal static PlannedOperation Stated(ImageFilter.Photographed film, Picture input)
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

    private static unsafe Film_photograph Photograph(PinnedMemory pins, ImageFilter.Photographed pass) {
        (FilmPhotograph film, FilmRun run) = (pass.Film, pass.Run);
        Film_exposure exposure = pass.Light switch {
            FilmLight.Color => new() { light = film_light_code.color },
            FilmLight.Layers => new() { light = film_light_code.layers },
            FilmLight.Spectrum spectrum => new() {
                light = spectrum.Radiant ? film_light_code.radiance : film_light_code.reflectance, shortest = (float)spectrum.Shortest.Micrometers, interval = (float)spectrum.Interval.Micrometers,
            },
        };
        Film_frame negative = Placed(film.Gauge, run, film.Sticks, film.First, film_stage_code.camera);
        (Film_strip camera, Film_passage taking) = Stated(pins, film.Camera, film.CameraGrain, run.Reel, drawings: 0);
        (Film_strip print, Film_passage showing) = Stated(pins, film.Print, film.PrintGrain, run.Reel, film.Camera.Drawings.Count);
        return new() {
            process = film.Process.Parameters(pass.Working), gauge = film.Gauge.Parameters(), print_gauge = film.PrintGauge.Map(static gauge => gauge.Parameters()).IfNone(default(Film_gauge)),
            exposure = exposure with { flicker = film.Flicker * FilmTypes.imaging_film_drift(negative, stream: 1u, float.Abs(negative.gauge.rate)) },
            seconds = run.Time.TotalSeconds, first = film.First, starting = film.Starting, origin = run.Origin.Parameters(), whole = new metal_grid_origin { x = (uint)run.Extent.Width, y = (uint)run.Extent.Height },
            stop = pins.Of(film.Sticks.Map(static held => held.Parameters())), burn = pins.Of(film.Burn.Map(static held => held.Parameters())),
            finish = new Film_finish { color = film.Color }, straight = pass.Straight.Flag, camera = camera, print = print, taking = taking, showing = showing,
            leaks = pins.Of<Light_leak>(film.Leaks.Map(leak => leak.Parameters(default(Film_frame), pass.Working)).ToArray()), leak_count = (nuint)film.Leaks.Count,
        };
    }

    [Description("A strip and the gate it runs through. The plan places both")]
    private static unsafe (Film_strip Strip, Film_passage Passage) Stated(PinnedMemory pins, FilmWear wear, Vector3 grain, uint reel, int drawings) {
        Film_wear rows = MarkRows.Of(wear, drawings).Pinned(pins);
        return (
            new Film_strip {
                grain = grain, reel = reel, wear = rows,
                damage = pins.Of(Some(wear.Damage).Filter(_ => wear.Wears).Map(static held => held.Parameters(default(Film_frame), 0u, 0u, Vector3.Zero, pictured: 0u))),
            },
            new Film_passage { wear = rows, gate = pins.Of(wear.Gate.Map(static held => held.Parameters(default(Film_frame), 0u, 0u, stood: 0))) });
    }

    // --- [BURNS]

    internal static PlannedOperation Stated(ImageFilter.Burned film, Picture input) {
        Imaging_film_burning shown = FilmTypes.imaging_film_burning_shown(film.Burn.Parameters(), film.Burn.Stop.Parameters(), film.Burn.Gauge.Parameters(),
            (uint)film.Run.Extent.Width, (uint)film.Run.Extent.Height, film.Run.Time.TotalSeconds);
        return PlannedOperation.Of(nameof(Planners.imaging_film_burn_plan), shown with { frame = shown.frame with { reel = film.Run.Reel, origin = film.Run.Origin.Parameters() } },
            film.Heats ? imaging_film_burn_role.heat : imaging_film_burn_role.transmitted, [(imaging_film_burn_role.picture, input), (imaging_film_burn_role.heat, film.Heat)]) with { Resizes = film.Heats };
    }
}
