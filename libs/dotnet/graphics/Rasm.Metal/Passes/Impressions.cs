using System.Drawing;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.CompilerServices;
using Foundation;
using Metal;
using MetalPerformanceShaders;
using ObjCRuntime;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Media;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Print;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Traversals;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static unsafe class Impressions {
    private enum Planes { Single, Stacked, Separate }

    private sealed record Slot(uint Role, Seq<Picture> Pictures, Planes Planes) {
        internal static Slot Of<TRole>(TRole role, Seq<Picture> pictures, Planes planes = Planes.Single) where TRole : unmanaged, Enum
            => new(Unsafe.BitCast<TRole, uint>(role), pictures, planes);
    }

    private sealed record Step(string Planner, PixelExtent Size, object Stated, Seq<Slot> Read) {
        internal bool Keeps { get; init; }
    }

    private sealed record Job(Step Step, Func<CommandScope, Seq<(uint Role, PlannedSource Source)>, IO<HashMap<uint, IMTLResource>>> Recorded) {
        internal static Job Of<T>(Step step, Func<PinnedMemory, T> record) where T : unmanaged
            => new(step, (scope, written) =>
                from read in step.Read.Filter(static slot => !slot.Pictures.IsEmpty).MapM(slot => Bound(scope, slot))
                from made in scope.Record(step.Planner, record, step.Size, written, read.Flatten().Strict(),
                    step.Keeps ? Some<object>((step.Planner, written.Map(static target => target.Role).Strict())) : None)
                select made);
    }

    internal static Fin<Work> Encode(Printing field, PixelExtent extent)
        => field switch {
            Printing.Stage { Sheet: var sheet, Wanted: var stage } => Staged(sheet, stage, extent),
            Printing.Rows { Sheet: var sheet, Field: var solved } => Laid(sheet, First(solved)),
            Printing.Bits bits => Exposed(bits, extent),
            Printing.Overprints { Print: var print } => Drawn(Printed(new PrintedSheet(new Picture.Frame(), extent, Vector2.One, print), []), extent, None, print_role.chart),
            Printing.Captured capture => Captured(capture, extent),
            Printing.Form form => Formed(form, extent),
        };

    // --- [STAGES]

    private static Work Staged(PrintedSheet sheet, PrintStage stage, PixelExtent extent) {
        int groups = (sheet.Print.Plates.Count + 3) / 4;
        return stage switch {
            PrintStage.Separations => Drawn(Printed(sheet with { Window = None }, Pictured(sheet)), extent, Some(groups), print_role.separations),
            PrintStage.Plates => Drawn(Printed(sheet, Plates(sheet)), extent, Some(groups), print_role.edges),
            PrintStage.Impressions => Drawn(Printed(sheet, Plates(sheet)), extent, Some(2 * groups), print_role.impressions),
            PrintStage.Relief => Drawn(Printed(sheet, Plates(sheet)), extent, None, print_role.relief),
            PrintStage.Stock => Drawn(Printed(sheet, []), extent, None, print_role.bare_sheet, print_role.place, print_role.stain),
            PrintStage.Passed => Drawn(Printed(sheet, Plates(sheet)), extent, None, print_role.passed),
            PrintStage.Surface => Drawn(Printed(sheet, Plates(sheet) + Ground(sheet)), extent, None, print_role.reflectance, print_role.surface, print_role.specular, print_role.transmission),
            PrintStage.Emission => Drawn(Printed(sheet, Plates(sheet) + Ground(sheet)), extent, None, print_role.emission),
            PrintStage.Proof => Drawn(Printed(sheet, Plates(sheet) + Ground(sheet)), extent, None, print_role.sheet),
        };
    }

    private static Seq<Slot> Pictured(PrintedSheet sheet) => [Slot.Of(print_role.picture, [sheet.Picture]), Slot.Of(print_role.artwork, sheet.Artwork, Planes.Stacked)];

    private static Seq<Slot> Plates(PrintedSheet sheet)
        => [.. Pictured(sheet), Slot.Of(print_role.toner, sheet.Toner.ToSeq()), Slot.Of(print_role.bends, sheet.Bends.ToSeq()), Slot.Of(print_role.tooth, sheet.Relief.ToSeq()),
            Slot.Of(print_role.mark, sheet.ScreenPicture.ToSeq()), .. sheet.Motion.Match(
                Some: motion => Guides(sheet).Add(Slot.Of(print_role.motion, [motion.Vectors])),
                None: () => sheet.Rows.Map(static rows => new Slot(First(rows.Field), [rows.Laid], Planes.Separate)))];

    private static Seq<Slot> Guides(PrintedSheet sheet)
        => sheet.Rows.IsEmpty ? [] : [
            Slot.Of(print_role.strokes, sheet.Strokes.IsEmpty ? [] : [WarpMaps.Brushwork(sheet.Strokes, sheet.Picture)]), Slot.Of(print_role.positions, sheet.Positions.ToSeq()),
            Slot.Of(print_role.normals, sheet.Normals.ToSeq()), Slot.Of(print_role.outlines, sheet.Outlines.ToSeq()),
        ];

    private static Seq<Slot> Ground(PrintedSheet sheet) {
        Option<SheetSurface> beneath = sheet.Ground.Map(ground => ground.Under(sheet.View));
        return [Slot.Of(print_role.beneath, beneath.Map(static surface => surface.Reflectance).ToSeq()), Slot.Of(print_role.beneath_relief, beneath.Bind(static surface => surface.Relief).ToSeq()),
            Slot.Of(print_role.back, sheet.Back.Map(back => back.Behind(sheet.View)).ToSeq()), Slot.Of(print_role.stock, sheet.Formed.Map(static formed => formed.Face).ToSeq()),
            Slot.Of(print_role.stock_light, sheet.Formed.Map(static formed => formed.Within).ToSeq())];
    }

    // --- [ROWS]

    private static uint First(int field) => (uint)print_role.rows + 2u * (uint)field;

    private static Work Laid(PrintedSheet sheet, uint first) {
        Job job = Printed(sheet, Pictured(sheet) + Guides(sheet));
        Seq<uint> roles = [first, first + 1u];
        return new Work.Render(hash => hash.Appended((new XxHash128(), []), (job.Step, first)), (scope, node) =>
            (from made in job.Recorded(scope, roles.Map(static role => (role, new PlannedSource(Option<IMTLTexture>.None))))
             from planes in IO.lift(roles.Traverse(role => made.Find(role).Bind(static held => Optional(Runtime.GetINativeObject<IMTLTexture>(held.Handle, owns: false)))
                 .ToFin(Fault.Of(MetalReason.Missing, (print_role)role))).As())
             from size in IO.lift(PixelExtent.Validated((int)planes[0].Width, (int)planes[0].Height))
             from kept in scope.Produced(node, size, held => scope.Stream.Blit(blit => planes.Map(static (texture, plane) => (Texture: texture, Plane: (nuint)plane))
                 .Iter(row => blit.Copy(row.Texture, 0, 0, held.Texture, row.Plane, 0, 1, 1))), 4 * roles.Count)
             select new Made(kept)).Bracket());
    }

    // --- [PLATES]

    private static Work Exposed(Printing.Bits bits, PixelExtent extent) {
        int count = bits.Sheet.Print.Plates.Count;
        Job job = Printed(bits.Sheet, Plates(bits.Sheet).Add(Slot.Of(print_role.labels, bits.Labels, Planes.Stacked)), Some((bits.Setter, bits.First, extent.Height / count)));
        return Work.Draw((job.Step, count), extent, (scope, _, destination) =>
            (from size in IO.lift(PixelExtent.Validated(extent.Width, extent.Height / count))
             from planes in scope.Scratch(size, 4 * count)
             from stack in Layers(planes)
             from exposed in job.Recorded(scope, [((uint)print_role.bits, new PlannedSource(Some(stack)))])
             from plates in scope.Slices(planes)
             from copied in scope.Copy(destination, plates.Map((plate, index) => (plate, new Rectangle(0, 0, size.Width, size.Height), new Point(0, index * size.Height))))
             select copied).Bracket());
    }

    // --- [CAPTURES]

    private static Fin<Work> Captured(Printing.Captured capture, PixelExtent extent) {
        (uint columns, uint rows) = ((uint)extent.Width, (uint)extent.Height);
        SheetSurface sheet = capture.Sheet;
        Seq<Slot> laid = [Slot.Of(Imaging_scan_role.reflectance, [sheet.Reflectance]), Slot.Of(Imaging_scan_role.relief, sheet.Relief.ToSeq())];
        return capture.Capture switch {
            SheetCapture.Scanned { Glass: var glass } => Drawn(Job.Of(Stepped(nameof(Planners.imaging_scan_plan), laid), pins => glass.Parameters(
                working: Gamut.StandardRgb, scan_texel_size: capture.Size.X / extent.Width, scan_size: capture.Size, scan_key_count: 0u,
                scan_seed: Seeded(glass.Scan.Seed, capture.Page, nameof(ScannedPicture.Scan)), pins: pins, columns: columns, rows: rows)), extent, None, Imaging_scan_role.picture),
            SheetCapture.Photographed { Camera: var camera } => camera.Projected(extent).Map(lens => Drawn(Job.Of(Stepped(nameof(Planners.imaging_page_photograph_plan),
                laid + Seq(Slot.Of(Imaging_scan_role.specular, sheet.Specular.ToSeq()), Slot.Of(Imaging_scan_role.transmission, sheet.Transmission.ToSeq()))), _ => new Photographed_page {
                    photograph = camera.Parameters(size: capture.Size, projection: lens.Parameters(), working: Gamut.StandardRgb),
                    columns = columns, rows = rows,
                }), extent, None, Imaging_scan_role.picture)),
        };

        Step Stepped(string planner, Seq<Slot> read) => new(planner, extent, (capture.Capture, capture.Size, capture.Page), read);
    }

    private static Work Formed(Printing.Form form, PixelExtent extent) {
        Option<Picture> strokes = form.Strokes.IsEmpty ? None : Some(WarpMaps.Brushwork(form.Strokes, form.Picture));
        return Work.Draw((form, strokes), extent, (scope, _, destination) => scope.Record(nameof(Planners.imaging_structure_plan),
            _ => new imaging_structure { deviation = form.Smoothing, faint = MediaTypes.imaging_structure_faint }, (imaging_structure_role.form, destination), [
                (imaging_structure_role.strokes, strokes), (imaging_structure_role.positions, form.Positions), (imaging_structure_role.normals, form.Normals),
                (imaging_structure_role.outlines, form.Outlines), (imaging_structure_role.picture, form.Picture),
            ]));
    }

    // --- [PLACES]

    private static Work Drawn<TRole>(Job job, PixelExtent extent, Option<int> stack, params Seq<TRole> roles) where TRole : unmanaged, Enum
        => Work.Draw((job.Step, roles), extent, (scope, _, destination) =>
            (from textures in stack.IsSome ? Layers(destination).Map(static held => Seq(held)) : scope.Slices(destination).Map(static planes => planes.Map(static plane => plane.Texture))
             from made in job.Recorded(scope, roles.Zip(textures, static (role, texture) => (Unsafe.BitCast<TRole, uint>(role), new PlannedSource(Some(texture)))))
             select unit).Bracket(), 4 * stack.IfNone(roles.Count));

    private static IO<Seq<(uint Role, PlannedSource Source)>> Bound(CommandScope scope, Slot slot) {
        return slot.Planes switch {
            Planes.Single => IO.pure(slot.Pictures.Map(picture => (slot.Role, new PlannedSource(picture))).Strict()),
            Planes.Stacked => from images in slot.Pictures.MapM(scope.Image)
                              from stack in images is [var only] ? Layers(only) : Together(images)
                              select Seq((slot.Role, new PlannedSource(Some(stack)))),
            Planes.Separate => from image in scope.Image(slot.Pictures[0])
                               from planes in scope.Slices(image)
                               select planes.Map((plane, index) => (slot.Role + (uint)index, new PlannedSource(plane))).Strict(),
        };

        IO<IMTLTexture> Together(Seq<MPSImage> images)
            => from extent in IO.lift(images[0].Dimensions)
               from matched in IO.lift(Fault.Unless(images.ForAll(image => (image.Width, image.Height) == (images[0].Width, images[0].Height)), ImagingReason.Mismatch, extent))
               from stack in scope.Rented(() => new MTLTextureDescriptor {
                   TextureType = MTLTextureType.k2DArray, PixelFormat = MTLPixelFormat.RGBA32Float, Width = (nuint)extent.Width, Height = (nuint)extent.Height,
                   ArrayLength = (nuint)images.Count, StorageMode = MTLStorageMode.Private, Usage = MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite,
               })
               from wrapped in scope.Wrap(stack)
               from planes in scope.Slices(wrapped)
               from copied in images.Zip(planes).IterM(pair => scope.Copy(pair.First, pair.Second, extent))
               select scope.Following(stack, images.Map(static image => image.Texture));
    }

    private static IO<IMTLTexture> Layers(MPSImage image)
        => image.Texture.TextureType is MTLTextureType.k2DArray
            ? IO.pure(image.Texture)
            : use(IO.lift(() => Optional(image.Texture.CreateTextureView(image.PixelFormat, MTLTextureType.k2DArray, new NSRange(0, 1), new NSRange(0, 1)))
                .ToFin(Fault.Of(MetalReason.Refused, (image.Width, image.Height, image.PixelFormat)))));

    // --- [RECORDS]

    private static Job Printed(PrintedSheet sheet, Seq<Slot> read, Option<(PlateSetter Setter, Point First, int Rows)> exposed = default) {
        (SheetView view, PrintProof print) = (sheet.View, sheet.Print);
        (float seconds, motion_field field) = sheet.Motion.Map(static motion => (motion.Seconds, motion.Field)).IfNone((0f, default(motion_field)));
        return Job.Of(new Step(nameof(Planners.imaging_print_plan), view.Extent, (print, view, sheet.Middle, sheet.Size, sheet.Pixels, sheet.Impression, (seconds, field), exposed), read) {
            Keeps = sheet.Motion.IsSome && print.Slack > 0f && !sheet.Rows.IsEmpty,
        }, pins => {
            Plate_setter[] setters = [.. exposed.Map(static held => held.Setter.Parameters(first_column: (uint)held.First.X, first_row: (uint)held.First.Y))];
            return print.Parameters(
                process_count: 0u, process_texel_size: view.TexelSize, process_center: view.Center, process_place: sheet.Middle, process_size: sheet.Size, process_paper: default,
                process_registration: Seeded(print.Process.Registration, 0u, nameof(PrintProcess.Registration)), process_screen: Seeded(print.Process.Screen, 0u, nameof(PrintProcess.Screen)),
                process_press: Seeded(print.Process.Press, 0u, nameof(PrintProcess.Press)), pins: pins, working: Gamut.StandardRgb, impression: sheet.Impression,
                columns: (uint)sheet.Pixels.Width, rows: (uint)sheet.Pixels.Height, exposed_rows: exposed.Map(static held => (uint)held.Rows).IfNone(0u),
                head_diffusion_first_column: 0, head_diffusion_first_row: 0, sheet_paper_fold_count: 0u, sheet_paper_curl_count: 0u, sheet_paper_rip_count: 0u, sheet_paper_point_count: 0u,
                sheet_paper_fastener_count: 0u, sheet_paper_wave_count: 0u, sheet_paper_mark_count: 0u, sheet_paper_seed: Seeded(print.Sheet.Paper.Seed, 0u, nameof(WholeSheet.Paper)),
                interval: seconds, motion: field) with { setter = setters is [] ? null : pins.Of<Plate_setter>(setters) };
        });
    }

    private static metal_seed_parameters Seeded(int seed, uint draw, string stream) => new HashSeed(seed, draw, HashSeed.Named(stream)).Parameters();
}
