using System.ComponentModel;
using System.Numerics;
using System.Runtime.InteropServices;
using Foundation;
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

    internal static unsafe Fin<Work> Table(ProceduralField.FilmTable table, PixelExtent extent) {
        Film_tables stages = Stages(table.Process, table.Working);
        return Work.Draw((table, extent), extent, (scope, _, destination) =>
            scope.Record([new PlannedOperation(BundledNativeLibrary.Export(nameof(Planners.imaging_film_table_plan)),
                pins => (nint)pins.Of<Film_tables>(new[] { stages }), extent,
                [new((uint)film_role.table, Some<IMTLResource>(destination.Texture), Filled: false)])], table).Map(static _ => unit));
    }

    private static Film_tables Stages(FilmProcess process, Gamut working) => new() {
        camera = process.Camera.Parameters(working), print = process.Print.Map(stage => stage.Parameters(working)).IfNone(default(Film_stage)),
        printing = process.Printing.Parameters(), projection = process.Projection.Parameters(), working = working.Parameters(),
    };

    internal static KernelRecord Grained(PositionalOperation.PictureGrain grain) {
        return KernelRecord.Of(bind => new Picture_grain {
            scan = grain.Scan.Map(plane => bind(plane)).IfNone(default(metal_table_texture)), chroma = grain.Chroma,
            crystals = grain.Stock.Grain.Parameters(), image = (film_image_code)grain.Stock.Image, ceiling = new Vector4(Ceiling(0), Ceiling(1), Ceiling(2), Ceiling(3)),
            grain = new Film_grain {
                frame = new Film_frame {
                    stage = film_stage_code.camera, index = unchecked((int)grain.Seed.Draw), reel = unchecked((uint)grain.Seed.Seed) ^ grain.Seed.Stream,
                    pixel = (float)grain.Pixel.Micrometers, origin = grain.Origin.Parameters(),
                },
                amount = grain.Amount,
            },
        });

        float Ceiling(int layer) => grain.Stock.Layers.At(layer).Map(static held => held.Curve.Contrast * (held.Curve.Shoulder - held.Curve.Toe)).IfNone(0f);
    }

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
        => pictures.IsEmpty ? IO.pure(Option<MPSImage>.None)
            : from images in pictures.MapM(scope.Image)
              from size in IO.lift(images[0].Dimensions)
              from stack in scope.Rented(() => new MTLTextureDescriptor {
                  TextureType = MTLTextureType.k2DArray, PixelFormat = MTLPixelFormat.RGBA16Float, Width = (nuint)size.Width, Height = (nuint)size.Height, ArrayLength = (nuint)images.Count,
                  MipmapLevelCount = (nuint)(int.Log2(int.Max(size.Width, size.Height)) + 1), StorageMode = MTLStorageMode.Private, Usage = MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite,
              })
              from drawn in images.Map((image, slice) => Copied(scope, image, stack, slice)).IterM(identity)
              from reduced in scope.Stream.Blit(blit => blit.GenerateMipmaps(stack))
              from wrapped in scope.Wrap(stack)
              select Some(wrapped);

    private static IO<Unit> Copied(CommandScope scope, MPSImage image, IMTLTexture stack, int slice)
        => from view in use(IO.lift(() => Optional(stack.CreateTextureView(stack.PixelFormat, MTLTextureType.k2D, new NSRange(0, 1), new NSRange(slice, 1)))
               .ToFin(Fault.Of(MetalReason.Refused, (stack.ArrayLength, slice)))))
           from plane in scope.Wrap(view)
           from copied in scope.Dispatch(new KernelRecord(ShaderFunction.PresentCopy), plane, [Some(image)])
           select copied;

    // --- [REACH]

    [Description("How far a picture on film reads around a pixel, refused where it reads all of it")]
    internal static Fin<EffectReach> Reach(ImageFilter filter)
        => filter switch {
            ImageFilter.Photographed film => Planned(film).Window().Bind(window => (window.Across, window.Down)
                .Apply((across, down) => new EffectReach(int.Max(across, down), window.Step)).As().ToFin(Fault.Of(ImagingReason.Unsupported, filter.GetType()))),
            ImageFilter.Worn { Film.Wear.Gate: var gate } worn => gate.Map(held => Read(Gated(worn, held, 0u, 0u))).IfNone(static () => new EffectReach(0)),
            _ => Fault.Of(ImagingReason.Unsupported, filter.GetType()),
        };

    private static Fin<EffectReach> Read(Film_gate gate) {
        Vector2 texels = FilmTypes.imaging_film_gate_reach(gate) / gate.marking.frame.pixel;
        return Fault.Unless(float.IsFinite(texels.X), ImagingReason.Unsupported, nameof(ImageFilter.Worn))
            .Map(_ => new EffectReach(int.CreateSaturating(float.Ceiling(float.Max(texels.X, texels.Y))) + 1));
    }

    private static unsafe PlannedOperation Planned(ImageFilter.Photographed film)
        => new(BundledNativeLibrary.Export(nameof(Planners.imaging_film_plan)), pins => (nint)pins.Of<Film_photograph>(new[] { Stated(pins, film) }), film.Run.Extent,
            [new PlannedResource((uint)film_role.scene, None, Filled: true)]) { Wanted = 1UL << (int)film_role.picture };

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
            (film.Wear.Wears, rows.Behind(film.Wear.Damage.Parameters(placed, marks, events), ShaderFunction.ImagingFilmDamage)),
            .. film.Wear.Gate.ToSeq().Map(gate => (Drawn: true, Record: rows.Behind(Gated(worn, gate, marks, events), ShaderFunction.ImagingFilmGate))),
        ];
        Seq<KernelRecord> drawn = steps.Filter(static step => step.Drawn).Map(static step => step.Record).Strict();
        return (from valid in IO.lift(Fault.Unless(
                    film.Leaks.Count <= (int)Light_leak_limit.leaks && film.Wear.Marks.Count <= (int)Film_damage_limit.populations && film.Wear.Events.Count <= (int)Film_damage_limit.events
                        && film.Wear.Marks.ForAll(static held => held.Points.Count <= (int)Film_damage_limit.points) && (!film.Wear.Wears || film.Wear.Damage.Stock is not FilmStockCode.None),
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
        => (from before in film.Before.Traverse(target.Read).As()
            from passed in film.Passed.Traverse(target.Read).As()
            from guide in film.Run.Guide.Traverse(target.Scope.Image).As()
            from drawings in Drawings(target.Scope, film.Run.Drawings)
            from drawn in target.Scope.Record(nameof(Planners.imaging_film_plan), pins => Stated(pins, film), target.Extent,
                ((uint)(film.Transmits ? film_role.transmitted : film_role.picture), target.Destination), [
                    ((uint)film_role.scene, Some(target.Source)), ((uint)film_role.exposed, before), ((uint)film_role.transmitted, passed),
                    ((uint)film_role.guide, guide), ((uint)film_role.drawings, drawings),
                ])
            select drawn).Bracket();

    private static unsafe Film_photograph Stated(PinnedMemory pins, ImageFilter.Photographed pass) {
        (FilmPhotograph film, FilmRun run) = (pass.Film, pass.Run);
        Film_frame negative = Placed(film.Gauge, run, Running(film.Sticks, run.Time), film.First, film_stage_code.camera);
        return new() {
            process = Stages(film.Process, pass.Working), gauge = film.Gauge.Parameters(), print_gauge = film.PrintGauge.Map(static gauge => gauge.Parameters()).IfNone(default(Film_gauge)),
            exposure = new Film_exposure {
                light = pass.Layered ? film_light_code.layers : film_light_code.color,
                flicker = film.Flicker * FilmTypes.imaging_film_drift(negative, Exposing, float.Abs(negative.gauge.rate)),
            },
            seconds = run.Time.TotalSeconds, first = film.First, origin = run.Origin.Parameters(), width = (uint)run.Extent.Width, height = (uint)run.Extent.Height,
            stop = Pinned(pins, film.Sticks.Map(static held => held.Parameters())), burn = Pinned(pins, film.Burn.Map(static held => held.Parameters())),
            finish = new Film_finish { color = film.Color },
            camera = Strip(pins, film.Camera, film.CameraGrain, run.Reel), print = Strip(pins, film.Print, film.PrintGrain, run.Reel),
            taking = Passage(pins, film.Camera), showing = Passage(pins, film.Print),
            leaks = pins.Of<Light_leak>(film.Leaks.Map(leak => leak.Parameters(negative, pass.Working)).ToArray()), leak_count = (nuint)film.Leaks.Count,
        };
    }

    private static unsafe Film_strip Strip(PinnedMemory pins, FilmWear wear, Vector3 grain, uint reel)
        => new() {
            grain = grain, reel = reel, wear = MarkRows.Of(wear).Pinned(pins),
            damage = Pinned(pins, Some(wear).Filter(static held => held.Wears).Map(static held => held.Damage.Parameters(default(Film_frame), 0u, 0u))),
        };

    private static unsafe Film_passage Passage(PinnedMemory pins, FilmWear wear)
        => new() { gate = Pinned(pins, wear.Gate.Map(static held => held.Parameters(default(Film_frame), 0u, 0u, stood: 0))), wear = MarkRows.Of(wear).Pinned(pins) };

    private static unsafe T* Pinned<T>(PinnedMemory pins, Option<T> held) where T : unmanaged
        => pins.Of<T>(held.Map(static value => (ReadOnlyMemory<T>)new[] { value }).IfNone(default(ReadOnlyMemory<T>)));

    // --- [BURNS]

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
