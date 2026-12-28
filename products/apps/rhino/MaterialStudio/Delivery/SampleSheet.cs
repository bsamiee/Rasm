using System.Drawing;
using System.Numerics;
using MaterialStudio.Editing;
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
using Rasm.RhinoCommon.Capture;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.UI;
using Rasm.Skia.Panels;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace MaterialStudio.Delivery;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record SampleLayout(SheetBounds Field, bool Aged) {
    private static readonly UnitsNet.Length s_gap = UnitsNet.Length.FromMillimeters(6);
    private static readonly UnitsNet.Length s_heading = UnitsNet.Length.FromMillimeters(16);

    internal static UnitsNet.Length Lettering { get; } = UnitsNet.Length.FromMillimeters(2.5m);

    internal static UnitsNet.Length Leading { get; } = Lettering * 1.6m;

    private UnitsNet.Length Side => Aged ? UnitsNet.UnitMath.Min((Field.Width - s_gap * 2) / 3, Field.Height * 0.22m) : UnitsNet.Length.Zero;

    private SheetBounds Foot => Field with { Top = Field.Bottom + Field.Height * 0.2m };

    internal SheetBounds Section => Foot with { Left = Field.Right - Field.Width * 0.38m, Bottom = Foot.Bottom + Leading * 2 };

    internal SheetBounds Notes => Foot with { Right = Section.Left - s_gap };

    internal Seq<SheetBounds> Ages
        => toSeq(Enumerable.Range(0, Aged ? 3 : 0)).Map(index => Field.Left + (Side + s_gap) * index)
            .Map(left => new SheetBounds(left, Foot.Top + s_gap + Leading, left + Side, Foot.Top + s_gap + Leading + Side)).Strict();

    internal SheetBounds Sample
        => Field with { Bottom = Foot.Top + s_gap + (Aged ? Leading + Side + s_gap : UnitsNet.Length.Zero) + s_gap * 2, Top = Field.Top - s_heading };
}

internal sealed record PrinterChoice(string Printer) {
    public int Copies { get; init; } = 1;
}

internal sealed record AgedDesign(MaterialDesign Design, Seq<(string Place, Seq<double> Years)> Controls) {
    private const string Clock = "years";

    internal double Now => Controls.Bind(static control => control.Years).Max(0d);

    internal static AgedDesign Of(MaterialDesign design) {
        return new(design, (design.Step(Clock).Bind(static step => Read(step, nameof(field_value.value))).ToSeq() + design.Steps.Bind(step => {
            Seq<string> driven = design.Fields.Bind(field => step.Following(field.Key)).Strict();
            return Aging(step.Stage).Filter(path => !driven.Exists(held => string.Equals(held, path, StringComparison.Ordinal))).Choose(path => Read(step, path));
        })).Strict());

        static Option<(string Place, Seq<double> Years)> Read(MaterialStep step, string path) => step.Lanes(path).Map(lanes => ($"{step.Key}.{path}", lanes));
    }

    private static Seq<string> Aging(MaterialRecord record)
        => record.Parameters.Bind(static parameter => parameter switch {
            MaterialParameter.Number { Unit: parameter_unit.year, Name: nameof(material_growing_years.age) or nameof(material_fading.years) } => Seq(parameter.Name),
            MaterialParameter.Part part => MaterialListing.Current.Record(part.Record).ToSeq().Bind(Aging).Map(path => $"{part.Name}.{path}"),
            MaterialParameter.Valued or MaterialParameter.Rows or MaterialParameter.Picture or MaterialParameter.Guide or MaterialParameter.Response => Seq<string>(),
        });

    internal Fin<MaterialDesign> After(double years)
        => Design.Edit([.. Controls.Map(control => MaterialEdit.Set(control.Place, control.Years.Map(held => double.Max(0d, held + years - Now)).Strict()))]);
}

internal sealed record JointSection(UnitsNet.Length Width, Seq<(double Across, double Height)> Points) {
    private const int Steps = 240;
    private const double Reach = 1.5;
    private const int Coarsest = 512;
    private const int Finest = 4_096;

    private static readonly UnitsNet.Length s_detail = UnitsNet.Length.FromMillimeters(0.5m);

    internal double Depth => Points.Map(static point => point.Height).Max(double.NegativeInfinity) - Points[Points.Count / 2].Height;

    internal static IO<Option<JointSection>> Read(IO<FinishMaps> formed, MaterialFinish finish, Seq<LayoutJoint> joints) {
        int texels = int.Clamp((int)BitOperations.RoundUpToPowerOf2((uint)double.Ceiling((finish.Width / s_detail).ToDouble())), Coarsest, Finest);
        return toSeq(joints.Filter(static joint => joint.Width > 0d).OrderByDescending(static joint => double.Abs(joint.Line.End.Real - joint.Line.Start.Real) - double.Abs(joint.Line.End.Imaginary - joint.Line.Start.Imaginary))).Head
            .Traverse(joint => from source in formed
                               from extent in IO.lift(PixelExtent.Validated(texels, texels))
                               from maps in MaterialBake.InBackground(source.Read(extent, [material_property.coat_height]))
                               select Of(joint, maps, maps.Pitch.Map(pitch => pitch * maps.Extent.Width).IfNone(finish.Formed).Meters.ToDouble(), finish.Scale)).As()
            .Map(static read => read.Filter(static section => section.Points.Count > Steps));
    }

    private static JointSection Of(LayoutJoint joint, MaterialMaps maps, double formed, double scale) {
        return new JointSection(UnitsNet.Length.FromMeters(Quantities.Exact(joint.Width * scale)), toSeq(Range(0, Steps + 1)).Map(step => (2d * step / Steps - 1d) * Reach * joint.Width)
            .Choose(off => maps.Sample(Texel((joint.Line.At(0.5d) + off * joint.Line.Normal(0.5d)) / formed), material_property.coat_height).Map(height => (off * scale, height.X * scale))).Strict());

        System.Drawing.Point Texel(Complex share) => new(Wrapped(share.Real, maps.Extent.Width), Wrapped(1d - share.Imaginary, maps.Extent.Height));

        static int Wrapped(double share, int side) => int.Clamp((int)((share - double.Floor(share)) * side), 0, side - 1);
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class SampleSheet {
    private const int Widest = 4_096;
    private const uint Samples = 256u;

    private static readonly Seq<UnitsNet.Length> s_metric = Seq(10, 50, 100, 500, 1_000, 5_000).Map(static step => UnitsNet.Length.FromMillimeters(step)).Strict();
    private static readonly Seq<UnitsNet.Length> s_imperial = Seq(1, 6, 12, 60, 120).Map(static step => UnitsNet.Length.FromInches(step)).Strict();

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
            Face = static (state, scale) => new Item<DrawingScale>(Named(state, scale)),
        },
        Row.Of(Property.Of(static (StudioState state) => state.Bench.Delivery.Density) with { Domain = static _ => new Domain<int>.Measured(Scale.Count.Above(71d)) }) with {
            Name = "Dots per inch",
            Presets = [("150", 150), ("300", 300), ("600", 600)],
        },
        Row.Of(Property.Of(static (StudioState state) => state.Bench.Delivery.Oldest) with { Domain = static _ => new Domain<int>.Measured(Scale.Count.Above(0d)) }) with {
            Name = "Years in the last state",
            Shown = static state => state.Finish.Exists(static finish => !AgedDesign.Of(finish.Design).Controls.IsEmpty),
            Help = "The sheet shows the material as laid, after a third of these years, and after all of them.",
        },
        Row.Run<StudioState>("Save Sample Sheet…", static state => MaterialFiles.Formed(state, finish => Saved(state, finish))) with {
            Help = "A PDF with the material at the print scale over a ruler, three ages, the joint in section, the mix, counts and sources. Print it at actual size.",
        },
        Row.Run<StudioState>("Print Sample Sheet…", static state => MaterialFiles.Formed(state, finish => Chosen(state, finish))) with {
            Shown = static _ => OperatingSystem.IsMacOS(),
            Help = "The same sheet on the smallest paper of a printer that holds it, at actual size.",
        }) { Name = "Print", Shown = static state => state.Finish.IsSome };

    private static string Named(StudioState state, DrawingScale scale) => DeliverySettings.Series(state.Units).Notation(scale).IfNone(scale.ToString);

    // --- [SHEET]

    private static Sheet Asked(DeliverySettings asked) => new(asked.Paper, asked.Orientation);

    private static IO<PdfSource> Drawn(StudioState state, MaterialFinish finish, PagePrint print)
        => from design in DesignMaterial.Resolve(finish.Design, state.Document)
           from marks in Marks(state, finish with { Design = design }, Asked(state.Bench.Delivery))
           select (PdfSource)new PdfSource.Blank(print, marks);

    private static IO<Unit> Saved(StudioState state, MaterialFinish finish) {
        Sheet sheet = Asked(state.Bench.Delivery);
        return (from file in MaterialFiles.Ask(state.Document, FileChoice.Save, "Save Sample Sheet", ".pdf")
                from stem in IO.lift(NamePart.From(Path.GetFileNameWithoutExtension(file.To())))
                from print in IO.lift(PagePrint.Validated(sheet.Extent, PrintPaper.Of(sheet), DrawingScale.Full, state.Bench.Delivery.Density))
                from page in Drawn(state, finish, print)
                from saved in Captures.Save(state.Document, new CaptureOutput.Pdf(IterableNE.singleton(page), new PageText()),
                    new FileOutput(new OutputFolder.Absolute(file.Folder), new Stem.Literal(stem), FileWriteMode.Overwrite))
                from shown in FileViewer.Reveal(saved.Map(static row => row.Path).Strict())
                select shown).Bracket();
    }

    // --- [PRINTER]

    private static IO<Unit> Chosen(StudioState state, MaterialFinish finish)
        => from names in Printers.Names
           from first in IO.lift(names.Head.ToFin(Fault.Of(RhinoReason.Missing, nameof(Printers))))
           from sent in StudioPanel.Interface.Ask(state.Document, new Question<PrinterChoice>("Print Sample Sheet", new PrinterChoice(first), new Group<PrinterChoice>(
               Row.Of(Property.Of(static (PrinterChoice choice) => choice.Printer) with { Domain = _ => new Domain<string>.Offered(names) }) with { Name = "Printer" },
               Row.Of(Property.Of(static (PrinterChoice choice) => choice.Copies) with { Domain = static _ => new Domain<int>.Measured(Scale.Count.Above(0d)) }) with { Name = "Copies" })) {
               Accept = "Print",
           }, choice => Sent(state, finish, choice))
           select sent;

    private static IO<Unit> Sent(StudioState state, MaterialFinish finish, PrinterChoice choice) {
        Sheet sheet = Asked(state.Bench.Delivery);
        return (from forms in Printers.Forms(choice.Printer)
                from actual in IO.lift(ScaleSeries.Validated([DrawingScale.Full], static _ => None))
                from print in IO.lift(PagePrint.Fitted(sheet.Extent, sheet.DrawingSpace, forms.Choose(form => form.Turned(sheet.Extent)).Strict(), actual, state.Bench.Delivery.Density)
                    .ToFin(Fault.Of(RhinoReason.Missing, $"{choice.Printer}, {sheet.Size.Name}")))
                from page in Drawn(state, finish, print)
                from printed in Printers.Print(state.Document, IterableNE.singleton(page), new PageText(), choice.Printer, choice.Copies)
                select printed).Bracket();
    }

    private static IO<Seq<PageMark>> Marks(StudioState state, MaterialFinish finish, Sheet sheet)
        => +(Marks(state, finish, sheet, None) | @catch(static error => !error.IsCancellation, error => MaterialFiles.LastFormed(state).Bind(last => last.Match(
            Some: held => Marks(state, finish, sheet, Some(held)),
            None: () => IO.fail<Seq<PageMark>>(error)))));

    private static IO<Seq<PageMark>> Marks(StudioState state, MaterialFinish finish, Sheet sheet, Option<MaterialBake> last) {
        DeliverySettings asked = state.Bench.Delivery;
        AgedDesign aged = AgedDesign.Of(finish.Design);
        SampleLayout layout = new(sheet.DrawingSpace.Inset(UnitsNet.Length.FromMillimeters(5)), last.IsNone && !aged.Controls.IsEmpty);
        Seq<double> years = Seq(0d, asked.Oldest / 3d, asked.Oldest);
        return from bond in Repeat(finish)
               let listed = bond.Bind(static read => read.ToOption())
               from wall in state.Finish.Filter(_ => listed.IsSome && !state.Selected.IsEmpty).Traverse(worn => new MaterialTarget.Surfaces(state.Selected.Map(static row => row.Target).Strict()).Reached(state.Document)
                   .Bind(reached => Placement.Laid(state, worn, reached))).As()
               from section in JointSection.Read(last.Match(Some: static held => IO.pure(MaterialFiles.Formerly(held)), None: () => finish.Maps(Some(state.Document))), finish, listed.Map(static held => held.Joints).IfNone([]))
               from font in IO.lift(() => state.Document.DimStyles.Current.Font).OnMainThread
               let lettered = fun((string said, UnitsNet.Length x, UnitsNet.Length top) => Text(font, said, x, top, SampleLayout.Lettering))
               from sample in Picture(finish, finish.Design, asked, layout.Sample, last)
               from states in layout.Ages.Zip(years).MapM(row => IO.lift(aged.After(row.Second)).Bind(design => Picture(finish, design, asked, row.First)))
               from texts in IO.lift((
                   Seq(Text(font, state.Title, layout.Field.Left, layout.Field.Top, SampleLayout.Lettering * 2),
                       lettered(Heading(state, finish, asked, aged, last.IsSome), layout.Field.Left, layout.Field.Top - SampleLayout.Leading * 2),
                       Printed(font, layout.Field))
                   + layout.Ages.Zip(years).Map(row => lettered(Aged(row.Second), row.First.Left, row.First.Bottom - SampleLayout.Lettering * 0.6m))
                   + section.Map(held => lettered(
                       $"Joint, {state.Units.Format(held.Width)} wide and {state.Units.Format(UnitsNet.Length.FromMeters(Quantities.Exact(held.Depth)))} deep, at {Named(state, Magnified(held, layout.Section))}",
                       layout.Section.Left, layout.Section.Bottom - SampleLayout.Lettering * 0.6m)).ToSeq()
                   + Noted(Notes(state, finish, bond, wall), layout.Notes, lettered)
                   + Ruled(state, asked.Printed, layout.Sample).Map(tick => lettered(tick.Name, tick.At, layout.Sample.Bottom - UnitsNet.Length.FromMillimeters(5)))).Traverse(identity).As())
               select (sample.Cons(states) + Ruler(state, asked.Printed, layout.Sample) + section.Map(held => Profile(held, layout.Section)).ToSeq() + texts).Strict();
    }

    private static IO<Option<Fin<MaterialPieces>>> Repeat(MaterialFinish finish)
        => finish.Design.Controls<material_units>().IsEmpty ? IO.pure(Option<Fin<MaterialPieces>>.None)
            : +(MaterialBake.InBackground(MaterialPieces.Of(finish.Design, new LayoutRequest { Tile = Some((finish.Formed, finish.Formed)) })).Map(static read => Some(Fin.Succ(read)))
                | @catch(static error => !error.IsCancellation, static error => IO.pure(Some(Fin.Fail<MaterialPieces>(error)))));

    private static string Heading(StudioState state, MaterialFinish finish, DeliverySettings asked, AgedDesign aged, bool last)
        => $"Shown at {Named(state, asked.Printed)}. It repeats every {state.Units.Format(finish.Width)}."
            + (aged.Now > 0d ? string.Create(LocalText.Culture, $" The large picture is {aged.Now:N0} years old.") : "")
            + (last ? " This is how it was last formed, by color alone." : "");

    private static string Aged(double years) => years switch {
        0d => "As laid",
        _ => string.Create(LocalText.Culture, $"After {years:N0} years"),
    };

    // --- [PICTURES]

    private static IO<PageMark> Picture(MaterialFinish finish, MaterialDesign design, DeliverySettings asked, SheetBounds at, Option<MaterialBake> last = default) {
        double density = double.Min(asked.Density, Widest / UnitsNet.UnitMath.Max(at.Width, at.Height).Inches.ToDouble());
        UnitsNet.Length width = asked.Printed.ToModel(at.Width) / Quantities.Exact(finish.Scale);
        return from extent in IO.lift(PixelExtent.Validated(Dots(at.Width), Dots(at.Height)))
               from light in last.Match(Some: held => Laid(held, width, extent), None: () =>
                   from forming in IO.lift(static () => DesignMaterial.Forming)
                   from drawn in forming.Picture(design, new DesignPicture(width, extent) { Orthographic = true, Margin = 0.05f, Samples = Some(Samples) })
                   from lit in IO.lift(drawn.ToFin(Errors.Cancelled))
                   select lit)
               from shown in IO.lift(() => light.Straight.Converted(ColorEncoding.Srgb))
               from stream in use(static () => new MemoryStream())
               from written in MaterialBake.InBackground(new ImageFile.Png(shown, OutputDepth.UInt8, Alpha: false).Write(FileMetadata.Empty, stream))
               from bitmap in use(() => new Bitmap(new MemoryStream(stream.ToArray())))
               select (PageMark)new PageMark.Image(bitmap, (at.Left, at.Bottom), (at.Width, at.Height));

        int Dots(UnitsNet.Length length) => int.Max(1, (int)double.Round(length.Inches.ToDouble() * density));
    }

    private static IO<PixelFrame> Laid(MaterialBake bake, UnitsNet.Length width, PixelExtent extent)
        => from maps in bake.Maps(material_property.@base)
           from colors in MaterialBake.InBackground(IO.lift(() => maps.Evaluate(new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.LinearSrgb), material_property.@base, [], static (_, color) => color with { W = 1f })))
           from blank in IO.lift(() => PixelFrame.Row(new Vector4[extent.Width * extent.Height], colors.Content, extent.Width))
           let step = width.Meters.ToDouble() / bake.Width * colors.Extent.Width / extent.Width
           from laid in MaterialBake.InBackground(IO.lift(() => blank.Sampled(colors.Content, Repeated(colors, extent, step))))
           select laid;

    private static Func<int, Vector4> Repeated(PixelFrame picture, PixelExtent extent, double step) {
        int taps = int.Max(1, (int)double.Ceiling(step));
        return index => {
            (int row, int column) = int.DivRem(index, extent.Width);
            return Enumerable.Range(0, taps * taps).Aggregate(Vector4.Zero, (sum, tap) => sum + Between((column + (tap % taps + 0.5d) / taps) * step, (row - extent.Height + (tap / taps + 0.5d) / taps) * step)) / (taps * taps);
        };

        Vector4 Between(double across, double down) {
            (int left, int top) = ((int)double.Floor(across - 0.5d), (int)double.Floor(down - 0.5d));
            (float right, float below) = ((float)(across - 0.5d - left), (float)(down - 0.5d - top));
            return Vector4.Lerp(Vector4.Lerp(Texel(left, top), Texel(left + 1, top), right), Vector4.Lerp(Texel(left, top + 1), Texel(left + 1, top + 1), right), below);
        }

        Vector4 Texel(int column, int row) => picture[Turned(row, picture.Extent.Height) * picture.Extent.Width + Turned(column, picture.Extent.Width)];

        static int Turned(int place, int side) => ((place % side) + side) % side;
    }

    // --- [RULER]

    private static Seq<UnitsNet.Length> Steps(StudioState state) => DeliverySettings.Series(state.Units) == ScaleSeries.Architectural ? s_imperial : s_metric;

    private static UnitsNet.Length Step(StudioState state, DrawingScale scale, UnitsNet.Length apart)
        => Steps(state) switch { var steps => steps.Find(step => scale.ToPaper(step) >= apart).IfNone(steps[^1]) };

    private static Seq<(UnitsNet.Length At, UnitsNet.Length Length)> Ticks(DrawingScale scale, UnitsNet.Length step, SheetBounds over)
        => toSeq(Enumerable.Range(0, (int)(over.Width / scale.ToPaper(step)).ToDouble() + 1)).Map(index => (over.Left + scale.ToPaper(step) * index, step * index)).Strict();

    private static Seq<(UnitsNet.Length At, string Name)> Ruled(StudioState state, DrawingScale scale, SheetBounds over)
        => Ticks(scale, Step(state, scale, UnitsNet.Length.FromMillimeters(20)), over).Filter(tick => tick.At + UnitsNet.Length.FromMillimeters(12) <= over.Right)
            .Map(tick => (tick.At, state.Units.Format(tick.Length))).Strict();

    private static Seq<PageMark> Ruler(StudioState state, DrawingScale scale, SheetBounds over) {
        UnitsNet.Length line = over.Bottom - UnitsNet.Length.FromMillimeters(1);
        return Seq(Marked(UnitsNet.Length.FromMillimeters(4), 1.5m), Marked(UnitsNet.Length.FromMillimeters(20), 3m)).Flatten()
            .Add(new PageMark.Line((over.Left, line), (over.Right, line), Color.Black, Thin)).Strict();

        Seq<PageMark> Marked(UnitsNet.Length apart, decimal millimeters)
            => Ticks(scale, Step(state, scale, apart), over).Map<PageMark>(tick =>
                new PageMark.Line((tick.At, line), (tick.At, line - UnitsNet.Length.FromMillimeters(millimeters)), Color.Black, Thin));
    }

    // --- [JOINT]

    private static DrawingScale Magnified(JointSection section, SheetBounds at)
        => ScaleSeries.Iso5455.Fit(at.Width, section.Width * 3).IfNone(DrawingScale.Full);

    private static PageMark Profile(JointSection section, SheetBounds at) {
        DrawingScale scale = Magnified(section, at);
        double top = section.Points.Map(static point => point.Height).Max(double.NegativeInfinity);
        Seq<(UnitsNet.Length X, UnitsNet.Length Y)> edge = section.Points.Map(point => (
            (at.Left + at.Right) / 2 + scale.ToPaper(UnitsNet.Length.FromMeters(Quantities.Exact(point.Across))),
            UnitsNet.UnitMath.Max(at.Bottom, at.Top - scale.ToPaper(UnitsNet.Length.FromMeters(Quantities.Exact(top - point.Height)))))).Strict();
        return new PageMark.Line(edge[0], edge[1], Color.Black, Thick) {
            Rest = (edge.Skip(2) + Seq((edge[^1].X, at.Bottom), (edge[0].X, at.Bottom), edge[0])).Strict(),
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
        Seq<string> shown = lines.Count > most ? lines.Take(most - 1).Add(string.Create(LocalText.Culture, $"and {lines.Count - most + 1:N0} more lines")) : lines;
        return shown.Map((line, index) => lettered(line, at.Left, at.Top - SampleLayout.Leading * index)).Strict();
    }

    private static Seq<string> Wrapped(string text, int columns)
        => toSeq(text.Split(' ')).Fold(Seq<string>(), (lines, word) => lines.Last.Filter(line => line.Length + 1 + word.Length <= columns).Match(
            Some: line => lines.Take(lines.Count - 1).Add($"{line} {word}"),
            None: () => lines.Add(word)));

    private static Seq<string> Notes(StudioState state, MaterialFinish finish, Option<Fin<MaterialPieces>> bond, Option<LaidRun> wall)
        => bond.Map(read => read.Match(Succ: held => Counted(state, finish, held, wall), Fail: static error => [$"No count of its units: {error.Message}"])).IfNone([]) + Sources(finish.Design);

    private static Seq<string> Counted(StudioState state, MaterialFinish finish, MaterialPieces repeat, Option<LaidRun> wall) {
        (double length, double height, _) = repeat.Pieces.MaxBy(static piece => piece.Size.Length)?.Size ?? default;
        double perArea = repeat.Pieces.Map(static piece => piece.Element).Distinct().Count / (finish.Width * finish.Width).SquareMeters.ToDouble();
        Seq<double> joints = toSeq(repeat.Joints.Map(static joint => joint.Width).Order()).Strict();
        string narrow = Sized(joints.Head.IfNone(0d));
        string wide = Sized(joints.Last.IfNone(0d));
        FrozenDictionary<string, int> bought = wall.ToSeq().Bind(static run => run.Orders).Bind(static order => order.Bought).GroupBy(static units => units.Lot.Bind(static lot => lot.Name).IfNone(""), StringComparer.OrdinalIgnoreCase)
            .ToFrozenDictionary(static lot => lot.Key, static lot => lot.Sum(static units => units.Count), StringComparer.OrdinalIgnoreCase);
        return [
            string.Equals(narrow, wide, StringComparison.Ordinal)
                ? $"Units of {Sized(length)} by {Sized(height)}, joints of {wide}"
                : $"Units of {Sized(length)} by {Sized(height)}, joints of {narrow} to {wide}",
            string.Create(LocalText.Culture, $"{perArea:N1} units to a square meter"),
            .. wall.ToSeq().Bind(run => Told(state, run)),
            .. Mix(finish.Design).Map(lot => bought.TryGetValue(lot.Entry, out int count)
                ? string.Create(LocalText.Culture, $"{lot.Name}: {lot.Share:P0} of the mix, {count:N0} to buy")
                : string.Create(LocalText.Culture, $"{lot.Name}: {lot.Share:P0} of the mix, {lot.Share * perArea:N1} to a square meter")),
        ];

        string Sized(double meters) => state.Units.Format(UnitsNet.Length.FromMeters(Quantities.Exact(meters * finish.Scale)));
    }

    private static Seq<string> Told(StudioState state, LaidRun run) {
        double square = double.Pow(Quantities.From(1d, state.Units.Length).Meters.ToDouble(), 2d);
        return Conversions.Present(!run.Faces.IsEmpty, string.Create(LocalText.Culture,
                $"This wall: {square * run.Faces.Sum(static face => face.Area):N2} m², {run.Whole:N0} whole units and {run.Cuts.Count:N0} cut")).ToSeq()
            + Conversions.Present(!run.Meshes.IsEmpty, string.Create(LocalText.Culture,
                $"Faces on which it bends: {square * run.Meshes.Sum(static mesh => mesh.Area):N2} m², about {run.Meshes.Bind(static mesh => mesh.Order.Bought).Sum(static units => units.Count):N0} units")).ToSeq()
            + Conversions.Present(!run.Orders.IsEmpty, string.Create(LocalText.Culture, $"{run.Bought:N0} units to buy before breakage")).ToSeq()
            + Conversions.Present(LaidSurface.Told(run.Left, "nothing says how the bond runs over it").Trim()).ToSeq();
    }

    private static Seq<(string Entry, string Name, double Share)> Mix(MaterialDesign design)
        => Blend.Of(design).Bind(blend => blend.Lots.Weights(design).ToSeq().Bind(shares => blend.Names.Zip(shares.Rows, static (name, share) => (name.Entry, name.Title, share.Part))))
            .Filter(static lot => lot.Part is > 0d and < 1d).Strict();

    private static Seq<string> Sources(MaterialDesign design)
        => design.Steps.Bind(static step => step.Entries.Choose(static entry => entry.Base.Map(preset => entry.Source.Match(
            Some: source => $"{preset.Replace('_', ' ')}: {source}",
            None: () => preset.Replace('_', ' '))))).Distinct().Strict();
}
