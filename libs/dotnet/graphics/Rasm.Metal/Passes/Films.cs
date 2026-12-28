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

    internal static unsafe Fin<Work> Table(ProceduralField.FilmTable table, PixelExtent extent) {
        FilmProcess process = table.Process;
        Film_tables stages = new() {
            camera = process.Camera.Parameters(table.Working), print = process.Print.Map(stage => stage.Parameters(table.Working)).IfNone(default(Film_stage)),
            printing = process.Printing.Parameters(), projection = process.Projection.Parameters(), working = table.Working.Parameters(),
        };
        return Work.Draw((table, extent), extent, (scope, _, destination) =>
            scope.Record([new PlannedOperation(BundledNativeLibrary.Export(nameof(Planners.imaging_film_table_plan)),
                pins => (nint)pins.Of<Film_tables>(new[] { stages }), extent,
                [new((uint)film_role.table, Some<IMTLResource>(destination.Texture), Filled: false)])], table).Map(static _ => unit));
    }

    internal static KernelRecord Grained(PositionalOperation.PictureGrain grain) {
        return KernelRecord.Of(bind => new Picture_grain {
            scan = grain.Scan.Map(plane => bind(plane)).IfNone(default(metal_table_texture)), chroma = grain.Chroma,
            crystals = grain.Stock.Grain.Parameters(), image = (film_image_code)grain.Stock.Image, ceiling = new Vector4(Ceiling(0), Ceiling(1), Ceiling(2), Ceiling(3)),
            grain = new Film_grain {
                frame = new Film_frame {
                    stage = film_stage_code.camera, index = unchecked((int)grain.Seed.Draw), reel = Reel(grain.Seed), pixel = (float)grain.Pixel.Micrometers, origin = grain.Origin.Parameters(),
                },
                amount = grain.Amount,
            },
        });

        float Ceiling(int layer) => grain.Stock.Layers.At(layer).Map(static held => held.Curve.Contrast * (held.Curve.Shoulder - held.Curve.Toe)).IfNone(0f);
    }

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
