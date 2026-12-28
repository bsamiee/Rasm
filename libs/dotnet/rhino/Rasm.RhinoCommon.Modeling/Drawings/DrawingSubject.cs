using System.Collections.Generic;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Modeling.Drawings;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SectionHatch(int PatternIndex, double Rotation, double Scale) {
    public static Option<SectionHatch> From(SectionStyle style)
        => Conversions.Present(style.HatchIndex).Map(index => new SectionHatch(index, style.HatchRotationRadians, style.HatchScale));
}

public sealed record DrawingSubject(GeometryBase Geometry) {
    public string Name { get; init; } = "";

    public Transform Xform { get; init; } = Transform.Identity;

    public Seq<Plane> Clips { get; init; }

    public bool OccludingSections { get; init; }

    public Option<SectionHatch> Hatch { get; init; }

    internal BoundingBox Bounds => Geometry.GetBoundingBox(Xform);

    public static Seq<Plane> ClipsOf(ClippingPlaneSurface surface)
        => (surface.Plane, surface.PlaneDepthEnabled) switch {
            (var shown, true) => [new Plane(shown.Origin, shown.YAxis, shown.XAxis), shown with { Origin = shown.Origin + surface.PlaneDepth * shown.Normal }],
            (var shown, false) => [new Plane(shown.Origin, shown.YAxis, shown.XAxis)],
        };

    internal static Fin<Unit> Valid(Seq<DrawingSubject> subjects)
        => Calls.Each(subjects, static (subject, index) =>
            from placed in Fault.Unless(subject.Xform.IsAffine && subject.Xform.TryGetInverse(out _), RhinoReason.Invalid, subject.Xform, index)
            from clipped in Calls.Each(subject.Clips, (clip, _) => Fault.Unless(clip.IsValid, RhinoReason.Invalid, clip, index))
            select unit).Map(static _ => unit);

    // --- [REVISIONS]

    internal static Seq<Option<int>> Matched(Seq<DrawingSubject> drawn, Seq<DrawingSubject> wanted) {
        FrozenDictionary<(DrawingSubject Subject, int Copy), int> held = Copies(drawn).ToFrozenDictionary(static row => (row.Subject, row.Copy), static row => row.Index);
        return toSeq(Copies(wanted).OrderBy(static row => row.Index))
            .Map(row => Conversions.Present(held.TryGetValue((row.Subject, row.Copy), out int index), index)).Strict();
    }

    private static IEnumerable<(DrawingSubject Subject, int Copy, int Index)> Copies(Seq<DrawingSubject> subjects)
        => subjects.Index().GroupBy(static row => row.Item)
            .SelectMany(static same => same.Select(static (row, copy) => (Subject: row.Item, Copy: copy, row.Index)));
}
