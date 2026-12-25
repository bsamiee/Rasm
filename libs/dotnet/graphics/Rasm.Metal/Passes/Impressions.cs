using System.Runtime.InteropServices;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;
using Rasm.Traversals;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Impressions {
    private const MPSImageFeatureChannelFormat Coverage = MPSImageFeatureChannelFormat.Float16;

    private sealed record Impression(
        Printing.Sheet Sheet, Parameters Process, ReadOnlyMemory<float> Paper, PixelPass Inks, PixelPass Table, Option<PixelPass> Tile, PixelExtent Extent);

    internal static Fin<Work> Encode(Printing field, PixelExtent extent)
        => field switch {
            Printing.InkFilms films => new Work.Kernel(Parameters.Of(films.Process).Called("ink_films", 4L * (long)Separation_table.rounds)),
            Printing.ScreenTile tile => Work.Draw((tile, extent), new TensorImage(extent), Ordered),
            Printing.SeparationTable table => Inks(table.Process).Map(inks => Work.Draw(
                (Process: Parameters.Of(table.Process), Inks: inks, Plates: (long)table.Process.count), new TensorImage(extent, Channels(table.Process)), Separated)),
            Printing.SheetRelief relief => Work.Draw((Process: Parameters.Of(relief.Process), Paper: Words(relief.Paper), Folds: Folds(relief.Paper)), new TensorImage(extent),
                static (scope, state, destination) => scope.DispatchSlots(state.Process.Called("sheet_relief", 16L + state.Folds), destination, [Option<MPSImage>.None], state.Paper)),
            Printing.Sheet sheet => Impressed(sheet, extent),
        };

    private static Fin<Work> Impressed(Printing.Sheet sheet, PixelExtent extent) {
        Print_process run = sheet.Process with { texel_size = 0f, seed = 0u };
        return from inks in Inks(run with { seed = sheet.Process.seed })
               from size in PixelExtent.Validated((int)Separation_table.side * (int)Separation_table.side, (int)Separation_table.side)
               from tile in sheet.Screen switch {
                   Screening.Spots spots => Tile(sheet, spots.Side),
                   Screening.Grain grain => Tile(sheet, grain.Side),
                   Screening.Raster => Option<PixelPass>.None,
               }
               select Work.Draw(
                   new Impression(sheet, Parameters.Of(sheet.Process), Words(sheet.Paper), inks, new PixelPass.Generated(size, new Printing.SeparationTable(run)), tile, extent),
                   new TensorImage(extent), Printed);
    }

    // --- [PLATES]

    private static int Channels(Print_process process) => 4 * (((int)process.count + 3) / 4);

    private static Fin<PixelPass> Inks(Print_process process)
        => PixelExtent.Validated((int)Ink_table.width, (int)process.count).Map(PixelPass (size) => new PixelPass.Generated(size, new Printing.InkFilms(process)));

    private static IO<Unit> Separated(CommandScope scope, (Parameters Process, PixelPass Inks, long Plates) state, MPSImage destination)
        => (from inks in scope.Image(state.Inks)
            from tables in Fourier.Slices(scope, destination)
            from solved in scope.DispatchSlots(
                state.Process.Called("separation_table", (long)Separation_table.rounds * (1L + state.Plates) * state.Plates), tables[0], [tables.At(1), Some(inks)])
            select solved).Bracket();

    // --- [SCREENS]

    private static Fin<Option<PixelPass>> Tile(Printing.Sheet sheet, int side)
        => from held in Fault.Unless(side is >= 8 and <= (int)Screen_tile.side, ImagingReason.Range, side)
           from size in PixelExtent.Validated(side, side)
           select Some<PixelPass>(new PixelPass.Generated(size, new Printing.ScreenTile(sheet.Screen, sheet.ScreenPicture)));

    private static IO<Unit> Ordered(CommandScope scope, (Printing.ScreenTile Tile, PixelExtent Extent) state, MPSImage destination) {
        KernelDispatch ranks = Parameters.NoArguments.Called("screen_thresholds", (long)state.Extent.Width * state.Extent.Height);
        return (from order in state.Tile.Screen switch {
                    Screening.Spots spots => from picture in state.Tile.Picture.Traverse(scope.Image).As()
                                             from drawn in Order(Parameters.Of(spots.Spot).Called("screen_order"), picture)
                                             select drawn,
                    Screening.Grain { Rounds: >= 1 } grain => from first in Spread(grain, None)
                                                              from settled in toSeq(Range(1, grain.Rounds - 1)).FoldM(first, (held, _) => Ranked(held).Bind(ranked => Spread(grain, Some(ranked))))
                                                              select settled,
                    Screening.Grain or Screening.Raster => IO.fail<MPSImage>(Fault.Of(ImagingReason.Range, state.Tile.Screen)),
                }
                from placed in scope.Dispatch(ranks, destination, [order])
                select placed).Bracket();

        IO<MPSImage> Order(KernelDispatch dispatch, Option<MPSImage> read)
            => from order in scope.Scratch(state.Extent)
               from drawn in scope.DispatchSlots(dispatch, order, [read])
               select (MPSImage)order;

        IO<MPSImage> Spread(Screening.Grain grain, Option<MPSImage> thresholds)
            => Order(Parameters.Of(grain.Grains).Called("grain_order", (long)state.Extent.Width * state.Extent.Height), thresholds);

        IO<MPSImage> Ranked(MPSImage order)
            => from ranked in scope.Scratch(state.Extent)
               from placed in scope.Dispatch(ranks, ranked, [order])
               select (MPSImage)ranked;
    }

    private static IO<Unit> Struck(CommandScope scope, Impression state, Screening.Raster raster, Seq<MPSImage> tones, Seq<MPSImage> plates) {
        float texel = state.Sheet.Process.texel_size;
        return (from size in IO.lift(PixelExtent.Validated(Dots(state.Extent.Width, raster.Marks.resolution.X), Dots(state.Extent.Height, raster.Marks.resolution.Y)))
                from raised in scope.Scratch(size, 4 * tones.Count, Coverage)
                from dots in Fourier.Slices(scope, raised)
                from struck in dots.Map((layer, index) => (Dots: layer, Tones: tones[index], Plate: plates[index], Index: (uint)index)).MapM(Marked)
                select unit).Bracket();

        int Dots(int pixels, float perInch) => int.CreateSaturating(double.Ceiling(UnitsNet.Length.FromMeters((double)pixels * texel).Inches.ToDouble() * perInch));

        IO<Unit> Marked((MPSImage Dots, MPSImage Tones, MPSImage Plate, uint Index) half)
            => from diffused in scope.Dispatch(
                   Parameters.Of(raster.Diffusion with { seed = unchecked(raster.Diffusion.seed + half.Index) })
                       .Called("plate_diffusion", (long)Diffusion_tile.span * ((long)Diffusion_tile.side + (long)Diffusion_tile.apron)) with {
                       Block = ((int)Diffusion_tile.side, (int)Diffusion_tile.side),
                   }, half.Dots, [half.Tones])
               from marked in scope.Dispatch(Parameters.Of(raster.Marks with { texel_size = texel }).Called("raster_marks", 25L), half.Plate, [half.Dots])
               select marked;
    }

    // --- [SHEETS]

    private static ReadOnlyMemory<float> Words(Paper_sheet paper) => MemoryMarshal.Cast<Paper_sheet, float>(new ReadOnlySpan<Paper_sheet>(in paper)).ToArray();

    private static long Folds(Paper_sheet paper) => (long)paper.fold_count + paper.crumple.creases;

    private static IO<Unit> Printed(CommandScope scope, Impression state, MPSImage destination) {
        (Printing.Sheet sheet, PixelExtent extent, long count) = (state.Sheet, state.Extent, state.Sheet.Process.count);
        int channels = Channels(sheet.Process);
        return (from picture in scope.Image(sheet.Picture)
                from relief in sheet.Relief.Traverse(scope.Image).As()
                from inks in scope.Image(state.Inks)
                from solved in scope.Image(state.Table)
                from tables in Fourier.Slices(scope, solved)
                from original in sheet.Copies.FoldM(picture, (held, copier) =>
                    from copy in scope.Scratch(extent, format: Coverage)
                    from copied in scope.Dispatch(Parameters.Of(copier).Called("photocopied", 90L), copy, [held])
                    select (MPSImage)copy)
                from separations in scope.Scratch(extent, channels, Coverage)
                from tones in Fourier.Slices(scope, separations)
                from separated in scope.DispatchSlots(Parameters.NoArguments.Called("plate_separations", 8L), tones[0], [tones.At(1), Some(original), Some(tables[0]), tables.At(1)])
                from exposures in scope.Scratch(extent, channels, Coverage)
                from plates in Fourier.Slices(scope, exposures)
                from exposed in sheet.Screen switch {
                    Screening.Raster raster => Struck(scope, state, raster, tones, plates),
                    Screening.Spots or Screening.Grain => from tile in state.Tile.Traverse(scope.Image).As()
                                                          from screened in scope.DispatchSlots(
                                                              state.Process.Called("plate_screens", 9L + 33L * count), plates[0], [plates.At(1), Some(tones[0]), tones.At(1), tile, Some(inks)])
                                                          select screened,
                }
                from spent in IO.lift(separations.Free)
                from impressions in scope.Scratch(extent, channels, Coverage)
                from films in Fourier.Slices(scope, impressions)
                from inked in scope.DispatchSlots(state.Process.Called("ink_impressions", 10L * count), films[0], [films.At(1), Some(plates[0]), plates.At(1), relief, Some(inks)])
                from released in IO.lift(exposures.Free)
                from finished in sheet.Scan.Match(
                    Some: scan => from page in scope.Scratch(extent)
                                  from lit in Lit(films, inks, relief, page)
                                  from scanned in scope.Dispatch(Parameters.Of(scan).Called("scanned_sheet", 64L), destination, [page])
                                  select scanned,
                    None: () => Lit(films, inks, relief, destination))
                select finished).Bracket();

        IO<Unit> Lit(Seq<MPSImage> films, MPSImage inks, Option<MPSImage> relief, MPSImage output)
            => scope.DispatchSlots(state.Process.Called("printed_sheet", 32L + Folds(sheet.Paper)), output, [Some(films[0]), films.At(1), Some(inks), relief], state.Paper);
    }
}
