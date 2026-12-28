using System.ComponentModel;
using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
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

    internal static Fin<Work> Table(ProceduralField.FilmTable table, PixelExtent extent) {
        Film_process process = table.Process.Parameters(table.Working);
        return Work.Draw(table, extent, (scope, _, destination) => scope.Record(nameof(Planners.imaging_film_table_plan), _ => process, (film_role.table, destination)));
    }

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

    [Description("Stack of the pictures marks take, with the smaller copies a mark far off reads")]
    private static IO<Option<MPSImage>> Drawings(CommandScope scope, Seq<Picture> pictures)
        => pictures.IsEmpty ? IO.pure(Option<MPSImage>.None) : pictures.MapM(scope.Image).Bind(images => scope.Leveled(images, MTLTextureType.k2DArray)).Map(static stack => Some(stack));

    // --- [REACH]

    internal static Fin<EffectReach> Reach(ImageFilter.Worn worn)
        => worn.Film.Wear.Gate.Map(gate => Gated(worn, gate, 0u, 0u)).Map(static gate => FilmTypes.imaging_film_gate_reach(gate) / gate.marking.frame.pixel).Match(
            Some: static texels => Fault.Unless(float.IsFinite(texels.X), ImagingReason.Unsupported, nameof(ImageFilter.Worn))
                .Map(_ => new EffectReach(int.CreateSaturating(float.Ceiling(float.Max(texels.X, texels.Y))) + 1)),
            None: static Fin<EffectReach> () => new EffectReach(0));

    internal static unsafe PlannedOperation Planned(ImageFilter.Photographed film)
        => Planned(nameof(Planners.imaging_film_plan), pins => (nint)pins.Of<Film_photograph>(new[] { Stated(pins, film) }), film.Run,
            [(uint)film_role.scene, .. Given(film).Filter(static row => row.Picture.IsSome).Map(static row => (uint)row.Role)], (uint)Stated(film.Wanted));

    internal static unsafe PlannedOperation Planned(ImageFilter.Burned film)
        => Planned(nameof(Planners.imaging_film_burn_plan), pins => (nint)pins.Of<Imaging_film_burning>(new[] { Stated(film) }), film.Run,
            [(uint)imaging_film_burn_role.picture, .. film.Heat.ToSeq().Map(static _ => (uint)imaging_film_burn_role.heat)], (uint)Wanted(film));

    private static PlannedOperation Planned(string planner, Func<PinnedMemory, nint> record, FilmRun run, Seq<uint> held, uint wanted)
        => new(BundledNativeLibrary.Export(planner), record, run.Extent, held.Map(static role => new PlannedResource(role, None, Filled: true)).Strict()) { Wanted = 1UL << (int)wanted };

    // --- [WORN_PICTURES]

    internal static IO<Unit> Worn(Target target, ImageFilter.Worn worn) {
        WornFilm film = worn.Film;
        MarkRows rows = MarkRows.Of(film.Wear);
        (uint marks, uint events) = ((uint)rows.Marks.Length, (uint)rows.Events.Length);
        Film_frame placed = Placed(worn);
        Seq<(bool Drawn, KernelRecord Record)> steps = [
            (!film.Leaks.IsEmpty, new KernelRecord(ShaderFunction.ImagingLightLeak) {
                Buffers = [
                    KernelRecord.Rows<Light_leak>([.. film.Leaks.Map(leak => leak.Parameters(placed with { stage = film_stage_code.camera }, worn.Working))]),
                    KernelRecord.Rows<uint>((uint)film.Leaks.Count),
                ],
            }),
            (film.Wear.Wears, rows.Behind(film.Wear.Damage.Parameters(placed, marks, events, FilmTypes.film_dye_depths(film.Stock.Parameters()), pictured: 1u), ShaderFunction.ImagingFilmDamage)),
            .. film.Wear.Gate.ToSeq().Map(gate => (Drawn: true, Record: rows.Behind(Gated(worn, gate, marks, events), ShaderFunction.ImagingFilmGate))),
        ];
        Seq<KernelRecord> drawn = steps.Filter(static step => step.Drawn).Map(static step => step.Record).Strict();
        return (from valid in IO.lift(Fault.Unless(
                    film.Leaks.Count <= (int)Light_leak_limit.leaks && film.Wear.Marks.Count <= (int)Film_damage_limit.populations && film.Wear.Events.Count <= (int)Film_damage_limit.events
                        && film.Wear.Marks.ForAll(static held => held.Points.Count <= (int)Film_damage_limit.points),
                    ImagingReason.Range, (film.Leaks.Count, film.Wear)))
                from guide in worn.Run.Guide.Traverse(target.Scope.Image).As()
                from drawings in Drawings(target.Scope, worn.Run.Drawings)
                from whole in when(drawn.IsEmpty, target.Scope.Copy(target.Source, target.Destination, target.Extent)).As()
                from last in drawn.Map(static (record, at) => (Record: record, At: at)).FoldM(target.Source, (held, step) =>
                    from output in step.At == drawn.Count - 1 ? IO.pure(target.Destination) : target.Scratch.Map<MPSImage>(static image => image)
                    from written in target.Scope.Dispatch(step.Record, output, [Some(held), drawings, guide])
                    select output)
                select unit).Bracket();
    }

    // --- [PHOTOGRAPHS]

    internal static IO<Unit> Photographed(Target target, ImageFilter.Photographed film)
        => (from drawings in Drawings(target.Scope, film.Run.Drawings)
            from drawn in target.Scope.Record(nameof(Planners.imaging_film_plan), pins => Stated(pins, film), (Stated(film.Wanted), target.Destination), [
                (film_role.scene, target.Source), (film_role.drawings, drawings), .. Given(film).Map(static row => (row.Role, new PlannedSource(row.Picture))),
            ], Some(target.Extent))
            select drawn).Bracket();

    [Description("Pictures that stand beside the scene, each in its role")]
    private static Seq<(film_role Role, Option<Picture> Picture)> Given(ImageFilter.Photographed film)
        => [
            (film_role.spectrum, film.Light is FilmLight.Spectrum { Slices: var slices } ? Some(slices) : None), (film_role.guide, film.Run.Guide), (film_role.dodging, film.Dodging),
            .. film.Held.AsIterable().Map(static row => (Stated(row.Key), Some(row.Value))),
        ];

    private static film_role Stated(FilmRole role)
        => role switch {
            FilmRole.Exposed => film_role.exposed,
            FilmRole.Table => film_role.table,
            FilmRole.Light => film_role.light,
            FilmRole.Negative => film_role.negative,
            FilmRole.Print => film_role.print,
            FilmRole.Transmitted => film_role.transmitted,
            FilmRole.Projected => film_role.projected,
            FilmRole.Picture => film_role.picture,
            FilmRole.Heat => film_role.heat,
        };

    private static unsafe Film_photograph Stated(PinnedMemory pins, ImageFilter.Photographed pass) {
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
            seconds = run.Time.TotalSeconds, first = film.First, starting = film.Starting, origin = run.Origin.Parameters(), width = (uint)run.Extent.Width, height = (uint)run.Extent.Height,
            stop = Pinned(pins, film.Sticks.Map(static held => held.Parameters())), burn = Pinned(pins, film.Burn.Map(static held => held.Parameters())),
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
                damage = Pinned(pins, Some(wear.Damage).Filter(_ => wear.Wears).Map(static held => held.Parameters(default(Film_frame), 0u, 0u, Vector3.Zero, pictured: 0u))),
            },
            new Film_passage { wear = rows, gate = Pinned(pins, wear.Gate.Map(static held => held.Parameters(default(Film_frame), 0u, 0u, stood: 0))) });
    }

    private static unsafe T* Pinned<T>(PinnedMemory pins, Option<T> held) where T : unmanaged
        => pins.Of<T>(held.Map(static value => (ReadOnlyMemory<T>)new[] { value }).IfNone(default(ReadOnlyMemory<T>)));

    // --- [BURNS]

    internal static Fin<PixelExtent> Cells { get; } = PixelExtent.Validated(FilmTypes.imaging_film_burn_cells, FilmTypes.imaging_film_burn_planes * FilmTypes.imaging_film_burn_cells);

    internal static IO<Unit> Burned(Target target, ImageFilter.Burned film)
        => target.Scope.Record(nameof(Planners.imaging_film_burn_plan), _ => Stated(film), (Wanted(film), target.Destination), [
            (imaging_film_burn_role.picture, target.Source), (imaging_film_burn_role.heat, film.Heat),
        ], Some(target.Extent));

    private static imaging_film_burn_role Wanted(ImageFilter.Burned film) => film.Heats ? imaging_film_burn_role.heat : imaging_film_burn_role.transmitted;

    private static Imaging_film_burning Stated(ImageFilter.Burned film) {
        Imaging_film_burning shown = FilmTypes.imaging_film_burning_shown(film.Burn.Parameters(), film.Burn.Stop.Parameters(), film.Burn.Gauge.Parameters(),
            (uint)film.Run.Extent.Width, (uint)film.Run.Extent.Height, film.Run.Time.TotalSeconds);
        return shown with { frame = shown.frame with { reel = film.Run.Reel, origin = film.Run.Origin.Parameters() } };
    }
}
