using System.Drawing;
using System.Numerics;
using Rasm.Drafting.Linework;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino;
using Rhino.Display;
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

    protected override Func<HatchPattern, bool> InUse(RhinoDoc doc) {
        Func<HatchPattern, bool> styled = SectionStyles.Uses<HatchPattern>(doc, static style => style.HatchIndex);
        return row => row.InUse || row.Index == doc.HatchPatterns.CurrentHatchPatternIndex || styled(row);
    }

    public static IO<Unit> Rename(RhinoDoc doc, ComponentRef<HatchPattern> address, string name)
        => Commits.Commit(doc, nameof(Rename),
            from valid in IO.lift(() => Fault.Unless(ModelComponent.IsValidComponentName(name), RhinoReason.Unqualified, name))
            from row in Table.Find(doc, address)
            from renamed in Calls.Accepted(() => doc.HatchPatterns.Rename(row, name))
            select renamed,
            new Redraw.Silent()).Map(static _ => unit).OnMainThread;

    public static IO<Unit> Export(string path, Seq<HatchPattern> patterns)
        => from validPath in IO.lift(() => Fault.Unless(!string.IsNullOrWhiteSpace(path), RhinoReason.Unqualified, path))
           from validRows in IO.lift(() => Fault.Unless(!patterns.IsEmpty, RhinoReason.Missing, path))
           from written in Calls.Accepted(() => HatchPattern.WriteToFile(path, patterns))
           select written;

    // --- [STANDARD]

    public static string Name(LineGroup lines) => StyleSets.Sized("ISO 128-50", lines.Stroke(LineRole.Hatching).Width);

    public static RowSpec<HatchPattern> Standard(LineGroup lines)
        => new(Name(lines), [Step.Write<HatchPattern>(pattern =>
            (from hatch in IO.pure(lines.Hatching)
             from line in use(() => new HatchLine { Angle = hatch.Angle.Radians.ToDouble(), Offset = new Vector2d(0d, hatch.Spacing.Millimeters.ToDouble()) })
             from stated in IO.lift(() => {
                 (pattern.FillType, pattern.PatternUnitSystem, pattern.AlwaysModelDistances, pattern.Description) = (HatchPatternFillType.Lines, UnitSystem.Millimeters, false, "");
                 pattern.DeleteAllUserStrings();
             })
             from lined in IO.lift(Fault.Unless(pattern.SetHatchLines([line]) is 1, RhinoReason.Declined, nameof(HatchPattern.SetHatchLines)))
             select lined).Bracket())]);

    // --- [PREVIEW]

    public static IO<Seq<(Vector2 From, Vector2 To)>> Preview(HatchPattern pattern, UnitsNet.Angle angle, Size pixels)
        => IO.lift(() => Fault.Unless(pixels is { Width: > 0, Height: > 0 }, RhinoReason.OutOfRange, pixels)
            .Map(_ => toSeq(pattern.CreatePreviewGeometry(pixels.Width, pixels.Height, angle.Radians.ToDouble()))
                .Map(static line => (From: new Vector2((float)line.FromX, (float)-line.FromY), To: new Vector2((float)line.ToX, (float)-line.ToY)))
                .Strict())).OnMainThread;

    public static IO<T> Displayed<T>(Hatch hatch, HatchPattern pattern, double scale, Func<(Seq<Curve> Bounds, Seq<Line> Lines, Option<Brep> Solid), IO<T>> body)
        => (from valid in IO.lift(() => Fault.Unless(scale is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, scale))
            from display in Scopes.Acquired(
                IO.lift(() => {
                    hatch.CreateDisplayGeometry(pattern, scale, out Curve[] bounds, out Line[] lines, out Brep solid);
                    return (Bounds: bounds, Lines: lines, Solid: solid);
                }),
                static made => IO.lift(() => Calls.Disposed(Conversions.Rows<GeometryBase>(made.Bounds) + Optional<GeometryBase>(made.Solid).ToSeq())))
            from bounds in Calls.Many(() => display.Bounds ?? [], minimum: 0)
            from solid in Calls.Maybe(() => display.Solid)
            from value in body((bounds, toSeq(display.Lines ?? []), solid))
            select value).Bracket().OnMainThread;

    // --- [DEFAULTS]

    public static IO<int> FromDefaults(RhinoDoc doc, string name)
        => IO.lift(() => Optional(doc.HatchPatterns.FindName(name)).Filter(static live => !live.IsDeleted))
            .Bind(found => found.Match(
                Some: static live => IO.pure(live.Index),
                None: () =>
                    (from defaults in Scopes.Acquired(Calls.Many(HatchPattern.GetDefaultHatchPatterns))
                     from held in IO.lift(defaults.Find(row => Table.Names.Equals(row.Name, name)).ToFin(Fault.Of(RhinoReason.Missing, name)))
                     from added in Table.Put(doc, Some<ComponentRef<HatchPattern>>(new ComponentRef<HatchPattern>.ByName(held.Name)), Table.Copied(held).Edits)
                     select added.Index).Bracket()))
            .OnMainThread;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Hatches {
    public static IO<Hatch> Create(Rhino.Geometry.Plane plane, Curve outerLoop, Seq<Curve> innerLoops, int patternIndex, double rotationRadians, double scale)
        => IO.lift(() => Fault.Unless(plane.IsValid && scale is > 0d and < double.PositiveInfinity, RhinoReason.Invalid, (plane, scale)))
            .Bind(_ => Scopes.Acquired(Calls.Of(() => Hatch.Create(plane, outerLoop, innerLoops, patternIndex, rotationRadians, scale))))
            .OnMainThread;

    public static IO<Seq<Hatch>> Create(Seq<Curve> curves, int patternIndex, double rotationRadians, double scale, double tolerance)
        => IO.lift(() => Fault.Unless(!curves.IsEmpty && scale is > 0d and < double.PositiveInfinity && tolerance is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, (scale, tolerance)))
            .Bind(_ => Scopes.Acquired(Calls.Many(() => Hatch.Create(curves, patternIndex, rotationRadians, scale, tolerance))))
            .OnMainThread;

    public static IO<Hatch> CreateFromBrep(Brep brep, int faceIndex, int patternIndex, double rotationRadians, double scale, Point3d basePoint)
        => IO.lift(() => Fault.Unless(faceIndex >= 0 && faceIndex < brep.Faces.Count && scale is > 0d and < double.PositiveInfinity && basePoint.IsValid,
                RhinoReason.OutOfRange, (faceIndex, scale, basePoint)))
            .Bind(_ => Scopes.Acquired(Calls.Of(() => Hatch.CreateFromBrep(brep, faceIndex, patternIndex, rotationRadians, scale, basePoint))))
            .OnMainThread;

    public static IO<Seq<Curve>> Curves2d(Hatch hatch, bool outer = true)
        => Scopes.Acquired(Calls.Many(() => hatch.Get2dCurves(outer), minimum: 0)).OnMainThread;

    public static IO<Seq<Curve>> Curves3d(Hatch hatch, bool outer = true)
        => Scopes.Acquired(Calls.Many(() => hatch.Get3dCurves(outer), minimum: 0)).OnMainThread;

    public static IO<Option<ColorGradient>> GradientFill(Hatch hatch)
        => IO.lift(() => Optional(hatch.GetGradientFill())).OnMainThread;

    public static IO<Unit> SetGradientFill(Hatch hatch, ColorGradient fill)
        => IO.lift(() => hatch.SetGradientFill(fill)).OnMainThread;

    public static IO<Brep> ToBrep(Hatch hatch)
        => Scopes.Acquired(Calls.Of(hatch.ToBrep)).OnMainThread;
}
