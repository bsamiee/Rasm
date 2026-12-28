using System.ComponentModel;
using System.Text.Json.Serialization;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Arches.Placement;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Arcade(int Bays = 1) {
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)]
    public Seq<double> Piers { get; init; }
    public Option<ArcadeRail> Rail { get; init; }

    [Description("Over a pier too narrow for the rings beside it, one stone at the foot serves both")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)]
    public bool SharesSpringers { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)]
    public Seq<Option<Arch>> Own { get; init; }

    [JsonIgnore]
    public int Lead => toSeq(Range(0, Bays)).Find(bay => OwnAt(bay).IsNone).IfNone(0);

    [Description("Arches of the row altered on their own")]
    internal Seq<int> Altered => toSeq(Range(0, Bays)).Filter(bay => OwnAt(bay).IsSome).Strict();

    internal Seq<Option<double>> Widths => toSeq(Range(0, Bays)).Map(bay => OwnAt(bay).Map(static own => own.Length)).Strict();

    public Option<Arch> OwnAt(int bay) => Own.At(bay).Flatten();

    [Description("Where each arch of the row stands. Along a curve, those without a width of their own can take what the others leave of it")]
    public Fin<Seq<ArchSpan>> Spans(Arch arch, bool filling = false) {
        return from valid in Fault.Unless(Bays > 0, ArchReason.NoArch, Bays)
               from bounded in Fault.Unless(Bays <= arch.RowCapacity, ArchReason.TooManyArches, Bays)
               let piers = arch.Piers
               from finite in Fault.Unless(piers.ForAll(static pier => pier is >= 0d and < double.PositiveInfinity), ArchReason.PierUnmeasured, piers)
               from spans in Rail.Match(
                   Some: rail => rail.Bays(filling ? Widths : Widths.Map(width => width || Some(arch.Length)).Strict(), piers).Bind(Along),
                   None: () => Straight(arch, Widths.Map(width => width.IfNone(arch.Length)).Strict(), piers))
               select spans;

        Fin<Seq<ArchSpan>> Along(Seq<Line> chords) => arch.Span.Along(chords[Lead]).Bind(lead => chords.Traverse(lead.Along).As());
    }

    private Fin<Seq<ArchSpan>> Straight(Arch arch, Seq<double> widths, Seq<double> piers) {
        Seq<double> starts = widths.Init.Zip(piers, static (width, pier) => width + pier).Scan(0d, static (at, pitch) => at + pitch).Strict();
        Seq<(double Left, double Right)> feetAt = widths.Map((width, index) => {
            Arch bay = OwnAt(index).IfNone(arch);
            double ramp = bay.Shape.Slope * width;
            double turn = double.CopySign(1d, bay.Shape.Rise);
            return (turn * double.Max(0d, -ramp), turn * double.Max(0d, ramp));
        }).Strict();
        Seq<double> heights = feetAt.Zip(feetAt.Tail).Scan(0d, static (height, pair) => height + pair.First.Right - pair.Second.Left).Strict();
        Seq<Point3d> feet = starts.Zip(heights, (along, up) => arch.Span.Start + arch.Span.Frame.XAxis * (along - starts[Lead])
            + arch.Span.Frame.YAxis * (up - heights[Lead]));
        return widths.Zip(feet).Traverse(bay => {
            Point3d start = bay.Second;
            return ArchSpan.Validated(start, start + arch.Span.Frame.XAxis * bay.First, arch.Span.Normal);
        }).As();
    }
}

[ValueObject<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
internal sealed partial class ArcadeRail {
    public static Fin<ArcadeRail> Of(Curve curve)
        => Fault.Unless(curve.IsValid, RhinoReason.Invalid, curve.ObjectType).Bind(_ =>
            Conversions.Present(curve.ToJSON(new SerializationOptions())).Map(Create).ToFin(Fault.Of(RhinoReason.Unwritable, curve.ObjectType)));

    internal Fin<T> Read<T>(Func<Curve, Fin<T>> read) {
        using CommonObject? decoded = CommonObject.FromJSON(_value);
        return decoded is Curve { IsValid: true } curve ? read(curve) : Fault.Of(RhinoReason.Unreadable, nameof(ArcadeRail));
    }

    public Fin<ArcadeRail> Moved(Transform motion)
        => Read(curve => Fault.Unless(curve.Transform(motion), RhinoReason.Declined, motion).Bind(_ => Of(curve)));

    internal Fin<Seq<Line>> Bays(Seq<Option<double>> widths, Seq<double> piers)
        => Read(curve => new CurveBays(widths, piers).On(curve).MapFail(inner => Fault.Of(ArchReason.CurveShort, widths.Count, inner: inner)));
}
