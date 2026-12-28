using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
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
        PrintedSheet Sheet, PrintStage Wanted, Parameters Process, ReadOnlyMemory<float> Paper, Picture Inks, Picture Table,
        Option<Picture> Thresholds, Option<Picture> Lamp);

    internal static Fin<Work> Encode(Printing field, PixelExtent extent)
        => field switch {
            Printing.InkFilms films => new Work.Kernel(Parameters.Of(films.Process).Called("ink_films", 4L * (long)Separation_table.rounds)),
            Printing.ScreenTile tile => Work.Draw((tile, extent), new TensorImage(extent), Ordered),
            Printing.ScreenTiles screens => Work.Draw(screens.Tiles, new TensorImage(extent), static (scope, tiles, destination) =>
                tiles.MapM(scope.Image).Bind(images => scope.Copy(destination, images.Map(static (image, plate) =>
                    (image, new Rectangle(0, 0, (int)image.Width, (int)image.Height), new Point(0, plate * (int)image.Height))))).Bracket()),
            Printing.SeparationTable table => Inks(table.Process).Map(inks => Work.Draw(
                (Process: Parameters.Of(table.Process), Inks: inks, Plates: (long)table.Process.count), new TensorImage(extent, Channels((int)table.Process.count)), Separated)),
            Printing.LampTable lamp => new Work.Kernel(Parameters.Of(lamp.Illumination).Called("print_lamp_table", 256L)),
            Printing.Dots dots => new Work.Kernel(Parameters.NoArguments.Called("plate_bitmap"), [dots.Plates]),
            Printing.SheetRelief { Sheet: var sheet } => Work.Draw(
                (Process: Parameters.Of(Record(sheet.Process, sheet.TexelSize, sheet.Center)), Paper: Words(sheet.Paper), Folds: Folds(sheet.Paper)), new TensorImage(extent),
                static (scope, state, destination) => scope.DispatchSlots(state.Process.Called("sheet_relief", 16L + state.Folds), destination, [Option<MPSImage>.None], state.Paper)),
            Printing.Stage stage => Staged(stage.Sheet, stage.Wanted, extent),
            Printing.Engraving engraving => Dispatch(engraving.Parameters(engraving.Relief.Map(static map => map.Kind.Map(height: 1u, normal: 2u)).IfNone(0u)),
                [engraving.Picture, engraving.Palette, engraving.Relief.Map(static map => map.Picture).IfNone(Clear)]),
        };

    internal static Fin<KernelDispatch> Encode(Screening screening) {
        Print_process process = Record(screening.Process, screening.TexelSize);
        int slices = Channels(screening.Process.Plates.Count) / 4;
        return from solved in Solved(process)
               from thresholds in Screens(screening.Process, screening.Rounds, None)
               let films = slices is 1
                   ? Seq<Picture>(solved.Table)
                   : toSeq(Range(0, slices)).Map(Picture (slice) => new Picture.Generated(solved.Table.Extent, new ProceduralField.Slice(solved.Table, slice)))
               select Parameters.Of(bind => new Imaging.Media.Halftone {
                   first = bind(films[0]), second = films.At(1).Map(plane => bind(plane)).IfNone(default(metal_table_texture)), inks = bind(solved.Inks), thresholds = bind(thresholds),
                   corner = screening.Corner, process = process,
               }).Called(PixelKernel.DefaultEntry<Imaging.Media.Halftone>(), 1L + screening.Process.Plates.Count * 8L);
    }

    private static Fin<Work> Staged(PrintedSheet sheet, PrintStage wanted, PixelExtent extent) {
        Print_process process = Record(sheet.Process, sheet.TexelSize, sheet.Center);
        return from solved in Solved(process)
               from thresholds in wanted is PrintStage.Separations || sheet.Raster.IsSome ? Option<Picture>.None : Screens(sheet.Process, sheet.Rounds, sheet.ScreenPicture).Map(Some)
               from lamp in (wanted is PrintStage.Proof ? sheet.Illumination : None).Traverse(illumination =>
                   PixelExtent.Validated((int)MediaTypes.print_lamp_table_width, (int)MediaTypes.print_lamp_table_height)
                       .Map<Picture>(size => new Picture.Generated(size, new Printing.LampTable(illumination)))).As()
               let read = sheet with {
                   Bends = sheet.Bends.Filter(_ => wanted >= PrintStage.Plates),
                   ScreenPicture = None,
                   Relief = sheet.Relief.Filter(_ => wanted >= PrintStage.Impressions),
                   Scan = sheet.Scan.Filter(_ => wanted is PrintStage.Proof),
                   Illumination = None,
               }
               select Work.Draw(new Impression(read, wanted, Parameters.Of(process), Words(sheet.Paper), solved.Inks, solved.Table, thresholds, lamp),
                   new TensorImage(extent, wanted switch {
                       PrintStage.Separations or PrintStage.Plates or PrintStage.Impressions => Channels(sheet.Process.Plates.Count),
                       PrintStage.Surface => 12,
                       PrintStage.Proof => 4,
                   }), Printed);
    }

    // --- [PLATES]

    private static Print_process Record(PrintProcess process, float texel, Vector2 center = default)
        => new() {
            plates = process.Plates.Map(static plate => plate.Settings).ToArray(), count = (uint)process.Plates.Count, texel_size = texel, seed = process.Seed, center = center,
            separation = process.Separation, press = process.Press, stock = process.Stock,
        };

    private static int Channels(int plates) => 4 * ((plates + 3) / 4);

    private static Fin<Picture> Inks(Print_process process)
        => PixelExtent.Validated((int)Ink_table.width, (int)process.count).Map(Picture (size) => new Picture.Generated(size, new Printing.InkFilms(process)));

    private static Fin<(Picture Inks, Picture.Generated Table)> Solved(Print_process process) {
        Print_process run = process with { texel_size = 0f, seed = 0u, center = default };
        return from inks in Inks(run with { seed = process.seed })
               from size in PixelExtent.Validated((int)Separation_table.side * (int)Separation_table.side, (int)Separation_table.side)
               select (inks, new Picture.Generated(size, new Printing.SeparationTable(run)));
    }

    private static IO<Unit> Separated(CommandScope scope, (Parameters Process, Picture Inks, long Plates) state, MPSImage destination)
        => (from inks in scope.Image(state.Inks)
            from tables in Fourier.Slices(scope, destination)
            from solved in scope.DispatchSlots(
                state.Process.Called(PixelKernel.DefaultEntry<Separation_table>(), (long)Separation_table.rounds * (1L + state.Plates) * state.Plates), tables[0], [tables.At(1), Some(inks)])
            select solved).Bracket();

    // --- [SCREENS]

    private static Fin<Picture> Screens(PrintProcess process, int rounds, Option<Picture> picture)
        => from tile in PixelExtent.Validated((int)Screen_tile.side, (int)Screen_tile.side)
           from stack in PixelExtent.Validated(tile.Width, tile.Height * process.Plates.Count)
           select (Picture)new Picture.Generated(stack, new Printing.ScreenTiles(
               process.Plates.Map(Picture (plate) => new Picture.Generated(tile, new Printing.ScreenTile(plate.Settings.screen, rounds, picture))).Strict()));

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

    private static IO<Unit> Struck(CommandScope scope, PrintedSheet sheet, Rasterizing raster, Seq<MPSImage> tones, Seq<MPSImage> plates) {
        (Vector2 corner, Vector2 pitch) = (sheet.Corner, new Vector2((float)UnitsNet.Length.FromInches(1m).Meters.ToDouble()) / raster.Marks.resolution);
        (int column, int row) = (int.CreateSaturating(float.Floor(corner.X / pitch.X)), int.CreateSaturating(float.Floor(corner.Y / pitch.Y)));
        Vector2 far = (corner + new Vector2(sheet.Extent.Width, sheet.Extent.Height) * sheet.TexelSize) / pitch;
        return (from size in IO.lift(PixelExtent.Validated(int.CreateSaturating(float.Ceiling(far.X)) - column, int.CreateSaturating(float.Ceiling(far.Y)) - row))
                from raised in scope.Scratch(size, 4 * tones.Count, Coverage)
                from dots in Fourier.Slices(scope, raised)
                from struck in dots.Map((layer, index) => (Dots: layer, Tones: tones[index], Plate: plates[index], Index: (uint)index)).MapM(Marked)
                select unit).Bracket();

        IO<Unit> Marked((MPSImage Dots, MPSImage Tones, MPSImage Plate, uint Index) half)
            => scope.Dispatch(
                   Parameters.Of(raster.Diffusion with { seed = unchecked(raster.Diffusion.seed + half.Index), first_column = column, first_row = row })
                       .Called(PixelKernel.DefaultEntry<Plate_diffusion>(), (long)Diffusion_tile.span * (long)Diffusion_tile.rows) with {
                       Collective = Some(new ThreadgroupShape(new MTLSize((nint)Diffusion_tile.rows, 1, 1))),
                       Block = ((int)Diffusion_tile.width, (int)Diffusion_tile.height),
                   }, half.Dots, [half.Tones])
                   .Bind(_ => scope.Dispatch(Parameters.Of(raster.Marks with { texel_size = sheet.TexelSize, corner = corner, first_column = column, first_row = row })
                       .Called("raster_marks", 25L), half.Plate, [half.Dots]));
    }

    // --- [SHEETS]

    private static ReadOnlyMemory<float> Words(Paper_sheet paper) => MemoryMarshal.Cast<Paper_sheet, float>(new ReadOnlySpan<Paper_sheet>(in paper)).ToArray();

    private static long Folds(Paper_sheet paper) => (long)paper.fold_count + paper.crumple.creases;

    private static IO<Unit> Printed(CommandScope scope, Impression state, MPSImage destination) {
        PrintedSheet sheet = state.Sheet;
        long count = sheet.Process.Plates.Count;
        return state.Wanted switch {
            PrintStage.Separations => Toned(destination),
            PrintStage.Plates => Exposed(destination),
            PrintStage.Impressions => Inked(destination),
            PrintStage.Surface => Finished("printed_sheet_material", destination),
            PrintStage.Proof => sheet.Scan.Match(
                Some: scan => (from page in scope.Scratch(sheet.Extent)
                               from lit in Lit(page)
                               from scanned in scope.Dispatch(Parameters.Of(scan).Called(PixelKernel.DefaultEntry<Scanned_sheet>(), 64L), destination, [page])
                               select scanned).Bracket(),
                None: () => Lit(destination)),
        };

        IO<MPSImage> Layer(Func<MPSImage, IO<Unit>> made)
            => from image in scope.Scratch(sheet.Extent, Channels((int)count), Coverage)
               from drawn in made(image)
               select (MPSImage)image;

        IO<Unit> Toned(MPSImage output)
            => (from picture in scope.Image(sheet.Picture)
                from solved in scope.Image(state.Table)
                from tables in Fourier.Slices(scope, solved)
                from original in sheet.Copies.FoldM(picture, (held, copier) =>
                    from copy in scope.Scratch(sheet.Extent, format: Coverage)
                    from copied in scope.Dispatch(Parameters.Of(copier).Called("photocopied", 90L), copy, [held])
                    select (MPSImage)copy)
                from tones in Fourier.Slices(scope, output)
                from separated in scope.DispatchSlots(Parameters.NoArguments.Called("plate_separations", 8L), tones[0], [tones.At(1), Some(original), Some(tables[0]), tables.At(1)])
                select separated).Bracket();

        IO<Unit> Exposed(MPSImage output)
            => (from separations in Layer(Toned)
                from tones in Fourier.Slices(scope, separations)
                from plates in Fourier.Slices(scope, output)
                from inks in scope.Image(state.Inks)
                from bends in sheet.Bends.Traverse(scope.Image).As()
                from exposed in sheet.Raster.Match(
                    Some: raster => Struck(scope, sheet, raster, tones, plates),
                    None: () => state.Thresholds.Traverse(scope.Image).As().Bind(thresholds => scope.DispatchSlots(
                        state.Process.Called("plate_screens", 9L + 33L * count), plates[0], [plates.At(1), Some(tones[0]), tones.At(1), thresholds, Some(inks), bends])))
                select exposed).Bracket();

        IO<Unit> Inked(MPSImage output)
            => (from exposures in Layer(Exposed)
                from plates in Fourier.Slices(scope, exposures)
                from films in Fourier.Slices(scope, output)
                from inks in scope.Image(state.Inks)
                from relief in sheet.Relief.Traverse(scope.Image).As()
                from inked in scope.DispatchSlots(state.Process.Called("ink_impressions", 10L * count), films[0], [films.At(1), Some(plates[0]), plates.At(1), relief, Some(inks)])
                select inked).Bracket();

        IO<Unit> Lit(MPSImage output) => Finished(state.Lamp.IsSome ? "printed_sheet_illuminated" : "printed_sheet", output);

        IO<Unit> Finished(string kernel, MPSImage output)
            => (from impressions in Layer(Inked)
                from films in Fourier.Slices(scope, impressions)
                from planes in Fourier.Slices(scope, output)
                from inks in scope.Image(state.Inks)
                from relief in sheet.Relief.Traverse(scope.Image).As()
                from lamp in state.Lamp.Traverse(scope.Image).As()
                from finished in scope.DispatchSlots(state.Process.Called(kernel, 32L + Folds(sheet.Paper)), planes[0],
                    planes.Tail.Map(Some) + Seq(Some(films[0]), films.At(1), Some(inks), relief) + lamp.Map(Some).ToSeq(), state.Paper)
                select finished).Bracket();
    }
}
