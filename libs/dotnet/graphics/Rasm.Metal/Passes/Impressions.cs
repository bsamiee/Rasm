using System.Drawing;
using System.Numerics;
using Foundation;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Print;
using Rasm.Imaging.Shading;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;
using Rasm.Traversals;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Impressions {
    private sealed record Pass(KernelRecord Job, params Seq<Seq<Picture>> Read) {
        internal int Stack { get; init; }
        internal bool Apart { get; init; }
    }

    internal static Fin<Work> Encode(Printing field, PixelExtent extent)
        => field switch {
            Printing.InkTable table => Drawn(new Pass(Job(Solved(table.Process)).Called(ShaderFunction.ImagingInkTable)), extent),
            Printing.SeparationTable table =>
                from inks in Inks(table.Process)
                from coarser in table.Side > (int)Separation_table.coarsest ? Films(table.Process, (table.Side + 1) / 2).Map(Some) : Fin.Succ(Option<Picture>.None)
                select Drawn(new Pass(Job(Solved(table.Process)).Called(ShaderFunction.ImagingSeparationTable), [inks], coarser.ToSeq()), extent),
            Printing.ScreenTile tile => Work.Draw((tile, extent), new TensorImage(extent), Ordered),
            Printing.ScreenTiles screens => Work.Draw(screens.Tiles, new TensorImage(extent), static (scope, tiles, destination) =>
                tiles.MapM(scope.Image).Bind(images => scope.Copy(destination, images.Map(static (image, plate) =>
                    (image, new Rectangle(0, 0, (int)image.Width, (int)image.Height), new Point(0, plate * (int)image.Height))))).Bracket()),
            Printing.LampTable table => Drawn(new Pass(Job(Solved(table.Process)).Called(ShaderFunction.ImagingLampTable) with { Buffers = [KernelRecord.Rows(table.Lamp)] }), extent),
            Printing.Overprints chart => Inks(chart.Process).Map(inks => Drawn(new Pass(Job(Solved(chart.Process)).Called(ShaderFunction.ImagingOverprintChart), [inks]), extent)),
            Printing.SheetRelief { Sheet: var sheet } => Drawn(new Pass(Job(sheet).Called(ShaderFunction.SheetRelief) with { Buffers = [KernelRecord.Rows(sheet.Paper)] }), extent),
            Printing.Copied copy => Drawn(new Pass(KernelRecord.Of(copy.Copier).Called(ShaderFunction.Photocopied), [copy.Original]), extent),
            Printing.Tones { Sheet: var sheet } => Films(sheet.Process).Map(films => Drawn(
                new Pass(Job(Toned(sheet.Process)).Called(ShaderFunction.ImagingPlateSeparations), [sheet.Original], [films], [.. sheet.Artwork]) { Stack = Groups(sheet.Process) }, extent)),
            Printing.Stage stage => Staged(stage.Sheet, stage.Wanted, extent),
            Printing.Bits bits => Exposed(bits, extent),
        };

    internal static Fin<KernelRecord> Encode(Screening screening)
        => from inks in Inks(screening.Process)
           from films in Films(screening.Process)
           from thresholds in Screens(screening.Process, screening.Rounds, None)
           select KernelRecord.Of(bind => new Imaging.Media.Halftone {
               films = bind(films), inks = bind(inks), thresholds = bind(thresholds), corner = screening.Corner, process = Head(screening.Process, screening.TexelSize),
           }).Joined(Rows(screening.Process));

    // --- [STAGES]

    private static Fin<Work> Staged(PrintedSheet sheet, PrintStage wanted, PixelExtent extent) {
        int groups = Groups(sheet.Process);
        return wanted switch {
            PrintStage.Separations => sheet.Process.Separation.trap > 0f || sheet.Process.Plates.Exists(static plate => plate.Settings.growth != 0f)
                ? Inks(sheet.Process).Map(inks => Drawn(new Pass(Job(Toned(sheet.Process), area: sheet.Covered).Called(ShaderFunction.ImagingPlateTraps), [sheet.Solved], [inks]) { Stack = groups }, extent))
                : Encode(new Printing.Tones(sheet), extent),
            PrintStage.Plates => sheet.Raster.Match<Fin<Work>>(
                Some: raster => Work.Draw((sheet.At(PrintStage.Separations), raster, sheet.Covered, sheet.Center, sheet.TexelSize), new TensorImage(extent, 4 * groups), Struck),
                None: () => Screens(sheet.Process, sheet.Rounds, sheet.ScreenPicture).Map(thresholds => Drawn(
                    new Pass(Job(sheet).Called(ShaderFunction.ImagingPlateScreens), [sheet.At(PrintStage.Separations)], [thresholds], sheet.Bends.ToSeq()) { Stack = groups }, extent))),
            PrintStage.Impressions => Drawn(
                new Pass(Job(sheet).Called(ShaderFunction.ImagingImpressions), [sheet.At(PrintStage.Plates)], [sheet.At(PrintStage.Separations)], sheet.Relief.ToSeq()) { Stack = groups }, extent, 8 * groups),
            PrintStage.Relief => Drawn(new Pass(Job(sheet).Called(ShaderFunction.ImagingPrintRelief), [sheet.At(PrintStage.Impressions)]), extent),
            PrintStage.Surface => Lit(ShaderFunction.PrintedSheetMaterial).Map(pass => Drawn(pass with { Apart = true }, extent, 12)),
            PrintStage.Proof => sheet.Scan.Match<Fin<Work>>(
                Some: scan => Drawn(new Pass(KernelRecord.Of(scan).Called(ShaderFunction.ScannedSheet), [(sheet with { Scan = None }).Proof]), extent),
                None: () => Lit(ShaderFunction.PrintedSheet).Map(pass => Drawn(pass, extent))),
        };

        Fin<Pass> Lit(ShaderFunction function)
            => from inks in Inks(sheet.Process)
               from size in PixelExtent.Validated((int)ShadingTypes.metal_spectral_bands, sheet.Process.Plates.Count + 1)
               select new Pass(Job(sheet).Called(function) with { Buffers = [KernelRecord.Rows(sheet.Paper)] }, [sheet.At(PrintStage.Impressions)], [inks], sheet.Relief.ToSeq(), [sheet.At(PrintStage.Relief)],
                   [new Picture.Generated(size, new Printing.LampTable(sheet.Process, sheet.Lamp))]);
    }

    private static Fin<Work> Exposed(Printing.Bits bits, PixelExtent extent)
        => Screens(bits.Sheet.Process, bits.Sheet.Rounds, bits.Sheet.ScreenPicture).Map(thresholds => Work.Draw(
            new Pass(Job(bits.Sheet).Called(ShaderFunction.ImagingPlateBits) with { Buffers = [KernelRecord.Rows(bits.Setter)] },
                [bits.Sheet.At(PrintStage.Separations)], [thresholds], [], bits.Sheet.Bends.ToSeq(), [.. bits.Labels]) {
                Stack = bits.Sheet.Process.Plates.Count,
            }, new TensorImage(extent), static (scope, pass, destination) =>
               (from size in IO.lift(PixelExtent.Validated((int)destination.Width, (int)destination.Height / pass.Stack))
                from planes in scope.Scratch(size, 4 * pass.Stack)
                from exposed in Run(scope, pass, planes)
                from plates in Fourier.Slices(scope, planes)
                from copied in scope.Copy(destination, plates.Map((plate, index) => (plate, new Rectangle(0, 0, size.Width, size.Height), new Point(0, index * size.Height))))
                select copied).Bracket()));

    // --- [PASSES]

    private static Work Drawn(Pass pass, PixelExtent extent, int channels = 0) => Work.Draw(pass, new TensorImage(extent, channels > 0 ? channels : 4 * int.Max(1, pass.Stack)), Run);

    private static IO<Unit> Run(CommandScope scope, Pass pass, MPSImage destination)
        => (from written in pass.Apart ? Fourier.Slices(scope, destination) : IO.pure(Seq(destination))
            from read in pass.Read.MapM(pictures => Bound(scope, pictures))
            from encoded in scope.Dispatch(pass.Job with { Grid = KernelGrid.Threads((int)destination.Width, (int)destination.Height, int.Max(1, pass.Stack)) }, written.Map(Some) + read)
            select encoded).Bracket();

    private static IO<Option<MPSImage>> Bound(CommandScope scope, Seq<Picture> pictures)
        => pictures.MapM(scope.Image).Bind(images => images switch {
            [] => IO.pure(Option<MPSImage>.None),
            [var image] => IO.pure(Some(image)),
            _ => from extent in IO.lift(images[0].Dimensions)
                 from matched in IO.lift(Fault.Unless(images.ForAll(image => (image.Width, image.Height) == (images[0].Width, images[0].Height)), ImagingReason.Mismatch, extent))
                 from stack in scope.Scratch(extent, 4 * images.Count)
                 from planes in Fourier.Slices(scope, stack)
                 from copied in images.Zip(planes).IterM(pair => scope.Copy(pair.First, pair.Second, extent))
                 select Some<MPSImage>(stack),
        });

    // --- [JOBS]

    private static int Groups(PrintProcess process) => (process.Plates.Count + 3) / 4;

    private static KernelRecord Job(PrintedSheet sheet) => Job(sheet.Process, sheet.TexelSize, sheet.Center, sheet.Covered);

    private static KernelRecord Job(PrintProcess process, float texel = 0f, Vector2 center = default, (Vector2 Middle, Vector2 Size) area = default)
        => KernelRecord.Of(Head(process, texel) with { center = center, place = area.Middle, size = area.Size }).Joined(Rows(process));

    private static Print_process Head(PrintProcess process, float texel)
        => new() {
            count = (uint)process.Plates.Count, texel_size = texel, separation = process.Separation, stock = process.Stock,
            paper = process.Draws.Paper.Parameters(), registration = process.Draws.Registration.Parameters(), screen = process.Draws.Screen.Parameters(), press = process.Draws.Press.Parameters(),
        };

    private static ReadOnlySpan<Print_plate> Rows(PrintProcess process) => process.Plates.Map(static plate => plate.Settings).ToArray();

    private static PrintProcess Toned(PrintProcess process)
        => new(process.EachPlate(static plate => plate with {
            screen = new Print_screen { ruling = plate.screen.ruling },
            press = new Print_press { film = plate.press.film, depth = plate.press.depth, spread = plate.press.spread },
            offset = default,
            turn = 0f,
            stretch = 0f,
        }).Plates, process.Stock, process.Separation);

    private static PrintProcess Solved(PrintProcess process) => Toned(process).EachPlate(static plate => plate with { channel = 0u, growth = 0f });

    private static Fin<Picture> Inks(PrintProcess process)
        => PixelExtent.Validated((int)Ink_table.width, process.Plates.Count).Map(Picture (size) => new Picture.Generated(size, new Printing.InkTable(Solved(process))));

    private static Fin<Picture> Films(PrintProcess process, int side = (int)Separation_table.side)
        => PixelExtent.Validated(side * side, side * Groups(process)).Map(Picture (size) => new Picture.Generated(size, new Printing.SeparationTable(Solved(process), side)));

    // --- [SCREENS]

    private static Fin<Picture> Screens(PrintProcess process, int rounds, Option<Picture> picture)
        => from tile in PixelExtent.Validated((int)Screen_tile.side, (int)Screen_tile.side)
           from stack in PixelExtent.Validated(tile.Width, tile.Height * process.Plates.Count)
           let screens = process.Plates.Map(static plate => new Print_screen {
               lattice = plate.Settings.screen.lattice, mark = plate.Settings.screen.mark, sequence = plate.Settings.screen.sequence, grain = plate.Settings.screen.grain,
           })
           select (Picture)new Picture.Generated(stack, new Printing.ScreenTiles(
               screens.Map(Picture (screen) => new Picture.Generated(tile, new Printing.ScreenTile(screen, rounds, picture))).Strict()));

    private static IO<Unit> Ordered(CommandScope scope, (Printing.ScreenTile Tile, PixelExtent Extent) state, MPSImage destination) {
        KernelRecord screen = KernelRecord.Of(state.Tile.Screen);
        return (state.Tile.Screen.grain.dot > 0f
                ? Spread(None).Bind(first => toSeq(Range(1, state.Tile.Rounds - 1)).FoldM(first, (order, _) => Ranked(order).Bind(ranked => Spread(Some(ranked)))))
                : state.Tile.Picture.Traverse(scope.Image).As().Bind(picture => Made(screen.Called(ShaderFunction.ImagingScreenOrder), [picture])))
            .Bind(order => Placed(order, destination)).Bracket();

        IO<MPSImage> Made(KernelRecord record, Seq<Option<MPSImage>> read)
            => from image in scope.Scratch(state.Extent)
               from drawn in scope.Dispatch(record, image, read)
               select (MPSImage)image;

        IO<MPSImage> Spread(Option<MPSImage> thresholds)
            => Made(screen.Called(ShaderFunction.ImagingGrainRows), [thresholds]).Bind(rows => Made(screen.Called(ShaderFunction.ImagingGrainOrder), [Some(rows)]));

        IO<Unit> Placed(MPSImage order, MPSImage output)
            => Made(new KernelRecord(ShaderFunction.ImagingOrderRows), [Some(order)])
                .Bind(sorted => scope.Dispatch(new KernelRecord(ShaderFunction.ImagingScreenThresholds), output, [order, sorted]));

        IO<MPSImage> Ranked(MPSImage order)
            => from ranked in scope.Scratch(state.Extent)
               from placed in Placed(order, ranked)
               select (MPSImage)ranked;
    }

    private static IO<Unit> Struck(
        CommandScope scope, (Picture Tones, Rasterizing Raster, (Vector2 Middle, Vector2 Size) Covered, Vector2 Center, float Texel) state, MPSImage destination) {
        Vector2 pitch = new Vector2((float)UnitsNet.Length.FromInches(1m).Meters.ToDouble()) / state.Raster.Marks.resolution;
        Vector2 near = (state.Covered.Middle - state.Covered.Size / 2f) / pitch;
        Vector2 far = (state.Covered.Middle + state.Covered.Size / 2f) / pitch;
        Vector2 corner = state.Center - new Vector2(destination.Width, destination.Height) * (0.5f * state.Texel);
        (int column, int row) = (int.CreateSaturating(float.Floor(near.X)), int.CreateSaturating(float.Floor(near.Y)));
        return (from tones in scope.Image(state.Tones).Bind(image => Fourier.Slices(scope, image))
                from plates in Fourier.Slices(scope, destination)
                from size in IO.lift(PixelExtent.Validated(int.CreateSaturating(float.Ceiling(far.X)) - column, int.CreateSaturating(float.Ceiling(far.Y)) - row))
                from raised in scope.Scratch(size, 4 * plates.Count, MPSImageFeatureChannelFormat.Float16)
                from dots in Fourier.Slices(scope, raised)
                from struck in dots.Map((plane, index) => (Dots: plane, Tones: tones[index], Plates: plates[index], Index: (uint)index)).IterM(Marked)
                select struck).Bracket();

        IO<Unit> Marked((MPSImage Dots, MPSImage Tones, MPSImage Plates, uint Index) group)
            => scope.Dispatch(
                   KernelRecord.Of(state.Raster.Diffusion with { seed = unchecked(state.Raster.Diffusion.seed + group.Index), first_column = column, first_row = row }).Called(ShaderFunction.ImagingPlateDiffusion) with {
                       Grid = KernelGrid.Tiles((int)Diffusion_tile.width, (int)Diffusion_tile.height),
                   }, group.Dots, [group.Tones])
                   .Bind(_ => scope.Dispatch(KernelRecord.Of(state.Raster.Marks with { texel_size = state.Texel, corner = corner, first_column = column, first_row = row })
                       .Called(ShaderFunction.ImagingRasterMarks), group.Plates, [group.Dots]));
    }
}
