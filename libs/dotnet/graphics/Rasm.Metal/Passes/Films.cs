using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using Metal;
using MetalPerformanceShaders;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Color;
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

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Films {
    private enum SeedUse : uint { Wear = 3, Marks, Gate, Flicker }

    // --- [RECORDS]

    internal static unsafe Fin<Work> Table(ProceduralField.FilmTable table, PixelExtent extent)
        => Tables(table.Process, table.Working.Parameters()).Map(process => Work.Draw((table, extent), extent, (scope, _, destination) =>
            scope.Record([new PlannedOperation(BundledNativeLibrary.Export(nameof(Planners.imaging_film_table_plan)),
                pins => (nint)pins.Of<Film_tables>(new[] { process }), extent,
                [new((uint)film_role.table, Some<IMTLResource>(destination.Texture), Filled: false)])], table).Map(static _ => unit)));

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
            Fault.Unless(held.Values.Count is > 1 and <= MediaTypes.film_spectrum_limit && held.Values.ForAll(static sample => float.IsFinite(sample) && sample >= 0f)
                && held.Values.Exists(static sample => sample > 0f), ImagingReason.Range, held.Values.Count).Map(_ => {
                    Film_spectrum spectrum = new() { shortest = (float)held.Shortest.Micrometers, interval = (float)held.Interval.Micrometers, count = (uint)held.Values.Count };
                    held.Values.AsSpan().CopyTo(spectrum.values);
                    return spectrum;
                }));

    internal static KernelRecord Grained(PositionalOperation.PictureGrain grain)
        => KernelRecord.Of(bind => new Picture_grain {
            scan = grain.Scan.Map(plane => bind(plane)).IfNone(default(metal_table_texture)), stock = grain.Stock.Code(), chroma = grain.Chroma,
            grain = new Film_grain {
                frame = new Film_frame {
                    stage = film_stage_code.camera, index = unchecked((int)grain.Seed.Draw), reel = Reel(grain.Seed), pixel = (float)grain.Pixel.Micrometers, origin = grain.Origin.Parameters(),
                },
                amount = grain.Amount,
            },
        });

    private static Fin<Unit> Worn(FilmWear wear) => Fault.Unless(wear.Marks.Count <= (int)Film_damage_limit.populations, ImagingReason.Range, wear.Marks.Count);

    internal static Fin<KernelRecord> Damaged(PositionalOperation.PictureDamage damage)
        => Worn(damage.Wear).Map(_ => Marked(new Picture_damage {
            damage = Damage(damage.Wear, damage.Frame, damage.Extent, damage.Origin, film_stage_code.print, damage.Seed), stock = damage.Stock.Code(),
        }, damage.Wear, film_stage_code.print, damage.Seed));

    private static Film_format Format(FilmFrame frame, PixelExtent extent, film_stage_code stage) => new() { pixel = (float)(frame.Width / extent.Width).Micrometers, stage = stage };

    private static uint Reel(HashSeed seed) => unchecked((uint)seed.Seed) ^ seed.Stream;

    private static Vector2 Size(FilmFrame frame, PixelExtent extent) => new Vector2(1f, (float)extent.Height / extent.Width) * (float)frame.Width.Micrometers;

    private static Film_damage Damage(FilmWear wear, FilmFrame frame, PixelExtent extent, Point origin, film_stage_code stage, HashSeed seed)
        => wear.Parameters(Format(frame, extent, stage), origin.Parameters(), Size(frame, extent), (float)frame.Pitch.Micrometers, (uint)frame.Index, seed.Use((uint)SeedUse.Wear).Parameters(),
            (uint)wear.Marks.Count);

    private static KernelRecord Marked<T>(T record, FilmWear wear, film_stage_code stage, HashSeed seed) where T : unmanaged
        => KernelRecord.Of(record).Joined<Film_marks>([.. wear.Marks.Map((marks, at) => {
            (film_place_code place, Vector2 position, uint single) = marks.Place switch {
                FilmPlace.Strip => (film_place_code.strip, Vector2.Zero, 0u),
                FilmPlace.Gate => (film_place_code.gate, Vector2.Zero, 0u),
                FilmPlace.Single held => (film_place_code.frame, new Vector2((float)held.Across.Micrometers, (float)held.Along.Micrometers), (uint)held.Frame),
            };
            return (marks with { Density = marks.Density * wear.Amount }).Parameters(place, position, single,
                (seed with { Seed = marks.Seed ^ seed.Seed }).Use((uint)SeedUse.Marks, (uint)(wear.Marks.Count * (int)stage + at)).Parameters());
        })]);

    // --- [PHOTOGRAPHS]

    internal static IO<Unit> Gated(Target target, ImageFilter.FilmGate shown)
        => target.Scope.Dispatch(KernelRecord.Of(shown.Gate.Parameters(Format(shown.Frame, shown.Extent, film_stage_code.print), shown.Origin.Parameters(), Size(shown.Frame, shown.Extent),
            new Vector2((float)shown.Gate.Across.Micrometers, (float)shown.Gate.Along.Micrometers), shown.Frame.Index / shown.Frame.Rate * shown.Gate.Rate, (uint)shown.Frame.Index,
            shown.Seed.Use((uint)SeedUse.Gate).Parameters())), target.Destination, [target.Source]);

    internal static IO<Unit> Photographed(Target target, ImageFilter.Film film)
        => target.Scope.Image(film.Table).Bind(table => new Roll(target, film, table).Projected());

    private sealed record Roll(Target Target, ImageFilter.Film Film, MPSImage Table) {
        private const float LongestTexel = 60f;

        private film_stage_code Shown => Film.Printed ? film_stage_code.print : film_stage_code.camera;

        private Film_frame Frame(film_stage_code stage) {
            float enlargement = stage == film_stage_code.print ? Film.Enlargement : 1f;
            return new() {
                gauge = new Film_gauge { picture = enlargement * Size(Film.Frame, Film.Extent), pitch = enlargement * (float)Film.Frame.Pitch.Micrometers, rate = Film.Frame.Rate },
                stage = stage, index = Film.Frame.Index, reel = Reel(Film.Seed), pixel = enlargement * Format(Film.Frame, Film.Extent, stage).pixel,
                origin = Film.Origin.Parameters(),
            };
        }

        internal IO<Unit> Projected()
            => (from stops in IO.pure(Film.Frame.Flicker * Film.Seed.Use((uint)SeedUse.Flicker, (uint)Film.Frame.Index).Swing)
                from light in Plane()
                from exposed in Exposed(stops, light)
                from projected in (Stage(film_stage_code.camera, Film.Frame.CameraGrain, Film.Frame.CameraWear)
                        + (Film.Printed
                            ? Seq<Func<MPSImage, MPSImage, IO<Unit>>>((dyes, paper) => RunSlots(new KernelRecord(ShaderFunction.ImagingFilmPrinting), paper, [Some(dyes), None]))
                                + Stage(film_stage_code.print, Film.Frame.PrintGrain, Film.Frame.PrintWear)
                            : [])
                        + Seq<Func<MPSImage, MPSImage, IO<Unit>>>(
                            (dyes, passed) => Run(Placed(ShaderFunction.ImagingFilmTransmission, Shown), passed, dyes),
                            (passed, screen) => Run(Placed(ShaderFunction.ImagingFilmProjection, Shown), screen, passed)))
                    .FoldM(light, (held, step) => Target.Scope.Chain(Target.Extent, held, (prior, next) => step(prior, next), MPSImageFeatureChannelFormat.Float16))
                from focus in Plane()
                from focused in Spread(projected, focus, film_spread_code.lens, Shown)
                from finished in Run(KernelRecord.Of(new Film_finish { color = Film.Frame.Color }).Called(ShaderFunction.ImagingFilmFinish), Target.Destination, focus, Target.Source)
                select finished).Bracket();

        private IO<Unit> Exposed(float stops, MPSImage output) {
            return Film.Exposure switch {
                FilmExposureSource.Scene => Lit(film_light_code.color, None),
                FilmExposureSource.IntegratedLayers => Lit(film_light_code.layers, None),
                FilmExposureSource.SceneWithLeak leak => Target.Read(leak.IntegratedLayerLeak).Bind(image => Lit(film_light_code.color, Some(image))),
            };

            IO<Unit> Lit(film_light_code light, Option<MPSImage> held)
                => RunSlots(KernelRecord.Of(new Film_exposure { light = light, flicker = stops }).Called(ShaderFunction.ImagingFilmExposure), output, [Some(Target.Source), None, held]);
        }

        // --- [STAGES]

        private Seq<Func<MPSImage, MPSImage, IO<Unit>>> Stage(film_stage_code stage, Vector3 grain, Option<FilmWear> wear)
            => Seq<Func<MPSImage, MPSImage, IO<Unit>>>((light, image) => Developed(light, image, stage), (image, dyes) => Dyed(image, dyes, grain, stage))
                + wear.ToSeq().Map<Func<MPSImage, MPSImage, IO<Unit>>>(held => (dyes, worn) => IO.lift(Worn(held)).Bind(_ => Run(
                    Marked(Damage(held, Film.Frame, Film.Extent, Film.Origin, stage, Film.Seed), held, stage, Film.Seed), worn, dyes)));

        private IO<Unit> Developed(MPSImage light, MPSImage image, film_stage_code stage)
            => (from soft in Plane()
                from softened in Spread(light, soft, film_spread_code.light, stage)
                from halo in Halo(light, stage)
                from inhibitor in Plane()
                from inhibited in (from formed in Plane()
                                   from released in Run(Placed(ShaderFunction.ImagingFilmInhibition, stage), formed, soft)
                                   from spread in Spread(formed, inhibitor, film_spread_code.inhibitor, stage)
                                   select spread).Bracket()
                from developed in Run(Placed(ShaderFunction.ImagingFilmDevelopment, stage), image, soft, halo, inhibitor)
                select developed).Bracket();

        private IO<Unit> Dyed(MPSImage image, MPSImage dyes, Vector3 amount, film_stage_code stage)
            => amount == Vector3.Zero
                ? RunSlots(Placed(ShaderFunction.ImagingFilmDyes, stage), dyes, [Some(image), None, None, None])
                : (from crystals in Seq(0, 1, 2).MapM(_ => Plane())
                   from drawn in Run(KernelRecord.Of(new Film_grain { frame = Frame(stage), amount = amount }).Called(ShaderFunction.ImagingFilmGrain), crystals, image)
                   from clouds in Seq(0, 1, 2).MapM(_ => Plane())
                   from spread in Run(Placed(ShaderFunction.ImagingFilmClouds, stage), clouds, [.. crystals])
                   from joined in Run(Placed(ShaderFunction.ImagingFilmDyes, stage), dyes, [image, .. clouds])
                   select joined).Bracket();

        // --- [LIGHT]

        private IO<Unit> Spread(MPSImage light, MPSImage output, film_spread_code cause, film_stage_code stage) {
            Film_spread across = new() { frame = Frame(stage), cause = cause };
            return (from middle in Plane()
                    from first in Run(KernelRecord.Of(across).Called(ShaderFunction.ImagingFilmSpread), middle, light)
                    from second in Run(KernelRecord.Of(across with { vertical = 1u }).Called(ShaderFunction.ImagingFilmSpread), output, middle)
                    select second).Bracket();
        }

        private IO<MPSImage> Halo(MPSImage light, film_stage_code stage) {
            Film_frame frame = Frame(stage);
            int halvings = int.Max((int)float.Floor(float.Log2(LongestTexel / frame.pixel)), 0);
            return from pyramid in Resampling.Pyramid(Target.Extent, light, int.Min(halvings, int.Log2(Target.Extent.Width)), int.Min(halvings, int.Log2(Target.Extent.Height)), (image, size, _) =>
                       from coarse in Target.Scope.Scratch(size, format: MPSImageFeatureChannelFormat.Float16)
                       from halved in Target.Scope.Dispatch(new KernelRecord(ShaderFunction.ImagingFilmReduction), coarse, [image])
                       select (MPSImage)coarse)
                   let smallest = pyramid[^1]
                   from halo in Target.Scope.Scratch(smallest.Extent, format: MPSImageFeatureChannelFormat.Float16)
                   from spread in Run(KernelRecord.Of(frame with { pixel = frame.pixel * Target.Extent.Width / smallest.Extent.Width }).Called(ShaderFunction.ImagingFilmHalation), halo, smallest.Image)
                   select (MPSImage)halo;
        }

        // --- [DISPATCHES]

        private IO<MPSTemporaryImage> Plane() => Target.Scope.Scratch(Target.Extent, format: MPSImageFeatureChannelFormat.Float16);

        private KernelRecord Placed(ShaderFunction function, film_stage_code stage) => KernelRecord.Of(Frame(stage)).Called(function);

        private IO<Unit> RunSlots(KernelRecord record, MPSImage output, Seq<Option<MPSImage>> inputs) => Target.Scope.Dispatch(record, output, inputs.Add(Some(Table)));

        private IO<Unit> Run(KernelRecord record, MPSImage output, params Seq<MPSImage> inputs) => Target.Scope.Dispatch(record, output, inputs.Add(Table).Map(Some));

        private IO<Unit> Run(KernelRecord record, Seq<MPSTemporaryImage> output, params Seq<MPSImage> inputs)
            => Target.Scope.Dispatch(record, output[0], (output.Tail.Map<MPSImage>(static image => image) + inputs.Add(Table)).Map(Some));
    }
}

public static class FilmExposures {
    extension(FilmProcess process) {
        [Description("Light of a spectral render as the layers of this film record it. Each slice of the texture holds one wavelength, and light the layers recorded before can be added. Develop it as a photograph whose exposure is FilmExposureSource.IntegratedLayers")]
        public Fin<Picture> Exposed(FilmCapture capture, IGpuResource slices, Option<Picture> before = default)
            => process.Table(Gamut.StandardRgb).Map(table => new KernelRun(KernelRecord.Kernel(new Film_exposure {
                light = capture.Holding.Map(reflectance: film_light_code.reflectance, radiance: film_light_code.radiance),
                shortest = (float)capture.Shortest.Micrometers, interval = (float)capture.Interval.Micrometers, flicker = capture.Flicker,
            }, ShaderFunction.ImagingFilmExposure) with {
                Reads = [KernelResource.Unbound, Picture.Of(slices, new PixelContent.Values()), KernelResource.Of(before), table],
            }, new KernelOutput.Picture()).Picture());
    }
}
