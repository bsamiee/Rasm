using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Tone;
using Rasm.Metal.Pipelines;
using Rasm.Traversals;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Films {
    private const int MostMarks = 12;
    private const long MarksPerCell = 128L;

    // --- [RECORDS]

    internal static Work Table(ProceduralField.FilmTable table)
        => KernelPrograms.Dispatch(table.Process.Parameters(table.Working.Parameters()), [], taps: 1L << 14);

    internal static Parameters Grained(PositionalOperation.PictureGrain grain)
        => Parameters.Of(bind => new Picture_grain {
            scan = grain.Scan.Map(plane => bind(plane)).IfNone(default(metal_table_texture)), stock = grain.Stock.Code(), chroma = grain.Chroma,
            grain = new Film_grain {
                format = new Film_format { pixel = (float)grain.Pixel.Micrometers, stage = film_stage_code.camera }, origin = grain.Origin.Parameters(), seed = grain.Seed.Parameters(), amount = grain.Amount,
            },
        });

    internal static Fin<long> Worn(FilmWear wear)
        => Fault.Unless(wear.Marks.Count <= MostMarks, ImagingReason.Range, wear.Marks.Count)
            .Map(_ => long.Max(1L, 2L * 3L * 3L * MarksPerCell * wear.Marks.Count));

    internal static Parameters Damaged(PositionalOperation.PictureDamage damage)
        => Marked(new Picture_damage {
            damage = Damage(damage.Wear, damage.Frame, damage.Extent, damage.Origin, film_stage_code.print), stock = damage.Stock.Code(),
        }, damage.Wear, damage.Frame, film_stage_code.print);

    private static Film_format Format(FilmFrame frame, PixelExtent extent, film_stage_code stage) => new() { pixel = (float)(frame.Width / extent.Width).Micrometers, stage = stage };

    private static Vector2 Size(FilmFrame frame, PixelExtent extent) => new Vector2(1f, (float)extent.Height / extent.Width) * (float)frame.Width.Micrometers;

    private static Film_damage Damage(FilmWear wear, FilmFrame frame, PixelExtent extent, Point origin, film_stage_code stage)
        => wear.Parameters(Format(frame, extent, stage), origin.Parameters(), Size(frame, extent), (float)frame.Pitch.Micrometers, (uint)frame.Index, HashSeed.Of<FilmWear>(frame.Seed).Parameters(),
            (uint)wear.Marks.Count);

    private static Parameters Marked<T>(T record, FilmWear wear, FilmFrame frame, film_stage_code stage) where T : unmanaged
        => Parameters.Of(record, payload: MemoryMarshal.AsBytes<Film_marks>([.. wear.Marks.Map((marks, at) => {
            (film_place_code place, Vector2 position, uint single) = marks.Place switch {
                FilmPlace.Strip => (film_place_code.strip, Vector2.Zero, 0u),
                FilmPlace.Gate => (film_place_code.gate, Vector2.Zero, 0u),
                FilmPlace.Single held => (film_place_code.frame, new Vector2((float)held.Across.Micrometers, (float)held.Along.Micrometers), (uint)held.Frame),
            };
            return (marks with { Density = marks.Density * wear.Amount }).Parameters(place, position, single,
                HashSeed.Of<FilmMarks>(marks.Seed ^ frame.Seed, (uint)(wear.Marks.Count * (int)stage + at)).Parameters());
        })]));

    // --- [PHOTOGRAPHS]

    internal static IO<Unit> Gated(Target target, ImageFilter.FilmGate shown)
        => target.Scope.Dispatch(shown.Gate.Parameters(Format(shown.Frame, shown.Extent, film_stage_code.print), shown.Origin.Parameters(), Size(shown.Frame, shown.Extent),
            new Vector2((float)shown.Gate.Across.Micrometers, (float)shown.Gate.Along.Micrometers), shown.Frame.Index / shown.Frame.Rate * shown.Gate.Rate, (uint)shown.Frame.Index,
            HashSeed.Of<FilmGate>(shown.Frame.Seed).Parameters()), target.Destination, [target.Source], workUnits: 16L);

    internal static IO<Unit> Photographed(Target target, ImageFilter.Film film)
        => target.Scope.Image(film.Table).Bind(table => new Roll(target, film, table).Projected());

    private sealed record Roll(Target Target, ImageFilter.Film Film, MPSImage Table) {
        private const float LongestTexel = 60f;

        private film_stage_code Shown => Film.Printed ? film_stage_code.print : film_stage_code.camera;

        internal IO<Unit> Projected()
            => (from stops in IO.pure(Film.Frame.Flicker * HashSeed.Of<FilmFrame>(Film.Frame.Seed, (uint)Film.Frame.Index).Swing)
                from light in Plane(stops > 0f ? MPSImageFeatureChannelFormat.Float32 : MPSImageFeatureChannelFormat.Float16)
                from exposed in Run(new Film_exposure { flicker = stops }, light, Target.Source)
                from projected in (Stage(film_stage_code.camera, Film.Frame.CameraGrain, Film.Frame.CameraWear)
                        + (Film.Printed
                            ? Seq<Func<MPSImage, MPSImage, IO<Unit>>>((dyes, paper) => Run(Parameters.NoArguments.Called("film_printing"), paper, dyes))
                                + Stage(film_stage_code.print, Film.Frame.PrintGrain, Film.Frame.PrintWear)
                            : [])
                        + Seq<Func<MPSImage, MPSImage, IO<Unit>>>((dyes, screen) => Run(Formatted("film_projection", Shown), screen, dyes)))
                    .FoldM(light, (held, step) => Target.Scope.Chain(Target.Extent, held, (prior, next) => step(prior, next), MPSImageFeatureChannelFormat.Float16))
                from focused in Spread(projected, Target.Destination, film_spread_code.lens, Shown)
                select focused).Bracket();

        // --- [STAGES]

        private Seq<Func<MPSImage, MPSImage, IO<Unit>>> Stage(film_stage_code stage, Vector3 grain, Option<FilmWear> wear)
            => Seq<Func<MPSImage, MPSImage, IO<Unit>>>((light, dyes) => Developed(light, dyes, stage))
                + (grain == Vector3.Zero ? [] : Seq<Func<MPSImage, MPSImage, IO<Unit>>>((dyes, grained) => Grained(dyes, grained, grain, stage)))
                + wear.ToSeq().Map<Func<MPSImage, MPSImage, IO<Unit>>>(held => (dyes, worn) => IO.lift(Worn(held)).Bind(units => Run(
                    Marked(Damage(held, Film.Frame, Film.Extent, Film.Origin, stage), held, Film.Frame, stage).Called(PixelKernel.DefaultEntry<Film_damage>(), units), worn, dyes)));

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
                    seed = HashSeed.Of<FilmFrame>(Film.Frame.Seed, 2u * (uint)Film.Frame.Index + (uint)stage).Parameters(),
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
