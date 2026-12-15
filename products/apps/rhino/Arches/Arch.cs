using System.Text.Json.Serialization;
using Arches.Masonry;
using Arches.Profiles;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;

namespace Arches;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
internal sealed partial class ArchForm {
    public static readonly ArchForm Profile = new(nameof(Profile));
    public static readonly ArchForm Body = new(nameof(Body));
}

[ComplexValueObject]
[ValidationError<Fault<ArchReason>>]
internal sealed partial class ArchSpan {
    public Point3d Start { get; }
    public Point3d End { get; }
    public Vector3d Normal { get; }

    public Line Baseline => new(Start, End);

    public Plane Frame => Facing(1d);

    public Plane Facing(double rise) => Framed(Start, End, double.CopySign(1d, rise) * Normal);

    public double Rise(Point3d cursor) => (cursor - Frame.Origin) * Frame.YAxis;

    public static Fin<ArchSpan> Validated(Point3d start, Point3d end, Vector3d normal)
        => TryCreate(start, end, normal, out ArchSpan? span, out Fault<ArchReason>? fault) ? span : fault;

    static partial void ValidateFactoryArguments(ref Fault<ArchReason>? validationError, ref Point3d start, ref Point3d end, ref Vector3d normal)
        => (validationError, normal) = Framed(start, end, normal) switch {
            { IsValid: true } frame => (null, frame.ZAxis),
            _ => (Fault.Of(ArchReason.Degenerate, (start, end, normal)), normal),
        };

    private static Plane Framed(Point3d start, Point3d end, Vector3d normal) => new(new Line(start, end).PointAt(0.5), end - start, Vector3d.CrossProduct(normal, end - start));
}

internal sealed record Arch(ArchShape Shape, ArchSpan Span, double Rise, ArchForm Form, ArchBody Body) : IDomains<Arch> {

    // --- [LIMITS]

    public static Seq<DomainRule<Arch>> Domains { get; } = [
        DomainRule.Of(static (Arch arch) => arch.Rise, static arch => arch.Rise switch {
            < 0d => Scale.Length.Within(-arch.Rises.T1, -arch.Rises.T0),
            _ => Scale.Length.Within(arch.Rises.T0, arch.Rises.T1),
        }),
    ];

    public double Rise { get => Nearest(field, Rises); init; } = Rise;

    [JsonIgnore]
    public double Length => Span.Baseline.Length;

    [JsonIgnore]
    public Interval Rises => new(Shape.Profile.RiseRatios.T0 * Length, double.Min(Shape.Profile.RiseRatios.T1 * Length, double.MaxValue));

    public Fin<Arch> Risen(Tolerances tolerances, double rise)
        => Nearest(rise, new Interval(double.Min(Rises.T0 + tolerances.Absolute, Rises.Mid), double.Max(Rises.T1 - tolerances.Absolute, Rises.Mid))) switch {
            var nearest when nearest == rise => this with { Rise = rise },
            var nearest => Fault.Of(ArchReason.RiseOutside, (rise, nearest)),
        };

    private static double Nearest(double rise, Interval rises) => double.CopySign(double.Clamp(double.Abs(rise), rises.T0, rises.T1), rise);

    // --- [LINES]

    [JsonIgnore]
    public Fin<ArchLine> Line => Shape.Profile.Line(double.Abs(Rise) / Length);

    [JsonIgnore]
    public Plane Facing => Span.Facing(Rise);

    [JsonIgnore]
    public Ray3d Upright => new(Facing.Origin, Span.Frame.YAxis);

    [JsonIgnore]
    public Ray3d Crown => new(Facing.PointAt(0d, double.Abs(Rise)), Facing.YAxis);

    [JsonIgnore]
    public Ray3d Extrados => new(Crown.Position + Facing.YAxis * Body.Ring, Facing.YAxis);

    [JsonIgnore]
    public Ray3d Outward => new(Crown.Position, Span.Frame.ZAxis);

    // --- [MOTION]

    public Fin<Arch> Moved(FrameChange change)
        => from span in ArchSpan.Validated(
               change.Frame.Origin - change.Frame.XAxis * (Length * change.Scale.X / 2d),
               change.Frame.Origin + change.Frame.XAxis * (Length * change.Scale.X / 2d),
               change.Frame.ZAxis)
           from keystone in Body.Keystone.Traverse(stone => Keystone.Validated(stone.Width, stone.Projection * change.Scale.Y)).As()
           from body in ArchBody.Validated(Body.Ring * change.Scale.Y, Body.Depth * change.Scale.Z, Body.Voussoirs, keystone)
           select this with { Span = span, Rise = Rise * change.Scale.Y, Body = body };

    // --- [DOCUMENTS]

    public static CustomObjectDefinition<Arch> Definition { get; } = new(
        DictionaryCodec<Arch>.Json(nameof(Arch), version: 1),
        static (conditions, arch) => new ArchGeometry().Run(conditions, arch).Bind(static made => made.Only),
        static (arch, motion) => FrameChange.Of(arch.Span.Frame, motion).MapFail(inner => Fault.Of(ArchReason.Degenerate, motion, inner: inner)).Bind(arch.Moved)) {
        Shell = static geometry => geometry switch {
            Curve curve => new ArchCurveObject(curve),
            Brep brep => new ArchSolidObject(brep),
            _ => Fault.Of(RhinoReason.Unsupported, geometry.ObjectType),
        },
        Morphed = Some<Func<Arch, SpaceMorph, Fin<Arch>>>(static (arch, morph) =>
            FrameChange.Of(arch.Span.Frame, morph, morph.Tolerance).MapFail(inner => Fault.Of(ArchReason.Degenerate, morph, inner: inner)).Bind(arch.Moved)),
        Description = Some(("arch", "arches")),
    };
}
