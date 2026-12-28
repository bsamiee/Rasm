using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using Rasm.Drafting;
using Rasm.Drafting.Annotation;
using Rasm.Drafting.Linework;
using Rasm.Drafting.Materials;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;

namespace Rasm.RhinoCommon.Documents.Tables;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class HatchPatterns : CurrentTable<HatchPattern> {
    private HatchPatterns() { }

    public static HatchPatterns Table { get; } = new();

    // --- [ROWS]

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

    protected internal override Func<HatchPattern, bool> InUse(RhinoDoc doc) {
        Lazy<HashSet<int>> used = new(() => UnusedRows.Used(doc, ModelComponentType.HatchPattern));
        return row => BuiltIn(row) || row.Index == doc.HatchPatterns.CurrentHatchPatternIndex || used.Value.Contains(row.Index);
    }

    internal static bool BuiltIn(HatchPattern row) {
        using HatchPattern solid = HatchPattern.Defaults.Solid;
        return string.Equals(row.Name, solid.Name, StringComparison.Ordinal);
    }

    public static IO<Unit> Export(string path, Seq<HatchPattern> patterns)
        => from validPath in IO.lift(() => Fault.Unless(!string.IsNullOrWhiteSpace(path), RhinoReason.Unqualified, path))
           from validRows in IO.lift(() => Fault.Unless(!patterns.IsEmpty, RhinoReason.Missing, path))
           from written in Calls.Accepted(() => HatchPattern.WriteToFile(path, patterns))
           select written;

    // --- [CONTENT]

    protected override Seq<(Func<HatchPattern, object?> Read, Func<HatchPattern, Step<HatchPattern>> Take)> Contents => [
        (static row => toSeq(Range(0, row.HatchLineCount)).Map(index => {
            using HatchLine line = row.HatchLineAt(index);
            return (line.Angle, line.BasePoint, line.Offset, toSeq(Range(0, line.DashCount)).Map(dash => line.DashAt(dash)).Strict());
        }).Strict(),
            static prior => Step.Write<HatchPattern>(row => Scopes.Acquired(IO.lift(() => toSeq(prior.HatchLines).Strict()))
                .Bind(lines => IO.lift(() => Fault.Unless(row.SetHatchLines(lines) == lines.Count, RhinoReason.Declined, lines.Count))).Bracket())),
        Texts(static row => row.GetUserStrings(), static row => row),
    ];

    // --- [STANDARD]

    public static string Name(LineGroup lines) => StyleSets.Sized("ISO 128-50", lines.Stroke(LineRole.Hatching).Width);

    public static string Name(SectionMaterial material, DrawingScale scale) => $"{material.Name} {scale}";

    public static RowSpec<HatchPattern> Standard(LineGroup lines) => Filled(Name(lines), lines.Hatching().Families, trueSize: false);

    public static Option<RowSpec<HatchPattern>> Standard(SectionMaterial material, StyleMetrics style)
        => material.Poche(style).Fill.Bind(fill => Standard(Name(material, style.Scale), fill));

    [Description("A tint as a solid pattern and lines as a hatch. A figure that spans a layer is no pattern")]
    public static Option<RowSpec<HatchPattern>> Standard(string name, HatchFill fill)
        => fill switch {
            HatchFill.Tinted => Some(Filled(name, [], trueSize: false)),
            HatchFill.Lined lined => Some(Filled(name, lined.Families, lined.TrueSize)),
            HatchFill.Spanning => None,
        };

    private static RowSpec<HatchPattern> Filled(string name, Seq<LineFamily> families, bool trueSize)
        => new(name, [Step.Write<HatchPattern>(pattern =>
            (from lines in families.MapM(family => use(() => {
                 HatchLine line = new() {
                     Angle = family.Angle.Radians.ToDouble(),
                     BasePoint = new Point2d(family.Origin.X.Millimeters.ToDouble(), family.Origin.Y.Millimeters.ToDouble()),
                     Offset = new Vector2d(family.Step.Along.Millimeters.ToDouble(), family.Step.Across.Millimeters.ToDouble()),
                 };
                 line.SetDashes(family.Dashes.Map(static dash => dash.Millimeters.ToDouble()));
                 return line;
             }))
             from stated in IO.lift(() => {
                 (pattern.FillType, pattern.PatternUnitSystem, pattern.AlwaysModelDistances, pattern.Description) =
                     (families.IsEmpty ? HatchPatternFillType.Solid : HatchPatternFillType.Lines, UnitSystem.Millimeters, trueSize, "");
                 pattern.DeleteAllUserStrings();
             })
             from lined in IO.lift(() => Fault.Unless(pattern.SetHatchLines(lines) == lines.Count, RhinoReason.Declined, nameof(HatchPattern.SetHatchLines)))
             select lined).Bracket())]);

    public static IO<int> FromDefaults(RhinoDoc doc, string name)
        => IO.lift(() => Optional(doc.HatchPatterns.FindName(name)).Filter(static live => !live.IsDeleted))
            .Bind(found => found.Match(
                Some: static live => IO.pure(live.Index),
                None: () =>
                    (from defaults in Scopes.Acquired(Calls.Many(HatchPattern.GetDefaultHatchPatterns))
                     from held in IO.lift(defaults.Find(row => Table.Names.Equals(row.Name, name)).ToFin(Fault.Of(RhinoReason.Missing, name)))
                     from added in Table.Put(doc, held.Name, Table.Copied(held).Edits)
                     select added.Index).Bracket()))
            .OnMainThread;

    // --- [PREVIEW]

    public static IO<Seq<(Vector2 From, Vector2 To)>> Preview(HatchPattern pattern, UnitsNet.Angle angle, Size pixels)
        => IO.lift(() => Fault.Unless(pixels is { Width: > 0, Height: > 0 }, RhinoReason.OutOfRange, pixels)
            .Map(_ => toSeq(pattern.CreatePreviewGeometry(pixels.Width, pixels.Height, angle.Radians.ToDouble()))
                .Map(static line => (From: new Vector2((float)line.FromX, (float)-line.FromY), To: new Vector2((float)line.ToX, (float)-line.ToY)))
                .Strict())).OnMainThread;

    public static IO<T> Displayed<T>(Hatch hatch, HatchPattern pattern, double scale, Func<(Seq<Curve> Bounds, Seq<Line> Lines, Option<Brep> Solid), IO<T>> body)
        => (from valid in IO.lift(() => Fault.Unless(scale is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, scale))
            from display in Scopes.Captured(
                () => {
                    hatch.CreateDisplayGeometry(pattern, scale, out Curve[] bounds, out Line[] lines, out Brep solid);
                    return (Bounds: bounds, Lines: lines, Solid: solid);
                },
                static made => Conversions.Rows<GeometryBase>(made.Bounds) + Optional<GeometryBase>(made.Solid).ToSeq())
            from bounds in Calls.Many(() => display.Bounds ?? [], minimum: 0)
            from solid in Calls.Maybe(() => display.Solid)
            from value in body((bounds, toSeq(display.Lines ?? []), solid))
            select value).Bracket().OnMainThread;
}
