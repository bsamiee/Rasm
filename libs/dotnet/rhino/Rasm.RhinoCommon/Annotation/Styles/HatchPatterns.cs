using System.Drawing;
using System.Numerics;
using Rasm.Drafting;
using Rasm.RhinoCommon.Document;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Document.Tables;
using Rasm.RhinoCommon.Persistence;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Annotation.Styles;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class HatchPatterns {

    // --- [ROWS]

    public static TableKind<HatchPattern> Kind { get; } = new(
        static doc => doc.HatchPatterns,
        static () => new HatchPattern(),
        static live => new HatchPattern(live),
        static (doc, row) => doc.HatchPatterns.Add(row),
        static (doc, row, index) => doc.HatchPatterns.Modify(row, index, quiet: true),
        static doc => doc.HatchPatterns.GetUnusedHatchPatternName()) {
        InUse = static doc => {
            HashSet<int> sectioned = toHashSet(SectionStyles.Kind.Live(doc).Map(static style => style.HatchIndex));
            return row => row.InUse || row.Index == doc.HatchPatterns.CurrentHatchPatternIndex || sectioned.Contains(row.Index);
        },
        Unchanged = Some<Func<HatchPattern, HatchPattern, bool>>(static (live, staged) => StyleTables.Same(live, staged, static pattern =>
            (pattern.FillType, pattern.PatternUnitSystem, pattern.AlwaysModelDistances, pattern.Description, UserStrings.Of(pattern.GetUserStrings()), Lines(pattern)))),
    };

    private static Seq<(double Angle, Point2d BasePoint, Vector2d Offset, Seq<double> Dashes)> Lines(HatchPattern pattern)
        => toSeq(pattern.HatchLines).Map(static row => {
            using HatchLine line = row;
            return (line.Angle, line.BasePoint, line.Offset, toSeq(line.GetDashes).Strict());
        }).Strict();

    // --- [STANDARD]

    public static string Name(LineGroup lines) => StyleTables.Sized("ISO 128-50", lines.Width(LineRole.Hatching.Weight));

    public static RowSpec<HatchPattern> Standard(LineGroup lines)
        => new(Name(lines), [Rows.Write<HatchPattern>(pattern =>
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

    // --- [DEFAULTS]

    public static IO<int> FromDefaults(RhinoDoc doc, string name)
        => Rows.Find(doc.HatchPatterns, name)
            .Map(static live => live.Index)
            | @catch(static error => error.Filter<Fault<RhinoReason>>().Head is Fault<RhinoReason> fault && fault.Reason == RhinoReason.Missing, error =>
                (from defaults in Products.Acquired(Products.Many(HatchPattern.GetDefaultHatchPatterns))
                 from held in IO.lift(defaults.Find(row => Kind.Names.Equals(row.Name, name)).ToFin(error))
                 from added in Rows.Add(doc, Kind, Some(held.Name), StyleTables.Copied(Kind, held).Edits)
                 select added.Index).Bracket());

    // --- [FILES]

    public static IO<Seq<RowSpec<HatchPattern>>> ReadFile(InputPath path)
        => Products.Acquired(Products.Many(() => HatchPattern.ReadFromFile(path, quiet: true))).Map(static rows => rows.Map(static row => StyleTables.Copied(Kind, row)).Strict());

    public static IO<Committed<RowChanges<ComponentIdentity>>> Import(RhinoDoc doc, InputPath path, string name, RedrawPolicy redraw)
        => ReadFile(path).Bind(rows => StyleTables.Reconcile(doc, new StyleSpec { HatchPatterns = rows }, name, redraw)).Bracket();

    // --- [CURRENT]

    public static IO<Unit> SetCurrent(RhinoDoc doc, ComponentRef<HatchPattern> address)
        => Rows.Find(doc.HatchPatterns, address).Bind(live => unless(doc.HatchPatterns.CurrentHatchPatternIndex == live.Index, IO.lift(() => { doc.HatchPatterns.CurrentHatchPatternIndex = live.Index; })).As());
}
