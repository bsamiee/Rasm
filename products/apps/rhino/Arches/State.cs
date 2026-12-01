using Rasm.Rhino.Document.Units;
using Rasm.Rhino.Persistence;

namespace Arches;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
internal sealed partial class ArchForm {
    public static readonly ArchForm Profile = new(nameof(Profile), static (tolerances, arch) => ArchGeometry.Profile(tolerances, arch).Map(static GeometryBase (profile) => profile));
    public static readonly ArchForm Body = new(nameof(Body), static (tolerances, arch) => ArchGeometry.Body(tolerances, arch).Map(static GeometryBase (body) => body));

    [UseDelegateFromConstructor]
    public partial IO<GeometryBase> Geometry(Tolerances tolerances, ArchState arch);
}

[ComplexValueObject]
[ValidationError<Fault<ArchReason>>]
internal sealed partial class Keystone {
    public double Width { get; }
    public double Projection { get; }

    public static Fin<Keystone> Validated(double width, double projection) =>
        TryCreate(width, projection, out Keystone? keystone, out Fault<ArchReason>? fault) ? keystone : fault;

    public static Keystone Flush { get; } = Create(1d, 0d);

    public Fin<Keystone> Scaled(double scale) => Validated(Width, Projection * scale);

    static partial void ValidateFactoryArguments(ref Fault<ArchReason>? validationError, ref double width, ref double projection) =>
        validationError = double.IsFinite(width) && width > 0d && double.IsFinite(projection) && projection >= 0d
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

    public static Fin<ArchBody> Validated(double ring, double depth, int voussoirs, Option<Keystone> keystone) =>
        TryCreate(ring, depth, voussoirs, keystone, out ArchBody? body, out Fault<ArchReason>? fault) ? body : fault;

    public Seq<double> Rings => Seq(Ring, Ring + Keystone.Map(static keystone => keystone.Projection).IfNone(0d));

    public Fin<ArchBody> Scaled(double ring, double depth) =>
        from keystone in Keystone.Traverse(held => held.Scaled(ring)).As()
        from body in Validated(Ring * ring, Depth * depth, Voussoirs, keystone)
        select body;

    static partial void ValidateFactoryArguments(ref Fault<ArchReason>? validationError, ref double ring, ref double depth, ref int voussoirs, ref Option<Keystone> keystone) {
        validationError = !double.IsFinite(ring) || ring <= 0d ? Fault.Of(ArchReason.RingOutside, ring)
            : !double.IsFinite(depth) || depth is 0d ? Fault.Of(ArchReason.DepthOutside, depth)
            : voussoirs < 1 ? Fault.Of(ArchReason.VoussoirsOutside, voussoirs)
            : null;
        voussoirs |= keystone.IsSome ? 1 : 0;
    }
}

internal sealed record ArchState(ArchChoice Choice, ArchSpan Span, double Rise, ArchForm Form, ArchBody Body) {

    // --- [DOCUMENTS]

    public static DictionaryCodec<ArchState> Codec { get; } = ArchivableDictionaries.Json<ArchState>(nameof(ArchState), version: 0);

    // --- [RISE]

    public double Rise { get => Nearest(field, 0d); init; } = Rise;

    public Fin<ArchState> Risen(Tolerances tolerances, double rise) =>
        Nearest(rise, tolerances.Absolute) switch {
            var nearest => Fault.Unless(nearest == rise, ArchReason.RiseOutside, (rise, nearest)).Map(_ => this with { Rise = rise }),
        };

    public Interval Reach(double margin) {
        double length = Span.Baseline.Length;
        Interval ratios = Choice.Construction.Ratios;
        (double least, double most) = (ratios.T0 * length, ratios.T1 * length);
        double inset = double.Min(margin, (most - least) / 2d);
        return new Interval(least + inset, most - inset);
    }

    private double Nearest(double rise, double margin) => Reach(margin) switch { var reach => double.CopySign(double.Clamp(double.Abs(rise), reach.T0, reach.T1), rise) };

    // --- [LINES]

    public ArchFrame Frame => Span.Frame switch {
        var frame => new(new Plane(frame.Origin, frame.XAxis, double.CopySign(1d, Rise) * frame.YAxis), Span.Baseline.Length),
    };

    public Intrados Intrados(Tolerances tolerances) =>
        Choice.Construction.Drawn(double.Abs(Nearest(Rise, tolerances.Absolute)) / Span.Baseline.Length);

    public Fin<ArchState> Fitted(Tolerances tolerances) =>
        Form == ArchForm.Body ? Intrados(tolerances).Fits(Span.Baseline.Length, Body.Rings).Map(_ => this) : this;

    // --- [TRANSFORMS]

    public Fin<ArchState> Transformed(Transform xform) {
        Plane frame = Span.Frame;
        Vector3d up = xform * frame.YAxis;
        return from span in ArchSpan.Validated(xform * Span.Start, xform * Span.End, Vector3d.CrossProduct(xform * frame.XAxis, up))
               let placed = span.Frame
               from body in Body.Scaled(up * placed.YAxis, xform * frame.ZAxis * placed.ZAxis)
               select this with { Span = span, Rise = Rise * (up * placed.YAxis), Body = body };
    }
}
