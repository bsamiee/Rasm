using System.Drawing;
using System.Numerics;
using Rasm.Drafting;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;

namespace Rasm.RhinoCommon.Documents.Annotation.Styles;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class HatchPatterns : CurrentTable<HatchPattern> {

    // --- [ROWS]

    private HatchPatterns() { }

    public static HatchPatterns Table { get; } = new();

    protected override RhinoDocCommonTable<HatchPattern> Host(RhinoDoc doc) => doc.HatchPatterns;

    protected override HatchPattern Fresh() => new();

    protected override HatchPattern Copy(HatchPattern live) => new(live);

    protected override string FreeName(RhinoDoc doc) => doc.HatchPatterns.GetUnusedHatchPatternName();

    protected override int Insert(RhinoDoc doc, HatchPattern row) => doc.HatchPatterns.Add(row);

    protected override bool Write(RhinoDoc doc, HatchPattern row, int index) => doc.HatchPatterns.Modify(row, index, quiet: true);

    protected override int CurrentIndex(RhinoDoc doc) => doc.HatchPatterns.CurrentHatchPatternIndex;

    protected override bool Activate(RhinoDoc doc, int index) {
        doc.HatchPatterns.CurrentHatchPatternIndex = index;
        return doc.HatchPatterns.CurrentHatchPatternIndex == index;
    }

    protected override Option<Func<RhinoDoc, int>> Unused => Some<Func<RhinoDoc, int>>(static doc => doc.HatchPatterns.PurgeUnused());

    protected override Func<HatchPattern, bool> InUse(RhinoDoc doc)
        => map(SectionStyles.Uses<HatchPattern>(doc, static style => style.HatchIndex), styled =>
            (HatchPattern row) => row.InUse || row.Index == doc.HatchPatterns.CurrentHatchPatternIndex || styled(row));

    // --- [STANDARD]

    public static string Name(LineGroup lines) => StyleSets.Sized("ISO 128-50", lines.Width(LineRole.Hatching.Weight));

    public static RowSpec<HatchPattern> Standard(LineGroup lines)
        => new(Name(lines), [Step.Write<HatchPattern>(pattern =>
            (from line in use(() => new HatchLine { Angle = lines.Hatching.Angle.Radians.ToDouble(), Offset = new Vector2d(0d, lines.Hatching.Spacing.Millimeters.ToDouble()) })
             from stated in IO.lift(() => {
                 (pattern.FillType, pattern.PatternUnitSystem, pattern.AlwaysModelDistances, pattern.Description) = (HatchPatternFillType.Lines, UnitSystem.Millimeters, false, "");
                 pattern.DeleteAllUserStrings();
             })
             let lines = Seq(line)
             from lined in IO.lift(Fault.Unless(pattern.SetHatchLines(lines) == lines.Count, RhinoReason.Declined, (nameof(HatchPattern.SetHatchLines), lines.Count)))
             select lined).Bracket())]);

    // --- [PREVIEW]

    public static IO<Seq<(Vector2 From, Vector2 To)>> Preview(HatchPattern pattern, UnitsNet.Angle angle, Size pixels)
        => IO.lift(() => toSeq(pattern.CreatePreviewGeometry(pixels.Width, pixels.Height, angle.Radians.ToDouble()))
            .Map(static line => (From: new Vector2((float)line.FromX, (float)-line.FromY), To: new Vector2((float)line.ToX, (float)-line.ToY)))
            .Strict());

    public static IO<T> Displayed<T>(Hatch hatch, HatchPattern pattern, double scale, Func<(Seq<Curve> Bounds, Seq<Line> Lines, Option<Brep> Solid), IO<T>> body)
        => (from display in Products.Acquired(
                IO.lift(() => {
                    hatch.CreateDisplayGeometry(pattern, scale, out Curve[] bounds, out Line[] lines, out Brep solid);
                    return (Bounds: bounds, Lines: lines, Solid: solid);
                }),
                static made => IO.lift(() => (Conversions.Rows<GeometryBase>(made.Bounds) + Optional<GeometryBase>(made.Solid).ToSeq()).Iter(static part => part.Dispose())))
            from bounds in Products.Many(() => display.Bounds)
            from solid in Products.Maybe(() => display.Solid)
            from value in body((bounds, toSeq(display.Lines), solid))
            select value).Bracket();

    // --- [DEFAULTS]

    public static IO<int> FromDefaults(RhinoDoc doc, string name)
        => Table.Find(doc, new ComponentRef<HatchPattern>.ByName(name))
            .Map(static live => live.Index)
            | @catch(static error => error.Filter<Fault<RhinoReason>>().Head is Fault<RhinoReason> fault && fault.Reason.Exists(static reason => reason == RhinoReason.Missing), error =>
                (from defaults in Products.Acquired(Products.Many(HatchPattern.GetDefaultHatchPatterns))
                 from held in IO.lift(defaults.Find(row => Table.Names.Equals(row.Name, name)).ToFin(error))
                 from added in Table.Put(doc, Some<ComponentRef<HatchPattern>>(new ComponentRef<HatchPattern>.ByName(held.Name)), Table.Copied(held).Edits)
                 select added.Index).Bracket());
}
