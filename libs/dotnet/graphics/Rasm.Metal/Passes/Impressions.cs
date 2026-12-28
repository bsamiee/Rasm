using System.Drawing;
using System.Runtime.InteropServices;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Print;
using Rasm.Imaging.Procedural;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;
using Rasm.Traversals;
using static Rasm.Metal.Pipelines.KernelPrograms;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Impressions {
    private const MPSImageFeatureChannelFormat Coverage = MPSImageFeatureChannelFormat.Float16;

    private sealed record Impression(
        Printing.Sheet Sheet, Parameters Process, ReadOnlyMemory<float> Paper, PixelPass Inks, PixelPass Table, Option<PixelPass> Thresholds,
        Option<PixelPass> Lamp, PixelExtent Extent, bool Material);

    internal static Fin<Work> Encode(Printing field, PixelExtent extent)
        => field switch {
            Printing.InkFilms films => new Work.Kernel(Parameters.Of(films.Process).Called("ink_films", 4L * (long)Separation_table.rounds)),
            Printing.ScreenTile tile => Work.Draw((tile, extent), new TensorImage(extent), Ordered),
            Printing.ScreenTiles screens => Work.Draw(screens.Tiles, new TensorImage(extent), static (scope, tiles, destination) =>
                tiles.MapM(scope.Image).Bind(images => scope.Copy(destination, images.Map(static (image, plate) =>
                    (image, new Rectangle(0, 0, (int)image.Width, (int)image.Height), new Point(0, plate * (int)image.Height))))).Bracket()),
            Printing.SeparationTable table => Inks(table.Process).Map(inks => Work.Draw(
                (Process: Parameters.Of(table.Process), Inks: inks, Plates: (long)table.Process.count), new TensorImage(extent, Channels(table.Process)), Separated)),
            Printing.SheetRelief relief => Work.Draw((Process: Parameters.Of(relief.Process), Paper: Words(relief.Paper), Folds: Folds(relief.Paper)), new TensorImage(extent),
                static (scope, state, destination) => scope.DispatchSlots(state.Process.Called("sheet_relief", 16L + state.Folds), destination, [Option<MPSImage>.None], state.Paper)),
            Printing.LampTable lamp => new Work.Kernel(Parameters.Of(lamp.Illumination).Called("print_lamp_table", 256L)),
            Printing.Sheet sheet => Sheet(sheet, extent, material: false),
            Printing.SheetMaterial material => Sheet(material.Print, extent, material: true),
            Printing.Engraving engraving => Dispatch(engraving.Parameters(engraving.Relief.Map(static map => map.Kind.Map(height: 1u, normal: 2u)).IfNone(0u)),
                [engraving.Picture, engraving.Palette, engraving.Relief.Map(static map => map.Picture).IfNone(Clear)]),
        };

    internal static Fin<KernelDispatch> Encode(Screening screening)
        => from solved in Solved(screening.Process)
           from thresholds in Screens(screening.Process, screening.Rounds, None)
           let films = Channels(screening.Process) is 4
               ? Seq<PixelPass>(solved.Table)
               : toSeq(Range(0, Channels(screening.Process) / 4)).Map(PixelPass (slice) => new PixelPass.Generated(solved.Table.Extent, new ProceduralField.Slice(solved.Table, slice)))
           select Parameters.Of(bind => new Imaging.Media.Halftone {
               first = bind(films[0]), second = films.At(1).Map(plane => bind(plane)).IfNone(default(metal_table_texture)), inks = bind(solved.Inks), thresholds = bind(thresholds),
               corner = screening.Corner, process = screening.Process,
           }).Called(PixelKernel.DefaultEntry<Imaging.Media.Halftone>(), 1L + screening.Process.count * 8L);

    private static Fin<Work> Sheet(Printing.Sheet sheet, PixelExtent extent, bool material)
        => from solved in Solved(sheet.Process)
           from thresholds in sheet.Raster.IsSome ? Option<PixelPass>.None : Screens(sheet.Process, sheet.Rounds, sheet.ScreenPicture).Map(Some)
           from lamp in Lamp(sheet, material)
           select Work.Draw(new Impression(sheet, Parameters.Of(sheet.Process), Words(sheet.Paper), solved.Inks, solved.Table, thresholds, lamp, extent, material),
               new TensorImage(extent, material ? 12 : 4), Printed);

    private static Fin<Option<PixelPass>> Lamp(Printing.Sheet sheet, bool material)
        => (material ? None : sheet.Illumination).Traverse(illumination =>
            PixelExtent.Validated((int)MediaTypes.print_lamp_table_width, (int)MediaTypes.print_lamp_table_height)
                .Map<PixelPass>(size => new PixelPass.Generated(size, new Printing.LampTable(illumination)))).As();

    // --- [PLATES]

    private static int Channels(Print_process process) => 4 * (((int)process.count + 3) / 4);

    private static Fin<PixelPass> Inks(Print_process process)
        => PixelExtent.Validated((int)Ink_table.width, (int)process.count).Map(PixelPass (size) => new PixelPass.Generated(size, new Printing.InkFilms(process)));

    private static Fin<(PixelPass Inks, PixelPass.Generated Table)> Solved(Print_process process) {
        Print_process run = process with { texel_size = 0f, seed = 0u };
        return from inks in Inks(run with { seed = process.seed })
               from size in PixelExtent.Validated((int)Separation_table.side * (int)Separation_table.side, (int)Separation_table.side)
               select (inks, new PixelPass.Generated(size, new Printing.SeparationTable(run)));
    }

    private static IO<Unit> Separated(CommandScope scope, (Parameters Process, PixelPass Inks, long Plates) state, MPSImage destination)
        => (from inks in scope.Image(state.Inks)
            from tables in Fourier.Slices(scope, destination)
            from solved in scope.DispatchSlots(
                state.Process.Called(PixelKernel.DefaultEntry<Separation_table>(), (long)Separation_table.rounds * (1L + state.Plates) * state.Plates), tables[0], [tables.At(1), Some(inks)])
            select solved).Bracket();

    // --- [SCREENS]

    private static Fin<PixelPass> Screens(Print_process process, int rounds, Option<PixelPass> picture)
        => from tile in PixelExtent.Validated((int)Screen_tile.side, (int)Screen_tile.side)
           from stack in PixelExtent.Validated(tile.Width, tile.Height * (int)process.count)
           let tiles = toSeq(((ReadOnlySpan<Print_plate>)process.plates)[..(int)process.count].ToArray())
               .Map(PixelPass (plate) => new PixelPass.Generated(tile, new Printing.ScreenTile(plate.screen, rounds, picture)))
           select (PixelPass)new PixelPass.Generated(stack, new Printing.ScreenTiles(tiles));

    private static IO<Unit> Ordered(CommandScope scope, (Printing.ScreenTile Tile, PixelExtent Extent) state, MPSImage destination) {
        Parameters screen = Parameters.Of(state.Tile.Screen);
        long side = state.Extent.Width;
        return (state.Tile.Screen.grain.dot > 0f
                ? Spread(None).Bind(first => toSeq(Range(1, state.Tile.Rounds - 1)).FoldM(first, (order, _) => Ranked(order).Bind(ranked => Spread(Some(ranked)))))
                : state.Tile.Picture.Traverse(scope.Image).As().Bind(picture => Drawn(screen.Called("screen_order", 50L), [picture])))
            .Bind(order => Placed(order, destination)).Bracket();

        IO<MPSImage> Drawn(KernelDispatch dispatch, Seq<Option<MPSImage>> read)
            => from image in scope.Scratch(state.Extent)
               from drawn in scope.DispatchSlots(dispatch, image, read)
               select (MPSImage)image;

        IO<MPSImage> Spread(Option<MPSImage> thresholds)
            => Drawn(screen.Called("grain_rows", 2L * side), [thresholds]).Bind(rows => Drawn(screen.Called("grain_order", 2L * side), [Some(rows)]));

        IO<Unit> Placed(MPSImage order, MPSImage output)
            => Drawn(Parameters.NoArguments.Called("order_rows", side), [Some(order)])
                .Bind(sorted => scope.Dispatch(Parameters.NoArguments.Called("screen_thresholds", 9L * side), output, [order, sorted]));

        IO<MPSImage> Ranked(MPSImage order)
            => from ranked in scope.Scratch(state.Extent)
               from placed in Placed(order, ranked)
               select (MPSImage)ranked;
    }

    private static IO<Unit> Struck(CommandScope scope, Impression state, Rasterizing raster, Seq<MPSImage> tones, Seq<MPSImage> plates) {
        float texel = state.Sheet.Process.texel_size;
        return (from size in IO.lift(PixelExtent.Validated(Dots(state.Extent.Width, raster.Marks.resolution.X), Dots(state.Extent.Height, raster.Marks.resolution.Y)))
                from raised in scope.Scratch(size, 4 * tones.Count, Coverage)
                from dots in Fourier.Slices(scope, raised)
                from struck in dots.Map((layer, index) => (Dots: layer, Tones: tones[index], Plate: plates[index], Index: (uint)index)).MapM(Marked)
                select unit).Bracket();

        int Dots(int pixels, float perInch) => int.CreateSaturating(double.Ceiling(UnitsNet.Length.FromMeters((double)pixels * texel).Inches.ToDouble() * perInch));

        IO<Unit> Marked((MPSImage Dots, MPSImage Tones, MPSImage Plate, uint Index) half)
            => scope.Dispatch(
                   Parameters.Of(raster.Diffusion with { seed = unchecked(raster.Diffusion.seed + half.Index) })
                       .Called(PixelKernel.DefaultEntry<Plate_diffusion>(), (long)Diffusion_tile.span * (long)Diffusion_tile.rows) with {
                       Collective = Some(new ThreadgroupShape(new MTLSize((nint)Diffusion_tile.rows, 1, 1))),
                       Block = ((int)Diffusion_tile.width, (int)Diffusion_tile.height),
                   }, half.Dots, [half.Tones])
                   .Bind(_ => scope.Dispatch(Parameters.Of(raster.Marks with { texel_size = texel }).Called("raster_marks", 25L), half.Plate, [half.Dots]));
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
                from bends in sheet.Bends.Traverse(scope.Image).As()
                from exposed in sheet.Raster.Match(
                    Some: raster => Struck(scope, state, raster, tones, plates),
                    None: () => state.Thresholds.Traverse(scope.Image).As().Bind(thresholds => scope.DispatchSlots(
                        state.Process.Called("plate_screens", 9L + 33L * count), plates[0], [plates.At(1), Some(tones[0]), tones.At(1), thresholds, Some(inks), bends])))
                from spent in IO.lift(separations.Free)
                from impressions in scope.Scratch(extent, channels, Coverage)
                from films in Fourier.Slices(scope, impressions)
                from inked in scope.DispatchSlots(state.Process.Called("ink_impressions", 10L * count), films[0], [films.At(1), Some(plates[0]), plates.At(1), relief, Some(inks)])
                from released in IO.lift(exposures.Free)
                from lamp in state.Lamp.Traverse(scope.Image).As()
                from finished in state.Material ? Material(films, inks, relief) : sheet.Scan.Match(
                    Some: scan => from page in scope.Scratch(extent)
                                  from lit in Lit(films, inks, relief, lamp, page)
                                  from scanned in scope.Dispatch(Parameters.Of(scan).Called(PixelKernel.DefaultEntry<Scanned_sheet>(), 64L), destination, [page])
                                  select scanned,
                    None: () => Lit(films, inks, relief, lamp, destination))
                select finished).Bracket();

        IO<Unit> Lit(Seq<MPSImage> films, MPSImage inks, Option<MPSImage> relief, Option<MPSImage> lamp, MPSImage output)
            => scope.DispatchSlots(state.Process.Called(lamp.IsSome ? "printed_sheet_illuminated" : "printed_sheet", 32L + Folds(sheet.Paper)), output,
                Seq(Some(films[0]), films.At(1), Some(inks), relief) + lamp.Map(Some).ToSeq(), state.Paper);

        IO<Unit> Material(Seq<MPSImage> films, MPSImage inks, Option<MPSImage> relief)
            => Fourier.Slices(scope, destination).Bind(planes =>
                scope.DispatchSlots(state.Process.Called("printed_sheet_material", 32L + Folds(sheet.Paper)), planes[0],
                    [Some(planes[1]), Some(planes[2]), Some(films[0]), films.At(1), Some(inks), relief], state.Paper));
    }
}
