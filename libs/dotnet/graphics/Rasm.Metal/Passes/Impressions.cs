using System.Drawing;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Foundation;
using Metal;
using MetalPerformanceShaders;
using ObjCRuntime;
using Rasm.ClangSharp;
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

internal static unsafe class Impressions {
    private sealed record Step(string Planner, PixelExtent Size, Seq<ReadOnlyMemory<byte>> Record, Seq<(uint Role, Seq<Picture> Pictures, bool Stacked)> Read) {
        internal bool Moving { get; init; }
    }

    private sealed record Job(Step Step, Func<PinnedMemory, nint> Record) {
        internal IO<HashMap<(int Operation, uint Role), IMTLResource>> Recorded(CommandScope scope, Seq<(uint Role, Option<IMTLTexture> Texture)> written)
            => from read in Step.Read.Filter(static slot => !slot.Pictures.IsEmpty).MapM(slot => Bound(scope, slot))
               let targets = written.Map(static target => new PlannedResource(target.Role, target.Texture.Map(static texture => (IMTLResource)texture), Filled: false)).Strict()
               let wanted = targets.Fold(0UL, static (held, target) => held | target.Bit)
               from stream in Step.Moving ? scope.Kept((nameof(PrintedSheet), wanted)).Map(static kept => Some(kept)) : IO.pure(Option<GraphicsStream>.None)
               from made in scope.Record([new PlannedOperation(BundledNativeLibrary.Export(Step.Planner), Record, Step.Size, read + targets) { Wanted = wanted, Stream = stream }], Step.Planner)
               select made;
    }

    internal static Fin<Work> Encode(Printing field, PixelExtent extent)
        => field switch {
            Printing.Stage { Sheet: var sheet, Wanted: var stage } => Staged(sheet, stage, extent),
            Printing.Bits bits => Exposed(bits, extent),
            Printing.Overprints { Process: var process } =>
                Drawn(Printed(Toned(new PrintedSheet(new Picture.Frame(), extent, Vector2.One, process, PaperSheet.Flat)), []), extent, None, print_role.chart),
            Printing.Captured capture => Captured(capture, extent),
            Printing.Form form => Formed(form, extent),
        };

    // --- [STAGES]

    private static Work Staged(PrintedSheet sheet, PrintStage stage, PixelExtent extent) {
        int groups = (sheet.Process.Plates.Count + 3) / 4;
        return stage switch {
            PrintStage.Separations => Drawn(Printed(Toned(sheet), [
                (print_role.picture, [sheet.Picture], false), (print_role.artwork, sheet.Artwork, true)]), extent, Some(groups), print_role.separations),
            PrintStage.Plates => Trimmed(Printed(sheet, Plates(sheet)), extent, print_role.edges, groups),
            PrintStage.Impressions => Trimmed(Printed(sheet, Plates(sheet)), extent, print_role.impressions, 2 * groups),
            PrintStage.Relief => Trimmed(Printed(sheet, Plates(sheet)), extent, print_role.relief, 1),
            PrintStage.Stock => Drawn(Printed(sheet, []), extent, None, print_role.bare_sheet, print_role.place, print_role.stain),
            PrintStage.Passed => Drawn(Printed(sheet, Plates(sheet)), extent, None, print_role.passed),
            PrintStage.Surface => Drawn(Printed(sheet, Plates(sheet) + Ground(sheet)), extent, None,
                print_role.reflectance, print_role.surface, print_role.specular, print_role.transmission),
            PrintStage.Proof => Drawn(Printed(sheet, Plates(sheet) + Ground(sheet)), extent, None, print_role.sheet),
        };
    }

    private static Seq<(print_role Role, Seq<Picture> Pictures, bool Stacked)> Plates(PrintedSheet sheet)
        => [(print_role.separations, [sheet.At(PrintStage.Separations)], true), (print_role.bends, sheet.Bends.ToSeq(), false),
            (print_role.tooth, sheet.Relief.ToSeq(), false), (print_role.mark, sheet.ScreenPicture.ToSeq(), false), .. sheet.Process.FollowsForm ? Guides(sheet) : []];

    private static Seq<(print_role Role, Seq<Picture> Pictures, bool Stacked)> Guides(PrintedSheet sheet)
        => [(print_role.strokes, sheet.Strokes.IsEmpty ? [] : [WarpMaps.Brushwork(sheet.Strokes, sheet.Picture)], false), (print_role.positions, sheet.Positions.ToSeq(), false),
            (print_role.normals, sheet.Normals.ToSeq(), false), (print_role.picture, [sheet.Picture], false), (print_role.outlines, sheet.Outlines.ToSeq(), false),
            (print_role.motion, sheet.Motion.Map(static motion => motion.Vectors).ToSeq(), false)];

    private static Seq<(print_role Role, Seq<Picture> Pictures, bool Stacked)> Ground(PrintedSheet sheet) {
        Option<SheetSurface> beneath = sheet.Ground.Map(ground => ground.Under(sheet.View));
        return [(print_role.beneath, beneath.Map(static surface => surface.Reflectance).ToSeq(), false), (print_role.beneath_relief, beneath.Map(static surface => surface.Relief).ToSeq(), false),
            (print_role.back, sheet.Back.Map(back => back.Behind(sheet.View)).ToSeq(), false)];
    }

    private static Work Exposed(Printing.Bits bits, PixelExtent extent) {
        int count = bits.Sheet.Process.Plates.Count;
        Job job = Printed(bits.Sheet, Plates(bits.Sheet) + Seq((print_role.labels, bits.Labels, true)), Some(bits.Setter), extent.Height / count);
        return Work.Draw((job.Step, count), extent, (scope, _, destination) =>
            (from size in IO.lift(PixelExtent.Validated(extent.Width, extent.Height / count))
             from planes in scope.Scratch(size, 4 * count)
             from stack in Layers(planes)
             from exposed in job.Recorded(scope, [((uint)print_role.bits, Some(stack))])
             from plates in scope.Slices(planes)
             from copied in scope.Copy(destination, plates.Map((plate, index) => (plate, new Rectangle(0, 0, size.Width, size.Height), new Point(0, index * size.Height))))
             select copied).Bracket());
    }

    private static Work Captured(Printing.Captured capture, PixelExtent extent) {
        float texel = capture.Size.X / extent.Width;
        (uint columns, uint rows) = ((uint)extent.Width, (uint)extent.Height);
        Seq<(uint Role, Seq<Picture> Pictures, bool Stacked)> page = [
            ((uint)Imaging_scan_role.reflectance, [capture.Reflectance], false), ((uint)Imaging_scan_role.relief, capture.Relief.ToSeq(), false)];
        return capture.Capture switch {
            SheetCapture.Scanned { Scanner: var scanner, Moves: var moves } => Scanned(scanner, [.. moves]),
            SheetCapture.Photographed { Camera: var camera } => Drawn(Planned(nameof(Planners.imaging_page_photograph_plan), extent, page,
                new Photographed_page { photograph = camera with { size = capture.Size }, columns = columns, rows = rows }), extent, None, Imaging_scan_role.picture),
            SheetCapture.Copied { Machine: var machine, Copies: var copies } => Drawn(Planned(nameof(Planners.imaging_copy_plan), extent,
                [((uint)Imaging_copy_role.original, [capture.Reflectance], false)],
                new Imaging_copy_run { machine = machine with { texel_size = texel }, copies = (uint)copies, columns = columns, rows = rows }), extent, None, Imaging_copy_role.picture),
        };

        Work Scanned(Imaging_scan scanner, Scan_key[] moves) {
            Scanned_picture scan = new() { scan = scanner with { texel_size = texel, size = capture.Size }, columns = columns, rows = rows };
            return Drawn(new Job(new Step(nameof(Planners.imaging_scan_plan), extent, [Bytes(scan), Bytes<Scan_key>(moves)], page), pins =>
                Placed(pins, scan with { keys = new Scan_key_rows { first = pins.Of<Scan_key>(moves), count = (uint)moves.Length } })), extent, None, Imaging_scan_role.picture);
        }
    }

    private static Work Formed(Printing.Form form, PixelExtent extent) {
        Picture picture = form.Guides[^1].Picture;
        Seq<(Structure_source Kind, Picture Picture)> guides = form.Strokes.IsEmpty
            ? form.Guides
            : (Kind: Structure_source.vectors, Picture: WarpMaps.Brushwork(form.Strokes, picture)).Cons(form.Guides);
        return Work.Draw((guides, form.Smoothing), extent, (scope, state, destination) =>
            (from source in scope.Image(picture)
             from structure in Filtering.Structure(new Target(scope, source, destination, extent), state.Smoothing, state.guides)
             from copied in scope.Copy(structure, destination, extent)
             select copied).Bracket());
    }

    // --- [PLACES]

    private static Work Drawn<TRole>(Job job, PixelExtent extent, Option<int> stack, params Seq<TRole> roles) where TRole : unmanaged, Enum
        => Work.Draw((job.Step, roles), extent, (scope, _, destination) =>
            (from textures in stack.IsSome ? Layers(destination).Map(static held => Seq(held)) : scope.Slices(destination).Map(static planes => planes.Map(static plane => plane.Texture))
             from made in job.Recorded(scope, roles.Zip(textures, static (role, texture) => (Unsafe.BitCast<TRole, uint>(role), Some(texture))))
             select unit).Bracket(), 4 * stack.IfNone(roles.Count));

    private static Work Trimmed(Job job, PixelExtent extent, print_role role, int planes) {
        return Work.Draw((job.Step, role), extent, (scope, _, destination) =>
            (from recorded in job.Recorded(scope, [((uint)role, None)])
             from made in IO.lift(recorded.Find((0, (uint)role)).Bind(static held => Optional(Runtime.GetINativeObject<IMTLTexture>(held.Handle, owns: false)))
                 .ToFin(Fault.Of(MetalReason.Missing, role)))
             from placed in Middle(scope, made, destination)
             select placed).Bracket(), 4 * planes);

        IO<Unit> Middle(CommandScope scope, IMTLTexture made, MPSImage destination) {
            bool half = made.PixelFormat is MTLPixelFormat.RGBA16Float;
            MTLOrigin corner = new(((nint)made.Width - extent.Width) / 2, ((nint)made.Height - extent.Height) / 2, 0);
            MTLSize size = new(extent.Width, extent.Height, 1);
            return from held in scope.Scratch(extent, half ? 4 * planes : 1, half ? MPSImageFeatureChannelFormat.Float16 : MPSImageFeatureChannelFormat.Float32)
                   from trimmed in scope.Stream.Blit(blit => toSeq(Range(0, planes)).Iter(plane =>
                       blit.CopyFromTexture(made, (nuint)plane, 0, corner, size, held.Texture, (nuint)plane, 0, new MTLOrigin(0, 0, 0))))
                   from placed in scope.Dispatch(new KernelRecord(planes > 1 ? ShaderFunction.ImagingPresentCopyArray : ShaderFunction.ImagingPresentCopy) with {
                       Grid = KernelGrid.Threads(extent.Width, extent.Height, planes),
                   }, destination, [Some<MPSImage>(held)])
                   select placed;
        }
    }

    private static IO<PlannedResource> Bound(CommandScope scope, (uint Role, Seq<Picture> Pictures, bool Stacked) slot) {
        return from images in slot.Pictures.MapM(scope.Image)
               from image in images is [var only] ? IO.pure(only) : Together(images)
               from texture in slot.Stacked ? Layers(image) : IO.pure(image.Texture)
               select new PlannedResource(slot.Role, Some<IMTLResource>(texture), Filled: true);

        IO<MPSImage> Together(Seq<MPSImage> images)
            => from extent in IO.lift(images[0].Dimensions)
               from matched in IO.lift(Fault.Unless(images.ForAll(image => (image.Width, image.Height) == (images[0].Width, images[0].Height)), ImagingReason.Mismatch, extent))
               from stack in scope.Scratch(extent, 4 * images.Count)
               from planes in scope.Slices(stack)
               from copied in images.Zip(planes).IterM(pair => scope.Copy(pair.First, pair.Second, extent))
               select (MPSImage)stack;
    }

    private static IO<IMTLTexture> Layers(MPSImage image)
        => image.Texture.TextureType is MTLTextureType.k2DArray
            ? IO.pure(image.Texture)
            : use(IO.lift(() => Optional(image.Texture.CreateTextureView(image.PixelFormat, MTLTextureType.k2DArray, new NSRange(0, 1), new NSRange(0, 1)))
                .ToFin(Fault.Of(MetalReason.Refused, (image.Width, image.Height, image.PixelFormat)))));

    // --- [RECORDS]

    private static PrintedSheet Toned(PrintedSheet sheet)
        => new(sheet.Picture, sheet.Pixels, sheet.Size, new PrintProcess(sheet.Process.EachPlate(static plate => plate with {
            screen = new Print_screen { ruling = plate.screen.ruling, lattice = plate.screen.lattice },
            press = new Print_press { film = plate.press.film, depth = plate.press.depth, land = plate.press.land, spread = plate.press.spread },
            offset = default,
            turn = 0f,
            stretch = 0f,
        }).Plates, sheet.Process.Stock, sheet.Process.Separation), PaperSheet.Flat);

    private static Job Printed(
        PrintedSheet sheet, Seq<(print_role Role, Seq<Picture> Pictures, bool Stacked)> read, Option<Plate_setter> setter = default, int rows = 0) {
        SheetView view = sheet.View;
        PrintProcess process = sheet.Process;
        PaperSheet paper = sheet.Paper;
        Print_plate[] plates = [.. process.Plates.Map(static plate => plate.Settings)];
        Plate_setter[] setters = [.. setter];
        Sheet_crease[] folds = [.. paper.Folds];
        Paper_curl[] curls = [.. paper.Curls];
        Rip_point[] points = [.. paper.Rips.Bind(static rip => rip.Path).Map(static place => new Rip_point { place = place })];
        Paper_rip[] rips = [.. paper.Rips.Map((rip, index) => rip.Settings with { first = (uint)paper.Rips.Take(index).Sum(static earlier => earlier.Path.Count), count = (uint)rip.Path.Count })];
        Paper_fastener[] fasteners = [.. paper.Fasteners];
        Paper_waves[] waves = [.. paper.Waves];
        Paper_marks[] marks = [.. paper.Marks];
        Print_proof proof = new() {
            process = new Print_process {
                texel_size = view.TexelSize, center = view.Center, place = sheet.Middle, size = sheet.Size, separation = process.Separation, stock = process.Stock,
                paper = process.Draws.Paper.Parameters(), registration = process.Draws.Registration.Parameters(), screen = process.Draws.Screen.Parameters(), press = process.Draws.Press.Parameters(),
            },
            columns = (uint)sheet.Pixels.Width, rows = (uint)sheet.Pixels.Height, exposed_rows = (uint)rows, lamp = sheet.Lamp,
            head = sheet.Raster.Map(static raster => new Print_head { marks = raster.Marks, diffusion = raster.Diffusion }).IfNone(default(Print_head)),
            sheet = new Whole_sheet { paper = paper.Settings }, slack = sheet.Motion.IsSome ? sheet.Slack : 0f,
            interval = sheet.Motion.Map(static motion => motion.Seconds).IfNone(0f), motion = sheet.Motion.Map(static motion => motion.Field).IfNone(default(motion_field)),
        };
        return new Job(new Step(nameof(Planners.imaging_print_plan), view.Extent,
            [Bytes(proof), Bytes<Print_plate>(plates), Bytes<Plate_setter>(setters), Bytes<Sheet_crease>(folds), Bytes<Paper_curl>(curls), Bytes<Paper_rip>(rips),
                Bytes<Rip_point>(points), Bytes<Paper_fastener>(fasteners), Bytes<Paper_waves>(waves), Bytes<Paper_marks>(marks)],
            read.Map(static slot => ((uint)slot.Role, slot.Pictures, slot.Stacked)).Strict()) { Moving = process.FollowsForm && sheet.Motion.IsSome }, pins => Placed(pins, proof with {
                plates = new Print_plate_rows { first = pins.Of<Print_plate>(plates), count = (uint)plates.Length },
                setter = setters is [] ? null : pins.Of<Plate_setter>(setters),
                sheet = proof.sheet with {
                    folds = new Sheet_crease_rows { first = pins.Of<Sheet_crease>(folds), count = (uint)folds.Length },
                    curls = new Paper_curl_rows { first = pins.Of<Paper_curl>(curls), count = (uint)curls.Length },
                    rips = new Paper_rip_rows { first = pins.Of<Paper_rip>(rips), count = (uint)rips.Length },
                    points = new Rip_point_rows { first = pins.Of<Rip_point>(points), count = (uint)points.Length },
                    fasteners = new Paper_fastener_rows { first = pins.Of<Paper_fastener>(fasteners), count = (uint)fasteners.Length },
                    waves = new Paper_waves_rows { first = pins.Of<Paper_waves>(waves), count = (uint)waves.Length },
                    marks = new Paper_marks_rows { first = pins.Of<Paper_marks>(marks), count = (uint)marks.Length },
                },
            }));
    }

    private static Job Planned<T>(string planner, PixelExtent size, Seq<(uint Role, Seq<Picture> Pictures, bool Stacked)> read, T record) where T : unmanaged
        => new(new Step(planner, size, [Bytes(record)], read), pins => Placed(pins, record));

    private static nint Placed<T>(PinnedMemory pins, T record) where T : unmanaged => (nint)pins.Of<T>(new[] { record });

    private static ReadOnlyMemory<byte> Bytes<T>(params ReadOnlySpan<T> rows) where T : unmanaged => MemoryMarshal.AsBytes(rows).ToArray();
}
