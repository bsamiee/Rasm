using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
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
    private sealed record Pass(string Kernel, Parameters Job, params Seq<(Seq<Picture> Pictures, bool Stacked)> Read) {
        internal int Stack { get; init; }
        internal bool Apart { get; init; }
        internal ReadOnlyMemory<float> Record { get; init; }
    }

    internal static Fin<Work> Encode(Printing field, PixelExtent extent)
        => field switch {
            Printing.InkTable table => Drawn(new Pass("imaging_ink_table", Job(Solved(table.Process))), extent),
            Printing.SeparationTable table =>
                from inks in Inks(table.Process)
                from coarser in table.Side > (int)Separation_table.coarsest ? Films(table.Process, (table.Side + 1) / 2).Map(Some) : Fin.Succ(Option<Picture>.None)
                select Drawn(new Pass("imaging_separation_table", Job(Solved(table.Process)), Plain(inks), Plain(coarser)), extent),
            Printing.ScreenTile tile => Work.Draw((tile, extent), new TensorImage(extent), Ordered),
            Printing.ScreenTiles screens => Work.Draw(screens.Tiles, new TensorImage(extent), static (scope, tiles, destination) =>
                tiles.MapM(scope.Image).Bind(images => scope.Copy(destination, images.Map(static (image, plate) =>
                    (image, new Rectangle(0, 0, (int)image.Width, (int)image.Height), new Point(0, plate * (int)image.Height))))).Bracket()),
            Printing.LampTable table => Drawn(new Pass("imaging_lamp_table", Job(Solved(table.Process))) { Record = Words(table.Lamp) }, extent),
            Printing.Overprints chart => Inks(chart.Process).Map(inks => Drawn(new Pass("imaging_overprint_chart", Job(Solved(chart.Process)), Plain(inks)), extent)),
            Printing.SheetRelief { Sheet: var sheet } => Drawn(new Pass("sheet_relief", Job(sheet)) { Record = Words(sheet.Paper) }, extent),
            Printing.Copied copy => Drawn(new Pass("photocopied", Parameters.Of(copy.Copier), Plain(copy.Original)), extent),
            Printing.Tones { Sheet: var sheet } => Films(sheet.Process).Map(films => Drawn(
                new Pass("imaging_plate_separations", Job(Toned(sheet.Process)), Plain(sheet.Original), Plain(films), Planes(sheet.Artwork)) { Stack = Groups(sheet.Process) }, extent)),
            Printing.Stage stage => Staged(stage.Sheet, stage.Wanted, extent),
            Printing.Bits bits => Exposed(bits, extent),
        };

    internal static Fin<KernelDispatch> Encode(Screening screening)
        => from inks in Inks(screening.Process)
           from films in Films(screening.Process)
           from thresholds in Screens(screening.Process, screening.Rounds, None)
           let head = Parameters.Of(bind => new Imaging.Media.Halftone {
               films = bind(films), inks = bind(inks), thresholds = bind(thresholds), corner = screening.Corner, process = Head(screening.Process, screening.TexelSize),
           })
           select (head with { Bytes = (byte[])[.. head.Bytes.Span, .. Rows(screening.Process)] }).Called(PixelKernel.DefaultEntry<Imaging.Media.Halftone>());

    // --- [STAGES]

    private static Fin<Work> Staged(PrintedSheet sheet, PrintStage wanted, PixelExtent extent) {
        int groups = Groups(sheet.Process);
        return wanted switch {
            PrintStage.Separations => sheet.Process.Separation.trap > 0f || sheet.Process.Plates.Exists(static plate => plate.Settings.growth != 0f)
                ? Inks(sheet.Process).Map(inks => Drawn(new Pass("imaging_plate_traps", Job(Toned(sheet.Process), area: sheet.Covered), Planes(sheet.Solved), Plain(inks)) { Stack = groups }, extent))
                : Encode(new Printing.Tones(sheet), extent),
            PrintStage.Plates => sheet.Raster.Match<Fin<Work>>(
                Some: raster => Work.Draw((sheet.At(PrintStage.Separations), raster, sheet.Covered, sheet.Center, sheet.TexelSize), new TensorImage(extent, 4 * groups), Struck),
                None: () => Screens(sheet.Process, sheet.Rounds, sheet.ScreenPicture).Map(thresholds => Drawn(
                    new Pass("imaging_plate_screens", Job(sheet), Planes(sheet.At(PrintStage.Separations)), Plain(thresholds), Plain(sheet.Bends)) { Stack = groups }, extent))),
            PrintStage.Impressions => Drawn(
                new Pass("imaging_impressions", Job(sheet), Planes(sheet.At(PrintStage.Plates)), Planes(sheet.At(PrintStage.Separations)), Plain(sheet.Relief)) { Stack = groups }, extent, 8 * groups),
            PrintStage.Relief => Drawn(new Pass("imaging_print_relief", Job(sheet), Planes(sheet.At(PrintStage.Impressions))), extent),
            PrintStage.Surface => Lit("printed_sheet_material").Map(pass => Drawn(pass with { Apart = true }, extent, 12)),
            PrintStage.Proof => sheet.Scan.Match<Fin<Work>>(
                Some: scan => Drawn(new Pass("scanned_sheet", Parameters.Of(scan), Plain((sheet with { Scan = None }).Proof)), extent),
                None: () => Lit("printed_sheet").Map(pass => Drawn(pass, extent))),
        };

        Fin<Pass> Lit(string kernel)
            => from inks in Inks(sheet.Process)
               from size in PixelExtent.Validated((int)ShadingTypes.metal_spectral_bands, sheet.Process.Plates.Count + 1)
               select new Pass(kernel, Job(sheet), Planes(sheet.At(PrintStage.Impressions)), Plain(inks), Plain(sheet.Relief), Plain(sheet.At(PrintStage.Relief)),
                   Plain(new Picture.Generated(size, new Printing.LampTable(sheet.Process, sheet.Lamp)))) { Record = Words(sheet.Paper) };
    }

    private static Fin<Work> Exposed(Printing.Bits bits, PixelExtent extent)
        => Screens(bits.Sheet.Process, bits.Sheet.Rounds, bits.Sheet.ScreenPicture).Map(thresholds => Work.Draw(
            new Pass("imaging_plate_bits", Job(bits.Sheet), Planes(bits.Sheet.At(PrintStage.Separations)), Plain(thresholds), Plain(None), Plain(bits.Sheet.Bends), Planes(bits.Labels)) {
                Stack = bits.Sheet.Process.Plates.Count, Record = Words(bits.Setter),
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
        => (from written in pass.Apart ? Fourier.Slices(scope, destination).Map(static planes => planes.Map(static plane => plane.Texture))
                : (pass.Stack > 0 ? Layers(destination) : IO.pure(destination.Texture)).Map(static texture => Seq(texture))
            from read in pass.Read.MapM(slot => Bound(scope, slot.Pictures, slot.Stacked))
            from encoded in pass.Job.Called(pass.Kernel).Encode(scope.Stream, written[0], written.Tail.Map(Some) + read, inlineWeights: pass.Record,
                coverage: Some(new MTLRegion(default, new MTLSize((nint)destination.Width, (nint)destination.Height, int.Max(1, pass.Stack)))))
            select encoded).Bracket();

    private static IO<Option<IMTLTexture>> Bound(CommandScope scope, Seq<Picture> pictures, bool stacked)
        => pictures.MapM(scope.Image).Bind(images => images switch {
            [] => IO.pure(Option<IMTLTexture>.None),
            [var image] => (stacked ? Layers(image) : IO.pure(image.Texture)).Map(Some),
            _ => from extent in IO.lift(images[0].Dimensions)
                 from matched in IO.lift(Fault.Unless(images.ForAll(image => (image.Width, image.Height) == (images[0].Width, images[0].Height)), ImagingReason.Mismatch, extent))
                 from stack in scope.Scratch(extent, 4 * images.Count)
                 from planes in Fourier.Slices(scope, stack)
                 from copied in images.Zip(planes).IterM(pair => scope.Copy(pair.First, pair.Second, extent))
                 select Some(stack.Texture),
        });

    private static IO<IMTLTexture> Layers(MPSImage image)
        => image.Texture.TextureType is MTLTextureType.k2DArray
            ? IO.pure(image.Texture)
            : use(IO.lift(() => Optional(image.Texture.CreateTextureView(image.PixelFormat, MTLTextureType.k2DArray, new NSRange(0, 1), new NSRange(0, 1)))
                .ToFin(Fault.Of(MetalReason.Refused, (image.Width, image.Height, image.PixelFormat)))));

    private static (Seq<Picture> Pictures, bool Stacked) Plain(Option<Picture> picture) => (picture.ToSeq(), false);

    private static (Seq<Picture> Pictures, bool Stacked) Planes(params Seq<Picture> pictures) => (pictures, true);

    // --- [JOBS]

    private static int Groups(PrintProcess process) => (process.Plates.Count + 3) / 4;

    private static Parameters Job(PrintedSheet sheet) => Job(sheet.Process, sheet.TexelSize, sheet.Center, sheet.Covered);

    private static Parameters Job(PrintProcess process, float texel = 0f, Vector2 center = default, (Vector2 Middle, Vector2 Size) area = default)
        => Parameters.Of(Head(process, texel) with { center = center, place = area.Middle, size = area.Size }, payload: Rows(process));

    private static Print_process Head(PrintProcess process, float texel)
        => new() {
            count = (uint)process.Plates.Count, texel_size = texel, separation = process.Separation, stock = process.Stock,
            paper = process.Draws.Paper.Parameters(), registration = process.Draws.Registration.Parameters(), screen = process.Draws.Screen.Parameters(), press = process.Draws.Press.Parameters(),
        };

    private static ReadOnlySpan<byte> Rows(PrintProcess process) => MemoryMarshal.AsBytes(new ReadOnlySpan<Print_plate>([.. process.Plates.Map(static plate => plate.Settings)]));

    private static ReadOnlyMemory<float> Words<T>(T record) where T : unmanaged => MemoryMarshal.Cast<T, float>(new ReadOnlySpan<T>(in record)).ToArray();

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
        Parameters screen = Parameters.Of(state.Tile.Screen);
        return (state.Tile.Screen.grain.dot > 0f
                ? Spread(None).Bind(first => toSeq(Range(1, state.Tile.Rounds - 1)).FoldM(first, (order, _) => Ranked(order).Bind(ranked => Spread(Some(ranked)))))
                : state.Tile.Picture.Traverse(scope.Image).As().Bind(picture => Made(screen.Called("imaging_screen_order"), [picture])))
            .Bind(order => Placed(order, destination)).Bracket();

        IO<MPSImage> Made(KernelDispatch dispatch, Seq<Option<MPSImage>> read)
            => from image in scope.Scratch(state.Extent)
               from drawn in scope.DispatchSlots(dispatch, image, read)
               select (MPSImage)image;

        IO<MPSImage> Spread(Option<MPSImage> thresholds)
            => Made(screen.Called("imaging_grain_rows"), [thresholds]).Bind(rows => Made(screen.Called("imaging_grain_order"), [Some(rows)]));

        IO<Unit> Placed(MPSImage order, MPSImage output)
            => Made(Parameters.NoArguments.Called("imaging_order_rows"), [Some(order)])
                .Bind(sorted => scope.Dispatch(Parameters.NoArguments.Called("imaging_screen_thresholds"), output, [order, sorted]));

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
                   Parameters.Of(state.Raster.Diffusion with { seed = unchecked(state.Raster.Diffusion.seed + group.Index), first_column = column, first_row = row })
                       .Called("imaging_plate_diffusion") with {
                       Collective = Some(new ThreadgroupShape(new MTLSize((nint)Diffusion_tile.rows, 1, 1))),
                       Block = ((int)Diffusion_tile.width, (int)Diffusion_tile.height),
                   }, group.Dots, [group.Tones])
                   .Bind(_ => scope.Dispatch(Parameters.Of(state.Raster.Marks with { texel_size = state.Texel, corner = corner, first_column = column, first_row = row })
                       .Called("imaging_raster_marks"), group.Plates, [group.Dots]));
    }
}
