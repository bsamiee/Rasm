using System.Drawing;
using System.Globalization;
using System.Numerics;
using LanguageExt.ClassInstances;
using MaterialStudio.Editing;
using MaterialStudio.Repairs;
using MaterialStudio.Surfaces;
using Rasm.Drafting;
using Rasm.Drafting.Linework;
using Rasm.Drafting.Sheets;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.Materials.Layouts;
using Rasm.Materials.Maps;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Capture;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Materials;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Units;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rasm.Skia.Panels;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace MaterialStudio.Delivery;

// --- [TYPES] ---------------------------------------------------------------------------

file sealed record SampleLayout(SheetBounds Field, Seq<double> Years) {
    private static readonly UnitsNet.Length s_gap = UnitsNet.Length.FromMillimeters(6);
    private static readonly UnitsNet.Length s_heading = UnitsNet.Length.FromMillimeters(16);

    internal static UnitsNet.Length Lettering { get; } = UnitsNet.Length.FromMillimeters(2.5m);

    internal static UnitsNet.Length Leading { get; } = Lettering * 1.6m;

    private UnitsNet.Length Side => Years.IsEmpty ? UnitsNet.Length.Zero : UnitsNet.UnitMath.Min((Field.Width - s_gap * (Years.Count - 1)) / Years.Count, Field.Height * 0.22m);

    private SheetBounds Foot => Field with { Top = Field.Bottom + Field.Height * 0.2m };

    internal SheetBounds Section => Foot with { Left = Field.Right - Field.Width * 0.38m, Bottom = Foot.Bottom + Leading * 2 };

    internal SheetBounds Notes => Foot with { Right = Section.Left - s_gap };

    internal Seq<(double Year, SheetBounds Bounds)> Ages {
        get {
            UnitsNet.Length side = Side;
            UnitsNet.Length bottom = Foot.Top + s_gap + Leading;
            return Years.Map((year, index) => {
                UnitsNet.Length left = Field.Left + (side + s_gap) * index;
                return (year, new SheetBounds(left, bottom, left + side, bottom + side));
            }).Strict();
        }
    }

    internal SheetBounds Sample
        => Field with { Bottom = Foot.Top + s_gap * 3 + (Years.IsEmpty ? UnitsNet.Length.Zero : Leading + Side + s_gap), Top = Field.Top - s_heading };
}

internal sealed class AgedDesign(MaterialDesign design, Seq<(string Place, Seq<double> Years)> controls) {
    internal double Now { get; } = controls.Bind(static control => control.Years).Max(0d);
    internal bool Changes => !controls.IsEmpty;

    internal static AgedDesign Of(MaterialDesign design) {
        return new(design, (design.Step(RepairPlan.Years).Bind(static step => Read(step, nameof(field_value.value))).ToSeq() + design.Steps.Bind(step => {
            Seq<(string Path, string Field)> driven = step.Reads;
            return step.Ages.Filter(path => !driven.Exists(held => string.Equals(held.Path, path, StringComparison.Ordinal))).Choose(path => Read(step, path));
        })).Strict());

        static Option<(string Place, Seq<double> Years)> Read(MaterialStep step, string path) => step.Lanes(path).Map(lanes => ($"{step.Key}.{path}", lanes));
    }

    internal Fin<MaterialDesign> After(double years)
        => design.Edit([.. controls.Map(control => MaterialEdit.Set(control.Place, control.Years.Map(held => double.Max(0d, held + years - Now)).Strict()))]);
}

internal sealed record JointSection(UnitsNet.Length Width, Seq<(double Across, double Height)> Points) {
    private static readonly UnitsNet.Length s_detail = UnitsNet.Length.FromMillimeters(0.5m);

    internal double Top => Points.Map(static point => point.Height).Max(double.NegativeInfinity);

    internal double Depth => Top - Points[Points.Count / 2].Height;

    internal DrawingScale Magnified(SheetBounds at)
        => ScaleSeries.Iso5455.Fit(at.Width, UnitsNet.Length.FromMeters(Quantities.Exact(Points[^1].Across - Points[0].Across))).IfNone(DrawingScale.Full);

    internal static IO<Option<JointSection>> Read(RhinoDoc doc, MaterialFinish finish, Option<DesignMaterial> last, Seq<LayoutJoint> joints) {
        int texels = (int)BitOperations.RoundUpToPowerOf2((uint)double.Clamp(double.Ceiling((finish.Width / s_detail).ToDouble()), 512d, 4_096d));
        return Optional(joints.Filter(static joint => joint is { Width: > 0d, Line.Length: > 0d })
                .MaxBy(static joint => double.Abs(joint.Line.End.Real - joint.Line.Start.Real) - double.Abs(joint.Line.End.Imaginary - joint.Line.Start.Imaginary)))
            .Traverse(joint => last.Match(
                    Some: static held => held.Maps(MaterialProperty.CoatHeight),
                    None: () => finish.Maps(texels, [MaterialProperty.CoatHeight], Some(doc)))
                .Map(maps => Of(joint, maps, maps.Pitch.Map(pitch => pitch * maps.Extent.Width).IfNone(finish.Formed).Meters.ToDouble(), finish.Scale))).As()
            .Map(static read => read.Flatten());
    }

    private static Option<JointSection> Of(LayoutJoint joint, MaterialMaps maps, double formed, double scale) {
        (Complex center, Complex normal) = (joint.Line.At(0.5d), joint.Line.Normal(0.5d));
        double reach = 1.5d * joint.Width;
        int side = int.Max(1, (int)double.Ceiling(reach / formed * double.Hypot(normal.Real * maps.Extent.Width, normal.Imaginary * maps.Extent.Height)));
        return toSeq(Range(-side, 2 * side + 1)).Map(step => step * reach / side)
            .Traverse(off => maps.Sample(Texel((center + off * normal) / formed), MaterialProperty.CoatHeight).Map(height => (off * scale, height.X * scale))).As()
            .Map(points => new JointSection(UnitsNet.Length.FromMeters(Quantities.Exact(joint.Width * scale)), points));

        System.Drawing.Point Texel(Complex share) => new(Wrapped(share.Real, maps.Extent.Width), Wrapped(1d - share.Imaginary, maps.Extent.Height));

        static int Wrapped(double share, int side) => int.Clamp((int)((share - double.Floor(share)) * side), 0, side - 1);
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class SampleSheet {
    private sealed record Agreement(Option<string> By, Option<string> Distance, Option<string> Light, Option<string> Tolerance) {
        internal static Option<(KeyName Section, DateTimeOffset Date)> Of(StudioState state)
            => from date in StateEditor.Approval(state)
               from subject in state.Held.Subject
               from section in KeyName.Validated(string.Create(CultureInfo.InvariantCulture, $"Sample {subject.Id} {date.UtcTicks}")).ToOption()
               select (section, date);

        internal static IO<Agreement> Read(RhinoDoc doc, KeyName section)
            => UserText.Read(doc, Some(section)).Map(static words => new Agreement(words.Find(nameof(By)), words.Find(nameof(Distance)),
                words.Find(nameof(Light)), words.Find(nameof(Tolerance))));

        internal IO<Unit> Ask(RhinoDoc doc, KeyName section)
            => StudioPanel.Interface.Ask(doc, new Question<Agreement>("Reference Panel", this, new Group<Agreement>(
                Row.Of(static (Agreement held) => held.By) with { Name = "Agreed by" },
                Row.Of(static (Agreement held) => held.Distance) with { Name = "Viewing distance", Help = "Include the unit of length." },
                Row.Of(static (Agreement held) => held.Light) with { Name = "Light" },
                Row.Of(static (Agreement held) => held.Tolerance) with { Name = "Accepted variation" })) { Accept = "Save in This Model" },
                held => UserText.Write(doc, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>>(
                    (nameof(By), held.By.Bind(static word => Conversions.Present(word.Trim()))), (nameof(Distance), held.Distance.Bind(static word => Conversions.Present(word.Trim()))),
                    (nameof(Light), held.Light.Bind(static word => Conversions.Present(word.Trim()))), (nameof(Tolerance), held.Tolerance.Bind(static word => Conversions.Present(word.Trim())))), Some(section)));

        internal Seq<string> Notes => Seq(
            By.Map(name => LocalText.Write("Agreed by {name}", ("name", name))),
            Distance.Map(distance => LocalText.Write("Viewed from {distance}", ("distance", distance))),
            Light.Map(light => LocalText.Write("Light: {light}", ("light", light))),
            Tolerance.Map(tolerance => LocalText.Write("Accepted variation: {variation}", ("variation", tolerance)))).Choose(identity).Strict();
    }

    private const int Widest = 4_096;
    private const uint Samples = 256u;

    private static UnitsNet.Length Thin { get; } = LineGroup.Group035.Width(LineWeight.Narrow).Width;

    private static UnitsNet.Length Thick { get; } = LineGroup.Group035.Width(LineWeight.Wide).Width;

    internal static Group<StudioState> Rows { get; } = new(
        Row.Of(Property.Of(static (StudioState state) => state.Bench.Delivery.Paper) with { Domain = static _ => new Domain<SheetSize>.Offered(SheetSize.Published) }) with {
            Name = "Paper",
            Face = static (_, paper) => new Item<SheetSize>(paper.Name),
        },
        Row.Of(Property.Of(static (StudioState state) => state.Bench.Delivery.Orientation) with { Domain = static _ => new Domain<SheetOrientation>.Offered(toSeq(SheetOrientation.Items)) }) with {
            Name = "Orientation",
            Face = static (_, orientation) => new Item<SheetOrientation>(orientation.Map(portrait: "Portrait", landscape: "Landscape")),
        },
        Row.Of(Property.Of(static (StudioState state) => state.Bench.Delivery.Printed) with {
            Domain = static state => new Domain<DrawingScale>.Offered(DrawingScale.Full.Cons(DeliverySettings.Series(state.Units).Members.Filter(static scale => scale < DrawingScale.Full)).Strict()),
        }) with {
            Name = "Print scale",
            Face = static (state, scale) => new Item<DrawingScale>(DeliverySettings.Named(state.Units, scale)),
        },
        Row.Of(Property.Of(static (StudioState state) => state.Bench.Delivery.Density) with { Domain = static _ => new Domain<int>.Measured(Scale.Count.Above(71d)) }) with {
            Name = "Dots per inch",
            Presets = [("150", 150), ("300", 300), ("600", 600)],
        },
        Row.Of(Property.Of(static (StudioState state) => state.Bench.Delivery.Oldest) with { Domain = static _ => new Domain<int>.Measured(Scale.Count.Above(0d)) }) with {
            Name = "Years in the last state",
            Shown = static state => state.Finish.Exists(static finish => AgedDesign.Of(finish.Design).Changes),
            Help = "The sheet shows the material as laid, after a third of these years, and after all of them.",
        },
        Row.Run<StudioState>("Reference Panel…", static state => Agreement.Of(state).ToFin(Fault.Of(RhinoReason.Missing, nameof(Agreement)))
            .Map(row => Agreement.Read(state.Document, row.Section).Bind(held => held.Ask(state.Document, row.Section)))) with {
            Shown = static state => Agreement.Of(state).IsSome,
            Help = "Record who agreed to the approved state and how to compare deliveries with it. These words belong to this approval in this model.",
        },
        Row.Run<StudioState>("Save Sample Sheet…", static state => MaterialFiles.Formed(state, finish =>
            (from file in MaterialFiles.Ask(state.Document, FileChoice.Save, "Save Sample Sheet", ".pdf")
             from print in IO.lift(PagePrint.Validated(PrintPaper.Of(state.Bench.Delivery.Sheet), state.Bench.Delivery.Density))
             from page in Drawn(state, finish, print)
             from saved in Captures.Save(state.Document, file, page)
             from shown in FileViewer.Reveal(Seq(file))
             select shown).Bracket())) with {
            Help = "A PDF with the material at the print scale over a ruler, three ages, the joint in section, the mix, counts and sources. Print it at actual size.",
        },
        Row.Run<StudioState>("Print Sample Sheet…", static state => MaterialFiles.Formed(state, finish => Chosen(state, finish))) with {
            Help = "The same sheet on the smallest paper of a printer that holds it, at actual size.",
        }) { Name = "Print", Shown = static state => state.Finish.IsSome };

    // --- [SHEET]

    private static IO<PageCapture> Drawn(StudioState state, MaterialFinish finish, PagePrint print)
        => from design in DesignMaterial.Resolve(finish.Design, state.Document)
           from marks in Marks(state, finish with { Design = design })
           select new PageCapture(print, marks);

    // --- [PRINTER]

    private static IO<Unit> Chosen(StudioState state, MaterialFinish finish)
        => from printers in Printer.Installed
           from first in IO.lift(printers.Head.ToFin(Fault.Of(RhinoReason.Missing, nameof(Printer))))
           from sent in StudioPanel.Interface.Ask(state.Document, new Question<Printer>("Print Sample Sheet", first, new Group<Printer>(
               Row.Of(Property.Of(static (Printer printer) => printer.Name) with { Domain = _ => new Domain<string>.Offered(printers.Map(static printer => printer.Name).Strict()) }) with { Name = "Printer" },
               Row.Of(Property.Of(static (Printer printer) => printer.Copies) with { Domain = static _ => new Domain<int>.Measured(Scale.Count.Above(0d)) }) with { Name = "Copies" })) {
               Accept = "Print",
           }, printer => Sent(state, finish, printer))
           select sent;

    private static IO<Unit> Sent(StudioState state, MaterialFinish finish, Printer printer) {
        Sheet sheet = state.Bench.Delivery.Sheet;
        return (from papers in printer.Papers
                from actual in IO.lift(ScaleSeries.Validated([DrawingScale.Full], static _ => None))
                from print in IO.lift(PagePrint.Fitted(sheet.Extent, sheet.DrawingSpace, papers, actual, state.Bench.Delivery.Density)
                    .ToFin(Fault.Of(RhinoReason.Missing, $"{printer.Name}, {sheet.Size.Name}")))
                from page in Drawn(state, finish, print)
                from printed in printer.Print(state.Document, page)
                select printed).Bracket();
    }

    private static IO<Seq<PageMark>> Marks(StudioState state, MaterialFinish finish)
        => Marks(state, finish, None) | @catch(RhinoResults.NotCancelled, error => MaterialFiles.LastFormed(state).Bind(last => last.Match(
            Some: held => Marks(state, finish, Some(held)),
            None: () => IO.fail<Seq<PageMark>>(error))));

    private static IO<Seq<PageMark>> Marks(StudioState state, MaterialFinish finish, Option<DesignMaterial> last) {
        DeliverySettings asked = state.Bench.Delivery;
        AgedDesign aged = AgedDesign.Of(finish.Design);
        SampleLayout layout = new(asked.Sheet.DrawingSpace.Inset(UnitsNet.Length.FromMillimeters(5)), last.IsNone && aged.Changes ? [0d, asked.Oldest / 3d, asked.Oldest] : []);
        Seq<(double Year, SheetBounds Bounds)> ages = layout.Ages;
        (Seq<PageMark> ruler, Seq<(UnitsNet.Length At, string Name)> labels) = Ruler(state, asked.Printed, layout.Sample);
        return from bond in finish.Design.Controls<material_units>().IsEmpty ? IO.pure(Option<Fin<MaterialPieces>>.None)
            : MaterialPieces.Of(finish.Design, new LayoutRequest { Tile = Some((finish.Formed, finish.Formed)) }).OffMainThread.Map(static read => Some(Fin.Succ(read)))
                | @catch(RhinoResults.NotCancelled, static error => IO.pure(Some(Fin.Fail<MaterialPieces>(error))))
               let listed = bond.Bind(static read => read.ToOption())
               from wall in state.Finish.Filter(_ => listed.IsSome && !state.Selected.IsEmpty).Traverse(worn => new MaterialTarget.Surfaces(state.Targets).Reached(state.Document)
                   .Bind(reached => Placement.Laid(state, worn, reached))).As()
               from section in JointSection.Read(state.Document, finish, last, listed.Map(static held => held.Joints).IfNone([]))
               from approval in Agreement.Of(state).Filter(_ => last.IsNone).Map(row => Agreement.Read(state.Document, row.Section)
                   .Map(held => StateEditor.ApprovedOn(row.Date).Cons(held.Notes))).IfNone(() => IO.pure(Seq<string>()))
               from font in IO.lift(() => state.Document.DimStyles.Current.Font).OnMainThread
               let lettered = fun((string said, UnitsNet.Length x, UnitsNet.Length top) => Text(font, said, x, top, SampleLayout.Lettering))
               from sample in Picture(state.Document, finish, asked, layout.Sample, last)
               from states in ages.MapM(row => IO.lift(aged.After(row.Year)).Bind(design => Picture(state.Document, finish with { Design = design }, asked, row.Bounds)))
               from texts in IO.lift((
                   Seq(Text(font, state.Title, layout.Field.Left, layout.Field.Top, SampleLayout.Lettering * 2),
                       lettered(Heading(state, finish, asked, aged, last.IsSome), layout.Field.Left, layout.Field.Top - SampleLayout.Leading * 2),
                       Printed(font, layout.Field))
                   + ages.Map(row => lettered(Aged(row.Year), row.Bounds.Left, row.Bounds.Bottom - SampleLayout.Lettering * 0.6m))
                   + section.Map(held => lettered(
                       LocalText.Write("Joint, {width} wide and {depth} deep, at {scale}", ("width", state.Units.Format(held.Width)),
                           ("depth", state.Units.Format(UnitsNet.Length.FromMeters(Quantities.Exact(held.Depth)))), ("scale", DeliverySettings.Named(state.Units, held.Magnified(layout.Section)))),
                       layout.Section.Left, layout.Section.Bottom - SampleLayout.Lettering * 0.6m)).ToSeq()
                   + Noted(finish.Design.State.Filter(_ => last.IsNone).ToSeq() + approval + Notes(state, finish, bond, wall), layout.Notes, lettered)
                   + labels.Map(tick => lettered(tick.Name, tick.At, layout.Sample.Bottom - UnitsNet.Length.FromMillimeters(5)))).Traverse(identity).As())
               select (sample.Cons(states) + ruler + section.Map<PageMark>(held => Profile(held, layout.Section)).ToSeq() + texts).Strict();
    }

    private static string Heading(StudioState state, MaterialFinish finish, DeliverySettings asked, AgedDesign aged, bool last)
        => LocalText.Write("Shown at {scale}. It repeats every {width}.", ("scale", DeliverySettings.Named(state.Units, asked.Printed)), ("width", state.Units.Format(finish.Width)))
            + (aged.Now > 0d ? LocalText.Write(" The large picture is {years, plural, one {{years, number} year} other {{years, number} years}} old.", ("years", double.Round(aged.Now, MidpointRounding.ToEven))) : "")
            + (last ? " This is how it was last formed, by color alone." : "");

    private static string Aged(double years) => years switch {
        0d => "As laid",
        _ => LocalText.Write("After {years, plural, one {{years, number} year} other {{years, number} years}}", ("years", double.Round(years, MidpointRounding.ToEven))),
    };

    // --- [PICTURES]

    private static IO<PageMark> Picture(RhinoDoc doc, MaterialFinish finish, DeliverySettings asked, SheetBounds at, Option<DesignMaterial> last = default) {
        double density = double.Min(asked.Density, Widest / UnitsNet.UnitMath.Max(at.Width, at.Height).Inches.ToDouble());
        UnitsNet.Length width = asked.Printed.ToModel(at.Width) / Quantities.Exact(finish.Scale);
        return from extent in IO.lift(PixelExtent.Validated(Dots(at.Width), Dots(at.Height)))
               from light in last.Match(
                   Some: held => Laid(held, width, extent),
                   None: () => new DesignPicture(width, extent) { Orthographic = true, Margin = 0.05f, Samples = Some(Samples) }.Draw(finish.Design, Some(doc)))
               from shown in IO.lift(() => light.Straight.Converted(ColorEncoding.Srgb))
               from stream in use(static () => new MemoryStream())
               from written in new PictureFile.Raster(shown, ImageFormat.Png, OutputDepth.UInt8) { Alpha = false }.Write(FileMetadata.Empty, stream).OffMainThread
               from image in PageMark.Image.Decode(stream.ToArray(), (at.Left, at.Bottom), (at.Width, at.Height))
               select (PageMark)image;

        int Dots(UnitsNet.Length length) => int.Max(1, (int)double.Round(length.Inches.ToDouble() * density, MidpointRounding.ToEven));
    }

    private static IO<PixelFrame> Laid(DesignMaterial formed, UnitsNet.Length width, PixelExtent extent)
        => from maps in formed.Maps(MaterialProperty.Base)
           from pitch in IO.lift(maps.Pitch.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialMaps.Pitch))))
           from colors in IO.lift(() => maps.Evaluate(new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.LinearSrgb), MaterialProperty.Base, [], static (_, color) => color with { W = 1f })).OffMainThread
           let step = width.Meters.ToDouble() / (pitch.Meters.ToDouble() * extent.Width)
           from laid in IO.lift(() => Repeated(colors, extent, step)).OffMainThread
           select laid;

    private static PixelFrame Repeated(PixelFrame picture, PixelExtent extent, double step) {
        int taps = int.Max(1, (int)double.Ceiling(step));
        return new PixelFrame(default, extent, extent, picture.Content, Sample);

        Vector4 Sample(int index) {
            (int row, int column) = int.DivRem(index, extent.Width);
            return taps is 1 ? Between((column + 0.5d) * step, (row - extent.Height + 0.5d) * step)
                : Enumerable.Range(0, taps * taps).Aggregate(Vector4.Zero, (sum, tap) => sum + Between((column + (tap % taps + 0.5d) / taps) * step, (row - extent.Height + (tap / taps + 0.5d) / taps) * step)) / (taps * taps);
        }

        Vector4 Between(double across, double down) {
            (int left, int top) = ((int)double.Floor(across - 0.5d), (int)double.Floor(down - 0.5d));
            (float right, float below) = ((float)(across - 0.5d - left), (float)(down - 0.5d - top));
            return Vector4.Lerp(Vector4.Lerp(Texel(left, top), Texel(left + 1, top), right), Vector4.Lerp(Texel(left, top + 1), Texel(left + 1, top + 1), right), below);
        }

        Vector4 Texel(int column, int row) => picture[Turned(row, picture.Extent.Height) * picture.Extent.Width + Turned(column, picture.Extent.Width)];

        static int Turned(int place, int side) => (place % side + side) % side;
    }

    // --- [RULER]

    private static (Seq<PageMark> Marks, Seq<(UnitsNet.Length At, string Name)> Labels) Ruler(StudioState state, DrawingScale scale, SheetBounds over) {
        UnitsNet.Length line = over.Bottom - UnitsNet.Length.FromMillimeters(1);
        Seq<(UnitsNet.Length At, UnitsNet.Length Length)> major = Ticks(20);
        return ((Marked(Ticks(4), 1.5m) + Marked(major, 3m)).Add(new PageMark.Line((over.Left, line), (over.Right, line), Color.Black, Thin)).Strict(),
            major.Filter(tick => tick.At + UnitsNet.Length.FromMillimeters(12) <= over.Right).Map(tick => (tick.At, state.Units.Format(tick.Length))).Strict());

        Seq<(UnitsNet.Length At, UnitsNet.Length Length)> Ticks(int apart) {
            double minimum = Quantities.As(scale.ToModel(UnitsNet.Length.FromMillimeters(apart)), state.Units.Length);
            UnitsNet.Length step = Quantities.From(Graduation.Linear(state.Units, minimum).Step, state.Units.Length);
            UnitsNet.Length pitch = scale.ToPaper(step);
            return toSeq(Range(0, (int)(over.Width / pitch).ToDouble() + 1)).Map(index => (over.Left + pitch * index, step * index)).Strict();
        }

        Seq<PageMark> Marked(Seq<(UnitsNet.Length At, UnitsNet.Length Length)> ticks, decimal millimeters)
            => ticks.Map<PageMark>(tick => new PageMark.Line((tick.At, line), (tick.At, line - UnitsNet.Length.FromMillimeters(millimeters)), Color.Black, Thin));
    }

    // --- [JOINT]

    private static PageMark.Line Profile(JointSection section, SheetBounds at) {
        DrawingScale scale = section.Magnified(at);
        double top = section.Top;
        Seq<(UnitsNet.Length X, UnitsNet.Length Y)> edge = section.Points.Map(point => (
            (at.Left + at.Right) / 2 + scale.ToPaper(UnitsNet.Length.FromMeters(Quantities.Exact(point.Across))),
            UnitsNet.UnitMath.Max(at.Bottom, at.Top - scale.ToPaper(UnitsNet.Length.FromMeters(Quantities.Exact(top - point.Height)))))).Strict();
        return new PageMark.Line(edge[0], edge[1], Color.Black, Thick) {
            Rest = [.. edge.Skip(2), (edge[^1].X, at.Bottom), (edge[0].X, at.Bottom), edge[0]],
            Fill = Some(Color.LightGray),
        };
    }

    // --- [WORDS]

    private static Fin<PageMark> Text(Rhino.DocObjects.Font font, string said, UnitsNet.Length x, UnitsNet.Length top, UnitsNet.Length height, TextHorizontalAlignment side = TextHorizontalAlignment.Left)
        => FieldText.Of(() => $"{said}").Map<PageMark>(text => new PageMark.Text(text, (x, top), height, font, Color.Black, side, TextVerticalAlignment.Top));

    private static Fin<PageMark> Printed(Rhino.DocObjects.Font font, SheetBounds field)
        => FieldText.Of(() => $"{TextFields.Date("d MMMM yyyy")}").Map<PageMark>(text =>
            new PageMark.Text(text, (field.Right, field.Top), SampleLayout.Lettering, font, Color.Black, TextHorizontalAlignment.Right, TextVerticalAlignment.Top));

    private static Seq<Fin<PageMark>> Noted(Seq<string> notes, SheetBounds at, Func<string, UnitsNet.Length, UnitsNet.Length, Fin<PageMark>> lettered) {
        int columns = int.Max(1, (int)(at.Width / (SampleLayout.Lettering * 0.55m)).ToDouble());
        int most = int.Max(1, (int)(at.Height / SampleLayout.Leading).ToDouble());
        Seq<string> lines = notes.Bind(note => Wrapped(note, columns)).Strict();
        Seq<string> shown = lines.Count > most ? lines.Take(most - 1).Add(LocalText.Write("and {count, number} more lines", ("count", lines.Count - most + 1))) : lines;
        return shown.Map((line, index) => lettered(line, at.Left, at.Top - SampleLayout.Leading * index)).Strict();
    }

    private static Seq<string> Wrapped(string text, int columns)
        => toSeq(text.Split(' ')).Fold(Seq<string>(), (lines, word) => lines.Last.Filter(line => line.Length + 1 + word.Length <= columns).Match(
            Some: line => lines.Take(lines.Count - 1).Add($"{line} {word}"),
            None: () => lines.Add(word)));

    private static Seq<string> Notes(StudioState state, MaterialFinish finish, Option<Fin<MaterialPieces>> bond, Option<LaidRun> wall)
        => bond.Map(read => read.Match(Succ: held => Counted(state, finish, held, wall), Fail: static error => [LocalText.Write("No count of its units: {reason}", ("reason", error.Message))])).IfNone([]) + Sources(finish.Design);

    private static Seq<string> Counted(StudioState state, MaterialFinish finish, MaterialPieces repeat, Option<LaidRun> wall) {
        (double length, double height, _) = repeat.Pieces.MaxBy(static piece => piece.Size.Length)?.Size ?? default;
        double perArea = repeat.Pieces.Map(static piece => piece.Element).Distinct().Count / (finish.Width * finish.Width).SquareMeters.ToDouble();
        Seq<double> joints = toSeq(repeat.Joints.Map(static joint => joint.Width).Order()).Strict();
        string narrow = Sized(joints.Head.IfNone(0d));
        string wide = Sized(joints.Last.IfNone(0d));
        FrozenDictionary<string, int> bought = wall.ToSeq().Bind(static run => run.Orders).Bind(static order => order.Bought)
            .Filter(static units => units.Kind.IsNone).Choose(static units => units.Lot.Bind(static lot => lot.Name).Map(name => (Name: name, units.Count))).GroupBy(static lot => lot.Name, StringComparer.OrdinalIgnoreCase)
            .ToFrozenDictionary(static lot => lot.Key, static lot => lot.Sum(static units => units.Count), StringComparer.OrdinalIgnoreCase);
        return [
            string.Equals(narrow, wide, StringComparison.Ordinal)
                ? LocalText.Write("Units of {length} by {height}, joints of {wide}", ("length", Sized(length)), ("height", Sized(height)), ("wide", wide))
                : LocalText.Write("Units of {length} by {height}, joints of {narrow} to {wide}", ("length", Sized(length)), ("height", Sized(height)), ("narrow", narrow), ("wide", wide)),
            LocalText.Write("{count, number} units to a square meter", ("count", double.Round(perArea, 1, MidpointRounding.ToEven))),
            .. wall.ToSeq().Bind(run => Told(state, run)),
            .. Mix(finish.Design).Map(lot => bought.TryGetValue(lot.Entry, out int count)
                ? LocalText.Write("{name}: {share, number, percent} of the mix, {count, number} to buy", ("name", lot.Name), ("share", lot.Share), ("count", count))
                : LocalText.Write("{name}: {share, number, percent} of the mix, {count, number} to a square meter", ("name", lot.Name), ("share", lot.Share), ("count", double.Round(lot.Share * perArea, 1, MidpointRounding.ToEven)))),
            .. LaidRun.Specials(wall.ToSeq().Bind(static run => run.Orders)).Map(static kind => LocalText.Write("{name}: {count, number} to buy", ("name", kind.Name), ("count", kind.Count))),
        ];

        string Sized(double meters) => state.Units.Format(UnitsNet.Length.FromMeters(Quantities.Exact(meters * finish.Scale)));
    }

    private static Seq<string> Told(StudioState state, LaidRun run) {
        double square = double.Pow(Quantities.From(1d, state.Units.Length).Meters.ToDouble(), 2d);
        return Conversions.Present(!run.Faces.IsEmpty, LocalText.Write("This wall: {area, number} m², {whole, number} whole units and {cut, number} cut",
                ("area", double.Round(square * run.Faces.Sum(static face => face.Area), 2, MidpointRounding.ToEven)), ("whole", run.Whole), ("cut", run.Cuts.Count))).ToSeq()
            + Conversions.Present(!run.Meshes.IsEmpty, LocalText.Write("Faces on which it bends: {area, number} m², about {count, number} units",
                ("area", double.Round(square * run.Meshes.Sum(static mesh => mesh.Area), 2, MidpointRounding.ToEven)), ("count", run.Meshes.Bind(static mesh => mesh.Order.Bought).Sum(static units => units.Count)))).ToSeq()
            + Conversions.Present(!run.Orders.IsEmpty, LocalText.Write("{special, plural, =0 {{count, number} units to buy before breakage} other {{count, number} units to buy before breakage, {special, number} of them specials}}",
                ("count", run.Bought), ("special", LaidRun.Specials(run.Orders).Sum(static kind => kind.Count)))).ToSeq()
            + Conversions.Present(LaidSurface.Told(run.Left, "nothing says how the bond runs over it").Trim()).ToSeq();
    }

    private static Seq<(string Entry, string Name, double Share)> Mix(MaterialDesign design)
        => Blend.Of(design).Bind(blend => blend.Lots.Weights.Read(design).ToSeq().Bind(shares => blend.Names.Zip(shares.Rows, static (name, share) => (name.Entry, name.Title, share.Part))))
            .Filter(static lot => lot.Part is > 0d and < 1d).Strict();

    private static Seq<string> Sources(MaterialDesign design)
        => design.Steps.Bind(static step => step.Entries.Choose(static entry => entry.Base.Map(preset => entry.Source.Match(
            Some: source => $"{preset.Replace('_', ' ')}: {source}",
            None: () => preset.Replace('_', ' '))))).Distinct().Strict();
}
