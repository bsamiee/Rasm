using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.Objects;
using Rasm.RhinoCommon.Persistence;

namespace Arches;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
internal sealed partial class ArchForm {
    public static readonly ArchForm Profile = new(nameof(Profile), static (tolerances, arch) => arch.Intrados(tolerances).Whole(tolerances, arch.Frame).Map(static GeometryBase (profile) => profile));
    public static readonly ArchForm Body = new(nameof(Body), static (tolerances, arch) => ArchGeometry.Body(tolerances, arch).Map(static GeometryBase (body) => body));

    [UseDelegateFromConstructor]
    public partial IO<GeometryBase> Geometry(Tolerances tolerances, ArchState arch);
}

[ComplexValueObject]
[ValidationError<Fault<ArchReason>>]
internal sealed partial class Keystone {
    public double Width { get; }
    public double Projection { get; }

    public static Fin<Keystone> Validated(double width, double projection)
        => TryCreate(width, projection, out Keystone? keystone, out Fault<ArchReason>? fault) ? keystone : fault;

    static partial void ValidateFactoryArguments(ref Fault<ArchReason>? validationError, ref double width, ref double projection)
        => validationError = (width, projection) is ( > 0d and < double.PositiveInfinity, >= 0d and < double.PositiveInfinity)
            ? null
            : Fault.Of(ArchReason.KeystoneOutside, (width, projection));
}

[ComplexValueObject]
[ValidationError<Fault<ArchReason>>]
internal sealed partial class ArchBody {
    public double Ring { get; }
    public double Depth { get; }
    public int Voussoirs { get; }
    public Option<Keystone> Keystone { get; }

    public static ArchBody Proportioned(double span) => new(span / 12d, span / 4d, 13, None);

    public static Fin<ArchBody> Validated(double ring, double depth, int voussoirs, Option<Keystone> keystone)
        => TryCreate(ring, depth, voussoirs, keystone, out ArchBody? body, out Fault<ArchReason>? fault) ? body : fault;

    public Option<double> CrownRing => Keystone.Map(stone => Ring + stone.Projection).Filter(raised => raised > Ring);

    static partial void ValidateFactoryArguments(ref Fault<ArchReason>? validationError, ref double ring, ref double depth, ref int voussoirs, ref Option<Keystone> keystone) {
        validationError = (ring, depth, voussoirs) switch {
            (not (> 0d and < double.PositiveInfinity), _, _) => Fault.Of(ArchReason.RingOutside, ring),
            (_, 0d or not (> double.NegativeInfinity and < double.PositiveInfinity), _) => Fault.Of(ArchReason.DepthOutside, depth),
            (_, _, < 1) => Fault.Of(ArchReason.VoussoirsOutside, voussoirs),
            _ => null,
        };
        voussoirs |= keystone.Count();
    }
}

internal sealed record ArchState(ArchChoice Choice, ArchSpan Span, double Rise, ArchForm Form, ArchBody Body) {

    // --- [DOCUMENTS]

    public static ObjectDefinition<ArchState> Definition { get; } =
        new(ArchivableDictionaries.Json<ArchState>(nameof(ArchState), version: 1), static (tolerances, arch) => arch.Form.Geometry(tolerances, arch), static (arch, xform) =>
            from frame in Fin.Succ(arch.Span.Frame)
            let up = xform * frame.YAxis
            from span in ArchSpan.Validated(xform * arch.Span.Start, xform * arch.Span.End, Vector3d.CrossProduct(xform * frame.XAxis, up))
            let placed = span.Frame
            let scale = up * placed.YAxis
            from keystone in arch.Body.Keystone.Traverse(held => Keystone.Validated(held.Width, held.Projection * scale)).As()
            from body in ArchBody.Validated(arch.Body.Ring * scale, arch.Body.Depth * (xform * frame.ZAxis * placed.ZAxis), arch.Body.Voussoirs, keystone)
            select arch with { Span = span, Rise = arch.Rise * scale, Body = body }) {
            Shell = static geometry => geometry switch {
                Curve curve => new ArchProfile(curve),
                Brep brep => new ArchSolid(brep),
                _ => Fault.Of(RhinoReason.Unsupported, geometry.ObjectType),
            },
            Description = Some(("arch", "arches")),
        };

    // --- [RISE]

    public double Rise { get => Nearest(field, 0d); init; } = Rise;

    public Fin<ArchState> Risen(Tolerances tolerances, double rise)
        => Nearest(rise, tolerances.Absolute) is var nearest && nearest == rise ? this with { Rise = rise } : Fault.Of(ArchReason.RiseOutside, (rise, nearest));

    public Interval Rises(double margin) {
        double length = Span.Baseline.Length;
        Interval ratios = Choice.Construction.RiseRatios;
        Interval rises = new(ratios.T0 * length, double.Min(ratios.T1 * length, double.MaxValue));
        return new Interval(double.Min(rises.T0 + margin, rises.Mid), double.Max(rises.T1 - margin, rises.Mid));
    }

    private double Nearest(double rise, double margin) => Rises(margin) switch { var rises => double.CopySign(double.Clamp(double.Abs(rise), rises.T0, rises.T1), rise) };

    // --- [LINES]

    public ArchFrame Frame => Span.Frame switch {
        var frame => new(new Plane(frame.Origin, frame.XAxis, double.CopySign(1d, Rise) * frame.YAxis), Span.Baseline.Length),
    };

    public Intrados Intrados(Tolerances tolerances)
        => Choice.Construction.Drawn(double.Abs(Nearest(Rise, tolerances.Absolute)) / Span.Baseline.Length);
}
