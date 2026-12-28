using System.ComponentModel;
using System.Drawing;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
using Rasm.Imaging.Shading;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Media;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Print;
using Rasm.Imaging.Warping;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static unsafe class Impressions {
    internal static Fin<Work> Encode(Printing field, PixelExtent extent)
        => field switch {
            Printing.Stage { Sheet: var sheet, Wanted: var stage } => Followed(sheet).Map(chain => Staged(sheet, chain, stage, extent)),
            Printing.Rows { Sheet: var sheet, Field: var solved } => Followed(sheet).Map(chain => Laid(sheet, chain, First(solved))),
            Printing.Bits bits => Followed(bits.Sheet).Map(chain => Exposed(bits, chain, extent)),
            Printing.Overprints { Print: var print } => Drawn(Printed(new PrintedSheet(new Picture.Frame(), extent, Vector2.One, print), new(default, default, []), [], [imaging_print_role.chart]), extent),
            Printing.Captured capture => Captured(capture, extent),
            Printing.Form form => Formed(form, extent),
        };

    // --- [STAGES]

    private static Work Staged(PrintedSheet sheet, FieldChain chain, PrintStage stage, PixelExtent extent) {
        int groups = (sheet.Print.Plates.Count + 3) / 4;
        return stage switch {
            PrintStage.Separations => Drawn(Printed(sheet with { Window = None }, chain, Pictured(sheet), [imaging_print_role.separations]), extent, groups),
            PrintStage.Plates => Drawn(Printed(sheet, chain, Plates(sheet), [imaging_print_role.edges]), extent, groups),
            PrintStage.Impressions => Drawn(Printed(sheet, chain, Plates(sheet), [imaging_print_role.impressions]), extent, 2 * groups),
            PrintStage.Relief => Drawn(Printed(sheet, chain, Plates(sheet), [imaging_print_role.relief]), extent),
            PrintStage.Stock => Drawn(Printed(sheet, chain, [], [imaging_print_role.bare_sheet, imaging_print_role.place, imaging_print_role.stain]), extent),
            PrintStage.Passed => Drawn(Printed(sheet, chain, Plates(sheet), [imaging_print_role.passed]), extent),
            PrintStage.Surface => Drawn(Printed(sheet, chain, Plates(sheet) + Ground(sheet), [imaging_print_role.reflectance, imaging_print_role.surface, imaging_print_role.specular, imaging_print_role.transmission]), extent),
            PrintStage.Emission => Drawn(Printed(sheet, chain, Plates(sheet) + Ground(sheet), [imaging_print_role.emission]), extent),
            PrintStage.Proof => Drawn(Printed(sheet, chain, Plates(sheet) + Ground(sheet), [imaging_print_role.sheet]), extent),
        };
    }

    private static Seq<(imaging_print_role Role, PlannedSource Source)> Pictured(PrintedSheet sheet) => [(imaging_print_role.picture, sheet.Picture), (imaging_print_role.artwork, Stacked(sheet.Artwork))];

    private static PictureCopies Stacked(Seq<Picture> pictures) => new(pictures) { Layered = true, Format = MTLPixelFormat.RGBA32Float };

    private static Seq<(imaging_print_role Role, PlannedSource Source)> Plates(PrintedSheet sheet)
        => [.. Pictured(sheet), (imaging_print_role.toner, sheet.Toner), (imaging_print_role.bends, sheet.Bends), (imaging_print_role.tooth, sheet.Relief), (imaging_print_role.mark, sheet.ScreenPicture), .. Guides(sheet), .. sheet.Motion.Match(
            Some: motion => Seq<(imaging_print_role, PlannedSource)>((imaging_print_role.motion, motion.Vectors)),
            None: () => sheet.Rows.Bind(static rows => Seq(0, 1).Map(plane => ((imaging_print_role)(First(rows.Field) + (uint)plane), new PlannedSource(new PictureCopies([rows.Laid]) { Layer = plane })))))];

    private static Seq<(imaging_print_role Role, PlannedSource Source)> Guides(PrintedSheet sheet)
        => [
            (imaging_print_role.strokes, sheet.Strokes.IsEmpty ? None : Some<Picture>(new Picture.Filtered(sheet.Picture, new Brushwork(sheet.Strokes)))), (imaging_print_role.positions, sheet.Positions),
            (imaging_print_role.normals, sheet.Normals), (imaging_print_role.outlines, sheet.Outlines),
        ];

    private static Seq<(imaging_print_role Role, PlannedSource Source)> Ground(PrintedSheet sheet) {
        Option<SheetSurface> beneath = sheet.Ground.Map(ground => ground.Under(sheet.View));
        return [(imaging_print_role.beneath, beneath.Map(static surface => surface.Reflectance)), (imaging_print_role.beneath_relief, beneath.Bind(static surface => surface.Relief)),
            (imaging_print_role.back, sheet.Back.Map(back => back.Behind(sheet.View))), (imaging_print_role.stock, sheet.Formed.Map(static formed => formed.Face)), (imaging_print_role.stock_light, sheet.Formed.Map(static formed => formed.Within))];
    }

    [Description("How far a proof reads around each pixel. Asking for the separations includes the pixels read for trapping")]
    internal static Fin<EffectReach> Reach(PrintedSheet sheet, PixelExtent whole)
        => Followed(sheet).Bind(chain => Printed(sheet, chain, Plates(sheet), [imaging_print_role.sheet, imaging_print_role.separations]).Operation.Reach(whole, typeof(PrintedSheet)));

    // --- [ROWS]

    private static uint First(int field) => (uint)imaging_print_role.rows + 2u * (uint)field;

    private static Work Laid(PrintedSheet sheet, FieldChain chain, uint first) {
        (PlannedOperation operation, object settings) = Printed(sheet, chain, Pictured(sheet) + Guides(sheet), [(imaging_print_role)first, (imaging_print_role)(first + 1u)]);
        return new Work.Render(hash => hash.Appended((new XxHash128(), []), (settings, operation.Written, operation.Read)), (scope, node) =>
            (from made in scope.Record(operation, sheet.View.Extent)
             from planes in IO.lift(operation.Written.Traverse(role => made.Find(role).Bind(static held => held.As<IMTLTexture>()).ToFin(Fault.Of(MetalReason.Missing, (imaging_print_role)role))).As())
             from size in IO.lift(planes[0].Dimensions)
             from kept in scope.Produced(node, size, held => scope.Stream.Blit(blit => planes.Map(static (texture, plane) => (Texture: texture, Plane: (nuint)plane))
                 .Iter(row => blit.Copy(row.Texture, 0, 0, held.Texture, row.Plane, 0, 1, 1))), 4 * planes.Count)
             select new Made(kept)).Bracket());
    }

    // --- [PLATES]

    private static Work Exposed(Printing.Bits bits, FieldChain chain, PixelExtent extent) {
        int count = bits.Sheet.Print.Plates.Count;
        (PlannedOperation operation, object settings) = Printed(bits.Sheet, chain, Plates(bits.Sheet).Add((imaging_print_role.labels, Stacked(bits.Labels))), [imaging_print_role.bits], Some((bits.Setter, bits.First, extent.Height / count)));
        return Work.Draw((settings, operation.Read, count), extent, (scope, _, destination) =>
            (from size in IO.lift(PixelExtent.Validated(extent.Width, extent.Height / count))
             from planes in scope.Scratch(size, 4 * count)
             from stack in CommandScope.Layers(planes)
             from exposed in scope.Record(operation, bits.Sheet.View.Extent, new PlannedSource(Some(stack)))
             from plates in scope.Slices(planes)
             from copied in scope.Copy(destination, plates.Map((plate, index) => (plate, new Rectangle(0, 0, size.Width, size.Height), new Point(0, index * size.Height))))
             select copied).Bracket());
    }

    // --- [CAPTURES]

    private static Fin<Work> Captured(Printing.Captured capture, PixelExtent extent) {
        (uint columns, uint rows) = ((uint)extent.Width, (uint)extent.Height);
        SheetSurface sheet = capture.Sheet;
        return (capture.Capture switch {
            SheetCapture.Scanned { Glass: var glass } => PlannedOperation.Of(nameof(Planners.imaging_scan_plan), pins => glass.Parameters(
                working: Gamut.StandardRgb, scan_texel_size: capture.Size.X / extent.Width, scan_size: capture.Size, scan_key_count: 0u,
                scan_seed: Seeded(glass.Scan.Seed, capture.Page, nameof(ScannedPicture.Scan)), pins: pins, columns: columns, rows: rows), imaging_scan_role.picture,
                [(imaging_scan_role.reflectance, sheet.Reflectance), (imaging_scan_role.relief, sheet.Relief)]),
            SheetCapture.Photographed { Camera: var camera } => camera.Projected(extent).Map(lens => PlannedOperation.Of(nameof(Planners.imaging_page_photograph_plan),
                camera.Parameters(size: capture.Size, columns: columns, rows: rows, projection: lens.Parameters(), working: Gamut.StandardRgb), imaging_scan_role.picture, [
                    (imaging_scan_role.reflectance, sheet.Reflectance), (imaging_scan_role.relief, sheet.Relief), (imaging_scan_role.specular, sheet.Specular), (imaging_scan_role.transmission, sheet.Transmission),
                ])),
        }).Map(operation => Drawn((operation, (capture.Capture, capture.Size, capture.Page)), extent));
    }

    private static Work Formed(Printing.Form form, PixelExtent extent) {
        Option<Picture> strokes = form.Strokes.IsEmpty ? None : Some<Picture>(new Picture.Filtered(form.Picture, new Brushwork(form.Strokes)));
        return Work.Operation((form, strokes), extent, static (held, _, _) => PlannedOperation.Of(nameof(Planners.imaging_structure_plan),
            new imaging_structure { deviation = held.form.Smoothing, faint = MediaTypes.imaging_structure_faint }, imaging_structure_role.form, [
                (imaging_structure_role.strokes, held.strokes), (imaging_structure_role.positions, held.form.Positions), (imaging_structure_role.normals, held.form.Normals),
                (imaging_structure_role.outlines, held.form.Outlines), (imaging_structure_role.picture, held.form.Picture),
            ]));
    }

    // --- [RECORDS]

    [Description("Draws what an operation writes into the layers of one picture, or all of it into so many layers of an array")]
    private static Work Drawn((PlannedOperation Operation, object Settings) stated, PixelExtent extent, Option<int> stack = default)
        => Work.Draw((stated.Settings, stated.Operation.Written, stated.Operation.Read), extent, (scope, _, destination) =>
            (from textures in stack.IsSome ? CommandScope.Layers(destination).Map(static held => Seq(held)) : scope.Slices(destination).Map(static planes => planes.Map(static plane => plane.Texture))
             from made in scope.Record(stated.Operation, extent, textures.Map(static texture => new PlannedSource(Some(texture))).Strict())
             select unit).Bracket(), 4 * stack.IfNone(stated.Operation.Written.Count));

    private static Fin<FieldChain> Followed(PrintedSheet sheet) {
        FieldGraph graph = new() {
            Extent = sheet.Size, Time = (float)sheet.Time.TotalSeconds,
            Controls = sheet.Fields.Take(sheet.Print.Plates.Count).Map(Controls).Bind(static controls => controls).Strict(),
        };
        return graph.Lowered(graph.Controls.IsEmpty ? default : MemoryMarshal.AsBytes<imaging_print_plate>([
            .. sheet.Print.Plates.Map(static plate => plate.Parameters(working: Gamut.StandardRgb)),
        ]).ToArray());

        static Seq<FieldControl> Controls(PlateFields fields, int index) {
            return [
                .. At(fields.Choice, static (ref imaging_print_plate plate) => ref plate.choice),
                .. At(fields.Dryness, static (ref imaging_print_plate plate) => ref plate.press.dryness),
                .. At(fields.Center, static (ref imaging_print_plate plate) => ref plate.screen.center),
                .. At(fields.Angle, static (ref imaging_print_plate plate) => ref plate.screen.angle),
                .. At(fields.Outline, static (ref imaging_print_plate plate) => ref plate.screen.mark.outline),
                .. At(fields.Size, static (ref imaging_print_plate plate) => ref plate.screen.mark.size),
                .. At(fields.Turn, static (ref imaging_print_plate plate) => ref plate.screen.mark.turn),
            ];

            Seq<FieldControl> At<T>(Option<Field> field, FieldMember<imaging_print_plate, T> member) where T : unmanaged
                => field.Map(value => FieldControl.Of(member, value, index * sizeof(imaging_print_plate))).ToSeq();
        }
    }

    [Description("The operation of a print with the settings that tell it from others")]
    private static (PlannedOperation Operation, object Settings) Printed(
        PrintedSheet sheet, FieldChain chain, Seq<(imaging_print_role Role, PlannedSource Source)> read, Seq<imaging_print_role> written, Option<(PlateSetter Setter, Point First, int Rows)> exposed = default) {
        (SheetView view, PrintProof print) = (sheet.View, sheet.Print);
        (float seconds, shading_motion_field field) = sheet.Motion.Map(static motion => (motion.Seconds, motion.Field)).IfNone((0f, default(shading_motion_field)));
        float time = (float)sheet.Time.TotalSeconds;
        PrintProof stated = chain.Record.IsEmpty ? print : print with { Plates = [] };
        return (PlannedOperation.Of(nameof(Planners.imaging_print_plan), pins => {
            imaging_print_proof proof = stated.Parameters(
                process_count: (uint)print.Plates.Count, process_texel_size: view.TexelSize, process_center: view.Center, process_place: sheet.Middle, process_size: sheet.Size, process_paper: default,
                process_registration: Seeded(print.Process.Registration, 0u, nameof(PrintProcess.Registration)), process_screen: Seeded(print.Process.Screen, 0u, nameof(PrintProcess.Screen)),
                process_press: Seeded(print.Process.Press, 0u, nameof(PrintProcess.Press)), process_alternatives: (uint)print.Screens.Count, process_time: time,
                pins: pins, working: Gamut.StandardRgb, impression: sheet.Impression,
                columns: (uint)sheet.Pixels.Width, rows: (uint)sheet.Pixels.Height, exposed_rows: exposed.Map(static held => (uint)held.Rows).IfNone(0u),
                head_marks_origin: default, sheet_paper_seed: Seeded(print.Sheet.Paper.Seed, 0u, nameof(WholeSheet.Paper)),
                interval: seconds, motion: field, time: time);
            return proof with {
                plates = chain.Record.IsEmpty ? proof.plates : new() { first = (imaging_print_plate*)pins.Of(chain.Record), count = (uint)print.Plates.Count },
                fields = chain.Bytes.IsEmpty ? null : pins.Of(chain.Bytes),
                setter = pins.Of(exposed.Map(static held => held.Setter.Parameters(first_column: (uint)held.First.X, first_row: (uint)held.First.Y))),
            };
        }, written, read + chain.Pictures.Map(static (picture, index) => (Role: imaging_print_role.followed + (uint)index, Source: new PlannedSource(picture)))).Following(sheet.Motion.IsSome && print.Slack > 0f && !sheet.Rows.IsEmpty) with { Size = view.Extent },
            (print, view, sheet.Middle, sheet.Size, sheet.Pixels, sheet.Impression, (seconds, field), exposed, time, chain.Record, chain.Bytes));
    }

    private static shading_random_seed Seeded(int seed, uint draw, string stream) => new HashSeed(seed, draw, HashSeed.Named(stream)).Parameters();
}
