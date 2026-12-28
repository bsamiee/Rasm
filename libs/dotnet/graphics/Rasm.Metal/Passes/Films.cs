using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Tone;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;
using Rasm.Traversals;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Films {
    // --- [RECORDS]

    internal static Fin<Work> Table(ProceduralField.FilmTable table)
        => Tables(table.Process, table.Working.Parameters()).Map<Work>(static settings => new Work.Kernel(Parameters.Of(settings).Called("imaging_film_table", 1L << 14)));

    private static Fin<Film_tables> Tables(FilmProcess process, metal_working_gamut working)
        => from scene in Spectrum(process.SceneSpectrum)
           from printer in Spectrum(process.PrinterSpectrum)
           from projector in Spectrum(process.ProjectorSpectrum)
           select new Film_tables {
               camera = new Film_stage {
                   stock = process.Camera.Code(), crystals = process.Crystals.Code(), halation = process.Halation.Code(), crystal_size = process.CrystalSize, halation_size = process.HalationSize,
                   lamp = new Film_lamp { temperature = Kelvins(process.Illuminant), spectrum = scene }, stops = process.Exposure, seconds = Seconds(process.ExposureTime),
                   flash = process.Flash, backing = process.Backing, process = Development(process.Negative),
               },
               print = new Film_stage {
                   stock = process.Print.Code(), crystal_size = 1f, halation_size = 1f, lamp = new Film_lamp { spectrum = printer }, stops = process.PrintExposure,
                   seconds = Seconds(process.PrintTime), flash = process.PrintFlash, backing = 1f, process = Development(process.Positive),
               },
               printing = new Film_printing { points = process.PrinterPoints, timing = process.Timing, tracking = process.Tracking, grade = process.Grade, enlargement = process.Enlargement },
               projection = new Film_projection {
                   lamp = new Film_lamp { temperature = Kelvins(process.Lamp), spectrum = projector }, adaptation = process.Adaptation, stops = process.Projection, flare = process.Flare,
                   lens = (float)process.Lens.Micrometers,
               },
               working = working,
           };

    private static Film_process Development(FilmDevelopment development) => new() {
        image = development.Image.Map(static image => image.Map(exposed: film_image_code.exposed, unexposed: film_image_code.unexposed)).IfNone(film_image_code.published),
        push = development.Push, seconds = Seconds(development.Time), temperature = Kelvins(development.Temperature), agitation = development.Agitation, inhibition = development.Inhibition,
        retained_silver = development.RetainedSilver, tint = development.Tint, tone = development.Tone,
    };

    private static float Seconds(Option<NodaTime.Duration> duration) => duration.Map(static held => (float)held.TotalSeconds).IfNone(0f);

    private static float Kelvins(Option<UnitsNet.Temperature> temperature) => temperature.Map(static held => (float)held.Kelvins).IfNone(0f);

    private static Fin<Film_spectrum> Spectrum(Option<FilmSpectrum> measured)
        => measured.Match(None: static () => default(Film_spectrum), Some: static held =>
            Fault.Unless(held.Values.Count is > 1 and <= (int)MediaTypes.film_spectrum_limit && held.Values.ForAll(static sample => float.IsFinite(sample) && sample >= 0f)
                && held.Values.Exists(static sample => sample > 0f), ImagingReason.Range, held.Values.Count).Map(_ => {
                    Film_spectrum spectrum = new() { shortest = (float)held.Shortest.Micrometers, interval = (float)held.Interval.Micrometers, count = (uint)held.Values.Count };
                    held.Values.AsSpan().CopyTo(spectrum.values);
                    return spectrum;
                }));

    internal static Parameters Grained(PositionalOperation.PictureGrain grain)
        => Parameters.Of(bind => new Picture_grain {
            scan = grain.Scan.Map(plane => bind(plane)).IfNone(default(metal_table_texture)), stock = grain.Stock.Code(), chroma = grain.Chroma,
            grain = new Film_grain {
                frame = new Film_frame {
                    stage = film_stage_code.camera, index = unchecked((int)grain.Seed.Draw), reel = unchecked((uint)grain.Seed.Seed), pixel = (float)grain.Pixel.Micrometers, origin = grain.Origin.Parameters(),
                },
                amount = grain.Amount,
            },
        });

    // --- [PLACES]

    private static Film_frame Placed(FilmFrame frame, PixelExtent extent, Point origin, film_stage_code stage, float enlargement = 1f) => new() {
        gauge = new Film_gauge {
            picture = new Vector2(1f, (float)extent.Height / extent.Width) * (enlargement * (float)frame.Width.Micrometers), pitch = enlargement * (float)frame.Pitch.Micrometers,
            travel = (float)frame.Travel.Radians, rate = frame.Rate,
        },
        stage = stage, index = frame.Index, reel = unchecked((uint)frame.Seed), pixel = enlargement * (float)(frame.Width / extent.Width).Micrometers, origin = origin.Parameters(),
    };

    private static Film_span Span(FilmSpan span) => new() { first = span.First, count = (uint)span.Count, fade = span.Fade };

    // --- [MARKS]

    private static Film_marks Mark(FilmMarks marks, int point) => new() {
        shape = marks.Shape.Code(), place = marks.Place.Code(), span = Span(marks.Span), density = marks.Density, gathering = marks.Gathering, burst = (float)marks.Burst.Micrometers,
        size = (float)marks.Size.Micrometers, size_spread = marks.SizeSpread, width = (float)marks.Width.Micrometers, taper = marks.Taper, roughness = marks.Roughness,
        angle = (float)marks.Angle.Radians, angle_spread = (float)marks.AngleSpread.Radians, curl = (float)marks.Curl.Radians, wander = (float)marks.Wander.Micrometers, pace = marks.Pace,
        variation = marks.Variation, depth = (float)marks.Depth.Micrometers, opacity = marks.Opacity, thinning = marks.Thinning, height = (float)marks.Height.Micrometers, shadow = marks.Shadow,
        clearness = marks.Clearness, across = (float)marks.Across.Micrometers, along = marks.Along, interval = marks.Interval, first_point = (uint)point, points = (uint)marks.Points.Count,
        seed = unchecked((uint)marks.Seed),
    };

    private static Film_marking Marking(Film_frame frame, FilmWear wear, Vector2 lamp, float defocus) => new() {
        frame = frame, amount = wear.Amount, lamp = lamp, defocus = defocus, wetting = wear.Wetting, marks = (uint)wear.Marks.Count, events = (uint)wear.Events.Count,
    };

    private static KernelDispatch Marked<T>(T record, FilmWear wear, string entry) where T : unmanaged {
        Seq<int> points = wear.Marks.Scan(0, static (first, marks) => first + marks.Points.Count);
        return Parameters.Of(record, payload: [
            .. MemoryMarshal.AsBytes<Film_marks>([.. wear.Marks.Zip(points, Mark)]),
            .. MemoryMarshal.AsBytes<Film_event>([.. wear.Events.Map(static held => new Film_event { span = Span(held.Span), lift = held.Lift })]),
            .. MemoryMarshal.AsBytes<Film_point>([.. wear.Marks.Bind(static marks => marks.Points).Map(static point => new Film_point {
                across = point.Across, along = point.Along, width = point.Width, pressure = point.Pressure,
            })]),
        ]).Called(entry, 8L * (1L + wear.Marks.Count));
    }

    private static KernelDispatch Damaged(FilmWear wear, Film_frame frame, film_stock_code stock)
        => Marked(new Film_damage {
            marking = Marking(frame, wear, wear.Lamp, wear.Defocus), fading = wear.Fading, stain = wear.Stain, unevenness = wear.Unevenness, unevenness_size = (float)wear.UnevennessSize.Micrometers,
            stock = stock,
        }, wear, "imaging_film_damage");

    private static IO<Option<MPSImage>> Guided(CommandScope scope, FilmWear wear) => wear.Guide.Traverse(scope.Image).As();

    // --- [LEAKS]

    private static KernelDispatch Leaked(Seq<FilmLeak> leaks, Film_frame frame)
        => new Parameters(MemoryMarshal.AsBytes<Light_leak>([.. leaks.Map(leak => new Light_leak {
            frame = frame, place = leak.Place.Code(), span = Span(leak.Span), color = leak.Color, exposure = leak.Exposure, back = leak.Back.Flag, transmission = leak.Transmission,
            angle = (float)leak.Angle.Radians, along = (float)leak.Along.Micrometers, scatter = (float)leak.Scatter.Micrometers, width = (float)leak.Width.Micrometers,
            distance = (float)leak.Distance.Micrometers, reach = (float)leak.Reach.Micrometers, variation = leak.Variation, drift = (float)leak.Drift.Micrometers, pace = leak.Pace,
            flicker = leak.Flicker, interval = leak.Interval, openings = leak.Openings, seed = unchecked((uint)leak.Seed),
        })]).ToArray(), []).Called("imaging_light_leak", leaks.Sum(static leak => 1L + leak.Openings)) with { Companion = Parameters.Of((uint)leaks.Count).Bytes };

    // --- [PICTURES]

    internal static IO<Unit> Worn(Target target, ImageFilter.FilmDamage worn)
        => Guided(target.Scope, worn.Wear).Bind(guide => target.Scope.DispatchSlots(
            Damaged(worn.Wear, Placed(worn.Frame, worn.Extent, worn.Origin, film_stage_code.print), worn.Stock.Code()), target.Destination, [Some(target.Source), None, guide, None]));

    internal static IO<Unit> Gated(Target target, ImageFilter.FilmGate shown)
        => Guided(target.Scope, shown.Wear).Bind(guide => target.Scope.DispatchSlots(Marked(new Film_gate {
            marking = Marking(Placed(shown.Frame, shown.Extent, shown.Origin, film_stage_code.print), shown.Wear, shown.Gate.Lamp, shown.Gate.Defocus),
            opening = shown.Gate.Opening, corner = (float)shown.Gate.Corner.Micrometers, edge = (float)shown.Gate.Edge.Micrometers,
            shift = new Vector2((float)shown.Gate.ShiftAcross.Micrometers, (float)shown.Gate.ShiftAlong.Micrometers),
            weave = new Vector2((float)shown.Gate.Across.Micrometers, (float)shown.Gate.Along.Micrometers), pace = shown.Gate.Rate, jump = (float)shown.Gate.Jump.Micrometers,
            slip = shown.Gate.Slip.Map(static slip => new Film_slip { frame = slip.Frame, distance = slip.Distance, settling = slip.Settling }).IfNone(default(Film_slip)),
            breathing = (float)shown.Gate.Breathing.Micrometers, focal_length = (float)shown.Gate.FocalLength.Micrometers, flicker = shown.Gate.Flicker, flutter = shown.Gate.Flutter,
        }, shown.Wear, "imaging_film_gate"), target.Destination, [Some(target.Source), None, guide]));

    internal static IO<Unit> Fogged(Target target, ImageFilter.LightLeak fog)
        => target.Scope.Dispatch(Leaked(fog.Leaks, Placed(fog.Frame, fog.Extent, fog.Origin, film_stage_code.camera)), target.Destination, [target.Source]);

    // --- [PHOTOGRAPHS]

    internal static IO<Unit> Photographed(Target target, ImageFilter.Film film)
        => target.Scope.Image(film.Table).Bind(table => new Roll(target, film, table).Projected());

    private sealed record Roll(Target Target, ImageFilter.Film Film, MPSImage Table) {
        private const float LongestTexel = 60f;

        private film_stage_code Shown => Film.Printed ? film_stage_code.print : film_stage_code.camera;

        private Film_frame Frame(film_stage_code stage) => Placed(Film.Frame, Film.Extent, Film.Origin, stage, stage == film_stage_code.print ? Film.Enlargement : 1f);

        internal IO<Unit> Projected()
            => (from stops in IO.pure(Film.Frame.Flicker * HashSeed.Of<FilmFrame>(Film.Frame.Seed, (uint)Film.Frame.Index).Swing)
                from light in Plane()
                from exposed in Exposed(stops, light)
                from projected in (Stage(film_stage_code.camera, Film.Frame.CameraGrain, Film.Frame.CameraWear)
                        + (Film.Printed
                            ? Seq<Func<MPSImage, MPSImage, IO<Unit>>>((dyes, paper) => RunSlots(Parameters.NoArguments.Called("imaging_film_printing"), paper, [Some(dyes), None]))
                                + Stage(film_stage_code.print, Film.Frame.PrintGrain, Film.Frame.PrintWear)
                            : [])
                        + Seq<Func<MPSImage, MPSImage, IO<Unit>>>(
                            (dyes, passed) => Run(Placed("imaging_film_transmission", Shown), passed, dyes),
                            (passed, screen) => Run(Placed("imaging_film_projection", Shown), screen, passed)))
                    .FoldM(light, (held, step) => Target.Scope.Chain(Target.Extent, held, (prior, next) => step(prior, next), MPSImageFeatureChannelFormat.Float16))
                from focus in Plane()
                from focused in Spread(projected, focus, film_spread_code.lens, Shown)
                from finished in Run(Parameters.Of(new Film_finish { color = Film.Frame.Color }).Called("imaging_film_finish"), Target.Destination, focus, Target.Source)
                select finished).Bracket();

        private IO<Unit> Exposed(float stops, MPSImage output) {
            return Film.Exposure switch {
                FilmExposureSource.Scene when Film.Frame.Leaks.IsEmpty => Lit(film_light_code.color, None),
                FilmExposureSource.Scene => (from fog in Plane()
                                             from fallen in Target.Scope.DispatchSlots(Leaked(Film.Frame.Leaks, Frame(film_stage_code.camera)), fog, [None])
                                             from lit in Lit(film_light_code.color, Some<MPSImage>(fog))
                                             select lit).Bracket(),
                FilmExposureSource.IntegratedLayers => Lit(film_light_code.layers, None),
                FilmExposureSource.SceneWithLeak leak => Target.Read(leak.IntegratedLayerLeak).Bind(image => Lit(film_light_code.color, Some(image))),
            };

            IO<Unit> Lit(film_light_code light, Option<MPSImage> held)
                => RunSlots(Parameters.Of(new Film_exposure { light = light, flicker = stops }).Called("imaging_film_exposure"), output, [Some(Target.Source), None, held]);
        }

        // --- [STAGES]

        private Seq<Func<MPSImage, MPSImage, IO<Unit>>> Stage(film_stage_code stage, Vector3 grain, Option<FilmWear> wear)
            => Seq<Func<MPSImage, MPSImage, IO<Unit>>>((light, image) => Developed(light, image, stage), (image, dyes) => Dyed(image, dyes, grain, stage))
                + wear.ToSeq().Map<Func<MPSImage, MPSImage, IO<Unit>>>(held => (dyes, worn) => Guided(Target.Scope, held).Bind(guide => RunSlots(
                    Damaged(held, Frame(stage), film_stock_code.none), worn, [Some(dyes), None, guide])));

        private IO<Unit> Developed(MPSImage light, MPSImage image, film_stage_code stage)
            => (from soft in Plane()
                from softened in Spread(light, soft, film_spread_code.light, stage)
                from halo in Halo(light, stage)
                from inhibitor in Plane()
                from inhibited in (from formed in Plane()
                                   from released in Run(Placed("imaging_film_inhibition", stage), formed, soft)
                                   from spread in Spread(formed, inhibitor, film_spread_code.inhibitor, stage)
                                   select spread).Bracket()
                from developed in Run(Placed("imaging_film_development", stage), image, soft, halo, inhibitor)
                select developed).Bracket();

        private IO<Unit> Dyed(MPSImage image, MPSImage dyes, Vector3 amount, film_stage_code stage)
            => amount == Vector3.Zero
                ? RunSlots(Placed("imaging_film_dyes", stage), dyes, [Some(image), None, None, None])
                : (from crystals in Seq(0, 1, 2).MapM(_ => Plane())
                   from drawn in Run(Parameters.Of(new Film_grain { frame = Frame(stage), amount = amount }).Called("imaging_film_grain", 40L), crystals, image)
                   from clouds in Seq(0, 1, 2).MapM(_ => Plane())
                   from spread in Run(Placed("imaging_film_clouds", stage, 9L), clouds, [.. crystals])
                   from joined in Run(Placed("imaging_film_dyes", stage, 9L), dyes, [image, .. clouds])
                   select joined).Bracket();

        // --- [LIGHT]

        private IO<Unit> Spread(MPSImage light, MPSImage output, film_spread_code cause, film_stage_code stage) {
            Film_spread across = new() { frame = Frame(stage), cause = cause };
            return (from middle in Plane()
                    from first in Run(Parameters.Of(across).Called("imaging_film_spread"), middle, light)
                    from second in Run(Parameters.Of(across with { vertical = 1u }).Called("imaging_film_spread"), output, middle)
                    select second).Bracket();
        }

        private IO<MPSImage> Halo(MPSImage light, film_stage_code stage) {
            Film_frame frame = Frame(stage);
            int halvings = int.Max((int)float.Floor(float.Log2(LongestTexel / frame.pixel)), 0);
            return from pyramid in Resampling.Pyramid(Target.Extent, light, int.Min(halvings, int.Log2(Target.Extent.Width)), int.Min(halvings, int.Log2(Target.Extent.Height)), (image, size, _) =>
                       from coarse in Target.Scope.Scratch(size, format: MPSImageFeatureChannelFormat.Float16)
                       from halved in Target.Scope.Dispatch("imaging_film_reduction", coarse, [image], 4L)
                       select (MPSImage)coarse)
                   let smallest = pyramid[^1]
                   from halo in Target.Scope.Scratch(smallest.Extent, format: MPSImageFeatureChannelFormat.Float16)
                   from spread in Run(Parameters.Of(frame with { pixel = frame.pixel * Target.Extent.Width / smallest.Extent.Width }).Called("imaging_film_halation", 128L), halo, smallest.Image)
                   select (MPSImage)halo;
        }

        // --- [DISPATCHES]

        private IO<MPSTemporaryImage> Plane() => Target.Scope.Scratch(Target.Extent, format: MPSImageFeatureChannelFormat.Float16);

        private KernelDispatch Placed(string entry, film_stage_code stage, long taps = 1L) => Parameters.Of(Frame(stage)).Called(entry, taps);

        private IO<Unit> RunSlots(KernelDispatch dispatch, MPSImage output, Seq<Option<MPSImage>> inputs) => Target.Scope.DispatchSlots(dispatch, output, inputs.Add(Some(Table)));

        private IO<Unit> Run(KernelDispatch dispatch, MPSImage output, params Seq<MPSImage> inputs) => Target.Scope.Dispatch(dispatch, output, inputs.Add(Table));

        private IO<Unit> Run(KernelDispatch dispatch, Seq<MPSTemporaryImage> output, params Seq<MPSImage> inputs)
            => Target.Scope.Dispatch(dispatch, output[0], inputs.Add(Table), additionalDestinations: output.Tail.Map<MPSImage>(static image => image));
    }
}
