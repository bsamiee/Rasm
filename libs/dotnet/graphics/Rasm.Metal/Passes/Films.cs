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
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Traversals;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Films {
    private enum SeedUse : uint { Wear = 3, Marks, Gate, Flicker, Grain }

    // --- [RECORDS]

    internal static Fin<Work> Table(ProceduralField.FilmTable table) {
        Parameters process = Parameters.Of(table.Process.Parameters(table.Working.Parameters()));
        return table.Process.Laboratory.Match(
            Some: lab => from scene in Spectrum(lab.SceneSpectrum)
                         from printer in Spectrum(lab.PrinterSpectrum)
                         from projector in Spectrum(lab.ProjectorSpectrum)
                         let settings = new Film_lab { scene = scene, printer = printer, projector = projector, camera = Stage(lab.Camera), print = Stage(lab.Print) }
                         select (Work)new Work.Kernel(process.Called("film_lab_tables", 1L << 14) with { Companion = Parameters.Of(settings).Bytes }),
            None: () => new Work.Kernel(process.Called("film_tables", 1L << 14)));
    }

    private static Fin<Film_illuminant> Spectrum(Seq<float> samples)
        => samples.IsEmpty ? default(Film_illuminant) :
            Fault.Unless(samples.Count == (int)MediaTypes.film_illuminant_samples && samples.ForAll(static sample => float.IsFinite(sample) && sample >= 0f)
                && samples.Exists(static sample => sample > 0f), ImagingReason.Range, samples.Count).Map(_ => {
                    Film_illuminant spectrum = new() { measured = 1u };
                    samples.AsSpan().CopyTo(spectrum.power);
                    return spectrum;
                });

    private static Film_lab_stage Stage(FilmLabStage stage) => new() {
        exposure_seconds = (float)stage.Exposure.TotalSeconds, exposure_reference = (float)stage.ReferenceExposure.TotalSeconds, reciprocity = stage.Reciprocity,
        development_seconds = (float)stage.Development.TotalSeconds, development_reference = (float)stage.ReferenceDevelopment.TotalSeconds,
        temperature = (float)stage.Temperature.Kelvins, temperature_reference = (float)stage.ReferenceTemperature.Kelvins,
        activation_over_gas_constant = stage.ActivationOverGasConstant, agitation = stage.Agitation,
    };

    internal static Parameters Grained(PositionalOperation.PictureGrain grain)
        => Parameters.Of(bind => new Picture_grain {
            scan = grain.Scan.Map(plane => bind(plane)).IfNone(default(metal_table_texture)), stock = grain.Stock.Code(), chroma = grain.Chroma,
            grain = new Film_grain {
                format = new Film_format { pixel = (float)grain.Pixel.Micrometers, stage = film_stage_code.camera }, origin = grain.Origin.Parameters(), seed = grain.Seed.Parameters(), amount = grain.Amount,
            },
        });

    internal static Fin<long> Worn(FilmWear wear)
        => from limit in Fault.Unless(wear.Marks.Count <= (int)Film_damage_limit.populations, ImagingReason.Range, wear.Marks.Count)
           let neighbors = (long)Film_damage_limit.neighbors
           let candidates = neighbors * neighbors * (long)Film_damage_limit.crowd
           select 2L * wear.Marks.Count * (candidates + 1L) + (long)Film_damage_limit.overlap;

    internal static Parameters Damaged(PositionalOperation.PictureDamage damage)
        => Marked(new Picture_damage {
            damage = Damage(damage.Wear, damage.Frame, damage.Extent, damage.Origin, film_stage_code.print, damage.Seed), stock = damage.Stock.Code(),
        }, damage.Wear, film_stage_code.print, damage.Seed);

    private static Film_format Format(FilmFrame frame, PixelExtent extent, film_stage_code stage) => new() { pixel = (float)(frame.Width / extent.Width).Micrometers, stage = stage };

    private static Vector2 Size(FilmFrame frame, PixelExtent extent) => new Vector2(1f, (float)extent.Height / extent.Width) * (float)frame.Width.Micrometers;

    private static Film_damage Damage(FilmWear wear, FilmFrame frame, PixelExtent extent, Point origin, film_stage_code stage, HashSeed seed)
        => wear.Parameters(Format(frame, extent, stage), origin.Parameters(), Size(frame, extent), (float)frame.Pitch.Micrometers, (uint)frame.Index, seed.Use((uint)SeedUse.Wear).Parameters(),
            (uint)wear.Marks.Count);

    private static Parameters Marked<T>(T record, FilmWear wear, film_stage_code stage, HashSeed seed) where T : unmanaged
        => Parameters.Of(record, payload: MemoryMarshal.AsBytes([.. wear.Marks.Map((marks, at) => {
            (film_place_code place, Vector2 position, uint single) = marks.Place switch {
                FilmPlace.Strip => (film_place_code.strip, Vector2.Zero, 0u),
                FilmPlace.Gate => (film_place_code.gate, Vector2.Zero, 0u),
                FilmPlace.Single held => (film_place_code.frame, new Vector2((float)held.Across.Micrometers, (float)held.Along.Micrometers), (uint)held.Frame),
            };
            return (marks with { Density = marks.Density * wear.Amount }).Parameters(place, position, single,
                (seed with { Seed = marks.Seed ^ seed.Seed }).Use((uint)SeedUse.Marks, (uint)(wear.Marks.Count * (int)stage + at)).Parameters());
        })]));

    // --- [PHOTOGRAPHS]

    internal static IO<Unit> Gated(Target target, ImageFilter.FilmGate shown)
        => target.Scope.Dispatch(shown.Gate.Parameters(Format(shown.Frame, shown.Extent, film_stage_code.print), shown.Origin.Parameters(), Size(shown.Frame, shown.Extent),
            new Vector2((float)shown.Gate.Across.Micrometers, (float)shown.Gate.Along.Micrometers), shown.Frame.Index / shown.Frame.Rate * shown.Gate.Rate, (uint)shown.Frame.Index,
            shown.Seed.Use((uint)SeedUse.Gate).Parameters()), target.Destination, [target.Source], workUnits: 16L);

    internal static IO<Unit> Photographed(Target target, ImageFilter.Film film)
        => target.Scope.Image(film.Table).Bind(table => new Roll(target, film, table).Projected());

    private sealed record Roll(Target Target, ImageFilter.Film Film, MPSImage Table) {
        private const float LongestTexel = 60f;

        private film_stage_code Shown => Film.Printed ? film_stage_code.print : film_stage_code.camera;

        internal IO<Unit> Projected()
            => (from stops in IO.pure(Film.Frame.Flicker * Film.Seed.Use((uint)SeedUse.Flicker, (uint)Film.Frame.Index).Swing)
                from light in Plane(stops > 0f ? MPSImageFeatureChannelFormat.Float32 : MPSImageFeatureChannelFormat.Float16)
                from exposed in Exposed(stops, light)
                from projected in (Stage(film_stage_code.camera, Film.Frame.CameraGrain, Film.Frame.CameraWear)
                        + (Film.Printed
                            ? Seq<Func<MPSImage, MPSImage, IO<Unit>>>((dyes, paper) => Run(Parameters.NoArguments.Called("film_printing"), paper, dyes))
                                + Stage(film_stage_code.print, Film.Frame.PrintGrain, Film.Frame.PrintWear)
                            : [])
                        + Seq<Func<MPSImage, MPSImage, IO<Unit>>>((dyes, screen) => Run(Formatted("film_projection", Shown), screen, dyes)))
                    .FoldM(light, (held, step) => Target.Scope.Chain(Target.Extent, held, (prior, next) => step(prior, next), MPSImageFeatureChannelFormat.Float16))
                from focus in Plane()
                from focused in Spread(projected, focus, film_spread_code.lens, Shown)
                from covered in Target.Scope.Dispatch("film_coverage", Target.Destination, [focus, Target.Source])
                select covered).Bracket();

        private IO<Unit> Exposed(float stops, MPSImage output) {
            Parameters exposure = Parameters.Of(new Film_exposure { flicker = stops });
            return Film.Exposure switch {
                FilmExposureSource.Scene => Run(exposure.Called("film_exposure"), output, Target.Source),
                FilmExposureSource.IntegratedLayers => Run(exposure.Called("film_layer_exposure"), output, Target.Source),
                FilmExposureSource.SceneWithLeak leak => Target.Read(leak.IntegratedLayerLeak)
                    .Bind(image => Run(exposure.Called("film_exposure_with_leak"), output, Target.Source, image)),
            };
        }

        // --- [STAGES]

        private Seq<Func<MPSImage, MPSImage, IO<Unit>>> Stage(film_stage_code stage, Vector3 grain, Option<FilmWear> wear)
            => Seq<Func<MPSImage, MPSImage, IO<Unit>>>((light, dyes) => Developed(light, dyes, stage))
                + (grain == Vector3.Zero ? [] : Seq<Func<MPSImage, MPSImage, IO<Unit>>>((dyes, grained) => Grained(dyes, grained, grain, stage)))
                + wear.ToSeq().Map<Func<MPSImage, MPSImage, IO<Unit>>>(held => (dyes, worn) => IO.lift(Worn(held)).Bind(units => Run(
                    Marked(Damage(held, Film.Frame, Film.Extent, Film.Origin, stage, Film.Seed), held, stage, Film.Seed).Called(PixelKernel.DefaultEntry<Film_damage>(), units), worn, dyes)));

        private IO<Unit> Developed(MPSImage light, MPSImage dyes, film_stage_code stage)
            => (from soft in Plane(light.FeatureChannelFormat)
                from softened in Spread(light, soft, film_spread_code.light, stage)
                from halo in Halo(light, stage)
                from inhibitor in Plane()
                from inhibited in (from formed in Plane()
                                   from released in Run(Formatted("film_inhibition", stage), formed, soft)
                                   from spread in Spread(formed, inhibitor, film_spread_code.inhibitor, stage)
                                   select spread).Bracket()
                from developed in Run(Formatted("film_dyes", stage), dyes, soft, halo, inhibitor)
                select developed).Bracket();

        private IO<Unit> Grained(MPSImage dyes, MPSImage grained, Vector3 amount, film_stage_code stage)
            => (from crystals in Seq(0, 1, 2).MapM(_ => Plane())
                from drawn in Run(KernelPrograms.Kernel(new Film_grain {
                    format = Format(Film.Frame, Film.Extent, stage), origin = Film.Origin.Parameters(), amount = amount,
                    seed = Film.Seed.Use((uint)SeedUse.Grain, 2u * (uint)Film.Frame.Index + (uint)stage).Parameters(),
                }, 16L), crystals, dyes)
                from clouds in Seq(0, 1, 2).MapM(_ => Plane())
                from spread in Run(Formatted("film_clouds", stage, 9L), clouds, [.. crystals])
                from joined in Run(Formatted("film_image", stage, 9L), grained, [dyes, .. clouds])
                select joined).Bracket();

        // --- [LIGHT]

        private IO<Unit> Spread(MPSImage light, MPSImage output, film_spread_code cause, film_stage_code stage) {
            Film_spread across = new() { format = Format(Film.Frame, Film.Extent, stage), cause = cause };
            return (from middle in Plane(light.FeatureChannelFormat)
                    from first in Run(across, middle, light)
                    from second in Run(across with { vertical = 1u }, output, middle)
                    select second).Bracket();
        }

        private IO<MPSImage> Halo(MPSImage light, film_stage_code stage) {
            Film_format format = Format(Film.Frame, Film.Extent, stage);
            int halvings = int.Max((int)float.Floor(float.Log2(LongestTexel / format.pixel)), 0);
            return from pyramid in Resampling.Pyramid(Target.Extent, light, int.Min(halvings, int.Log2(Target.Extent.Width)), int.Min(halvings, int.Log2(Target.Extent.Height)), (image, size, _) =>
                       from coarse in Target.Scope.Scratch(size, format: light.FeatureChannelFormat)
                       from halved in Target.Scope.Dispatch("film_reduction", coarse, [image], 4L)
                       select (MPSImage)coarse)
                   let smallest = pyramid[^1]
                   from halo in Target.Scope.Scratch(smallest.Extent, format: light.FeatureChannelFormat)
                   from spread in Run(Parameters.Of(format with { pixel = format.pixel * Target.Extent.Width / smallest.Extent.Width }).Called("film_halation", 128L), halo, smallest.Image)
                   select (MPSImage)halo;
        }

        // --- [DISPATCHES]

        private IO<MPSTemporaryImage> Plane(MPSImageFeatureChannelFormat format = MPSImageFeatureChannelFormat.Float16) => Target.Scope.Scratch(Target.Extent, format: format);

        private KernelDispatch Formatted(string entry, film_stage_code stage, long taps = 1L) => Parameters.Of(Format(Film.Frame, Film.Extent, stage)).Called(entry, taps);

        private IO<Unit> Run<T>(T record, MPSImage output, MPSImage input) where T : unmanaged => Run(KernelPrograms.Kernel(record), output, input);

        private IO<Unit> Run(KernelDispatch dispatch, MPSImage output, params Seq<MPSImage> inputs) => Target.Scope.Dispatch(dispatch, output, inputs.Add(Table));

        private IO<Unit> Run(KernelDispatch dispatch, Seq<MPSTemporaryImage> output, params Seq<MPSImage> inputs)
            => Target.Scope.Dispatch(dispatch, output[0], inputs.Add(Table), additionalDestinations: output.Tail.Map<MPSImage>(static image => image));
    }
}
