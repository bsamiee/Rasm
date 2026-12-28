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
using Rasm.Imaging.Media;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Traversals;

namespace Rasm.Metal.Passes;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record MarkRows(Film_marks[] Marks, Film_event[] Events, Film_point[] Points) {
    internal static MarkRows Of(FilmWear wear)
        => new(
            [.. wear.Marks.Zip(wear.Marks.Scan(0u, static (first, marks) => first + (uint)marks.Points.Count)).Map(static row => row.First.Parameters(row.Second, (uint)row.First.Points.Count))],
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
    private const uint Exposing = 1u;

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

    [Description("Where a frame lies on its strip after the film has run for a time")]
    private static Film_frame Placed(FilmGauge gauge, FilmRun run, NodaTime.Duration running, int first, film_stage_code stage) {
        Film_frame shown = FilmTypes.film_frame_shown(gauge.Parameters(), (uint)run.Extent.Width, (uint)run.Extent.Height, running.TotalSeconds);
        return shown with { index = shown.index + first, stage = stage, reel = run.Reel, origin = run.Origin.Parameters() };
    }

    private static Film_frame Placed(ImageFilter.Worn worn)
        => Placed(worn.Film.Gauge, worn.Run, Running(worn.Film.Stop, worn.Run.Time), worn.Film.First, worn.Film.Negative ? film_stage_code.camera : film_stage_code.print);

    [Description("Time the film has run at a time of the shot, without the time it stood in the gate")]
    private static NodaTime.Duration Running(Option<FilmStop> stop, NodaTime.Duration time) => time - stop.Map(held => held.Stood(time)).IfNone(NodaTime.Duration.Zero);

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

    internal static Fin<EffectReach> Reach(ImageFilter.Worn worn) => worn.Film.Wear.Gate.Map(gate => Read(Gated(worn, gate, 0u, 0u))).IfNone(static () => new EffectReach(0));

    private static Fin<EffectReach> Read(Film_gate gate) {
        Vector2 texels = FilmTypes.imaging_film_gate_reach(gate) / gate.marking.frame.pixel;
        return Fault.Unless(float.IsFinite(texels.X), ImagingReason.Unsupported, nameof(ImageFilter.Worn))
            .Map(_ => new EffectReach(int.CreateSaturating(float.Ceiling(float.Max(texels.X, texels.Y))) + 1));
    }

    internal static unsafe PlannedOperation Planned(ImageFilter.Photographed film)
        => Planned(nameof(Planners.imaging_film_plan), pins => (nint)pins.Of<Film_photograph>(new[] { Stated(pins, film) }), film.Run, (uint)film_role.scene, (uint)film_role.heat, (uint)film_role.picture);

    internal static unsafe PlannedOperation Planned(ImageFilter.Burned film)
        => Planned(nameof(Planners.imaging_film_burn_plan), pins => (nint)pins.Of<Imaging_film_burning>(new[] { Stated(film) }), film.Run,
            (uint)imaging_film_burn_role.picture, (uint)imaging_film_burn_role.heat, (uint)imaging_film_burn_role.transmitted);

    private static PlannedOperation Planned(string planner, Func<PinnedMemory, nint> record, FilmRun run, uint scene, uint heat, uint wanted)
        => new(BundledNativeLibrary.Export(planner), record, run.Extent,
            [new PlannedResource(scene, None, Filled: true), .. run.Heat.Map(_ => new PlannedResource(heat, None, Filled: true)).ToSeq()]) { Wanted = 1UL << (int)wanted };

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

    internal static IO<Unit> Photographed(Target target, ImageFilter.Photographed film, Option<film_role> wanted = default)
        => (from drawings in Drawings(target.Scope, film.Run.Drawings)
            from drawn in target.Scope.Record(nameof(Planners.imaging_film_plan), pins => Stated(pins, film), (wanted.IfNone(film.Transmits ? film_role.transmitted : film_role.picture), target.Destination), [
                (film_role.scene, target.Source), (film_role.exposed, film.Before), (film_role.transmitted, film.Passed), (film_role.guide, film.Run.Guide), (film_role.drawings, drawings),
                (film_role.heat, film.Run.Heat),
            ], Some(target.Extent))
            select drawn).Bracket();

    private static unsafe Film_photograph Stated(PinnedMemory pins, ImageFilter.Photographed pass) {
        (FilmPhotograph film, FilmRun run) = (pass.Film, pass.Run);
        Film_frame negative = Placed(film.Gauge, run, Running(film.Sticks, run.Time), film.First, film_stage_code.camera);
        return new() {
            process = film.Process.Parameters(pass.Working), gauge = film.Gauge.Parameters(), print_gauge = film.PrintGauge.Map(static gauge => gauge.Parameters()).IfNone(default(Film_gauge)),
            exposure = new Film_exposure {
                light = pass.Layered ? film_light_code.layers : film_light_code.color,
                flicker = film.Flicker * FilmTypes.imaging_film_drift(negative, Exposing, float.Abs(negative.gauge.rate)),
            },
            seconds = run.Time.TotalSeconds, first = film.First, starting = film.Starting, origin = run.Origin.Parameters(), width = (uint)run.Extent.Width, height = (uint)run.Extent.Height,
            stop = Pinned(pins, film.Sticks.Map(static held => held.Parameters())), burn = Pinned(pins, film.Burn.Map(static held => held.Parameters())),
            finish = new Film_finish { color = film.Color }, straight = pass.Before.IsSome.Flag,
            camera = Strip(pins, film.Camera, film.CameraGrain, run.Reel), print = Strip(pins, film.Print, film.PrintGrain, run.Reel),
            taking = Passage(pins, film.Camera), showing = Passage(pins, film.Print),
            leaks = pins.Of<Light_leak>(film.Leaks.Map(leak => leak.Parameters(negative, pass.Working)).ToArray()), leak_count = (nuint)film.Leaks.Count,
        };
    }

    private static unsafe Film_strip Strip(PinnedMemory pins, FilmWear wear, Vector3 grain, uint reel)
        => new() {
            grain = grain, reel = reel, wear = MarkRows.Of(wear).Pinned(pins),
            damage = Pinned(pins, Some(wear).Filter(static held => held.Wears).Map(static held => held.Damage.Parameters(default(Film_frame), 0u, 0u, Vector3.Zero, pictured: 0u))),
        };

    private static unsafe Film_passage Passage(PinnedMemory pins, FilmWear wear)
        => new() { gate = Pinned(pins, wear.Gate.Map(static held => held.Parameters(default(Film_frame), 0u, 0u, stood: 0))), wear = MarkRows.Of(wear).Pinned(pins) };

    private static unsafe T* Pinned<T>(PinnedMemory pins, Option<T> held) where T : unmanaged
        => pins.Of<T>(held.Map(static value => (ReadOnlyMemory<T>)new[] { value }).IfNone(default(ReadOnlyMemory<T>)));

    // --- [BURNS]

    internal static Fin<PixelExtent> Cells { get; } = PixelExtent.Validated(InternalMetalTypes.imaging_film_burn_cells, InternalMetalTypes.imaging_film_burn_planes * InternalMetalTypes.imaging_film_burn_cells);

    internal static IO<Unit> Heated(Target target, ImageFilter film)
        => film switch {
            ImageFilter.Photographed photograph => Photographed(target, photograph, film_role.heat),
            ImageFilter.Burned burned => Burned(target, burned, imaging_film_burn_role.heat),
            _ => IO.fail<Unit>(Fault.Of(ImagingReason.Unsupported, film.GetType())),
        };

    internal static IO<Unit> Burned(Target target, ImageFilter.Burned film, imaging_film_burn_role wanted = imaging_film_burn_role.transmitted)
        => target.Scope.Record(nameof(Planners.imaging_film_burn_plan), _ => Stated(film), (wanted, target.Destination), [
            (imaging_film_burn_role.picture, target.Source), (imaging_film_burn_role.heat, film.Run.Heat),
        ], Some(target.Extent));

    private static Imaging_film_burning Stated(ImageFilter.Burned film)
        => new() {
            seconds = film.Run.Time.TotalSeconds, burn = film.Burn.Parameters(), stop = film.Burn.Stop.Parameters(),
            frame = Placed(film.Burn.Gauge, film.Run, Running(Some(film.Burn.Stop), film.Run.Time), first: 0, film_stage_code.print),
        };
}

public static class FilmExposures {
    extension(FilmProcess process) {
        [Description("Light of a spectral render as the layers of this film record it. Each slice of the texture holds one wavelength, the first and the step between two as stated: the reflectance of what is seen, or radiant exposure in J/(m² µm). Light the layers recorded before can be added. ImageFilter.Photographed develops the picture once it is told that it is layered")]
        public Fin<Picture> Exposed(IGpuResource slices, UnitsNet.Length shortest, UnitsNet.Length interval, bool radiant = false, Option<Picture> before = default)
            => process.Table(Gamut.StandardRgb).Map(table => new KernelRun(KernelRecord.Kernel(new Film_exposure {
                light = radiant ? film_light_code.radiance : film_light_code.reflectance, shortest = (float)shortest.Micrometers, interval = (float)interval.Micrometers,
            }, ShaderFunction.ImagingFilmExposure) with {
                Reads = [KernelResource.Unbound, Picture.Of(slices, new PixelContent.Values()), KernelResource.Of(before), table],
            }, new KernelOutput.Picture()).Picture());
    }
}
