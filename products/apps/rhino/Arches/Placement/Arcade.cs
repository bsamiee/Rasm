using System.Text.Json.Serialization;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Arches.Placement;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Arcade(int Bays = 1) {
    public Option<ArcadeRail> Rail { get; init; }

    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)]
    public Seq<double> Piers { get; init; }

    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)]
    public bool SharesSpringers { get; init; }

    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)]
    public Seq<Option<Arch>> Own { get; init; }

    [JsonIgnore]
    public int Lead => Own.TakeWhile(static own => own.IsSome).Count switch { var leading when leading < Bays => leading, _ => 0 };

    internal Seq<int> Altered => toSeq(Range(0, int.Min(Bays, Own.Count))).Filter(bay => Own[bay].IsSome).Strict();

    public Option<Arch> OwnAt(int bay) => Own.At(bay).Flatten();

    public Fin<Seq<ArchSpan>> Spans(Arch arch, bool filling = false) {
        return from valid in Fault.Unless(Bays > 0, ArchReason.NoArch, Bays)
               from bounded in Fault.Unless(Bays <= arch.RowCapacity, ArchReason.TooManyArches, Bays)
               let piers = arch.Piers
               from finite in Fault.Unless(piers.ForAll(static pier => pier is >= 0d and < double.PositiveInfinity), ArchReason.PierUnmeasured, piers)
               let bays = toSeq(Range(0, Bays)).Map(OwnAt)
               let fallback = filling ? Option<Arch>.None : Some(arch)
               from spans in Rail.Match(
                   Some: rail => rail.Bays(bays.Map(bay => (bay || fallback).Map(static own => own.Length)).Strict(), piers).Bind(Along),
                   None: () => Straight(arch, bays.Map(bay => bay.IfNone(arch)).Strict(), piers))
               select spans;

        Fin<Seq<ArchSpan>> Along(Seq<Line> chords)
            => chords.At(Lead).ToFin(Fault.Of(ArchReason.NoArch, Bays)).Bind(arch.Span.Along).Bind(lead => chords.Traverse(lead.Along).As());
    }

    private Fin<Seq<ArchSpan>> Straight(Arch arch, Seq<Arch> bays, Seq<double> piers) {
        static double Height(Arch bay, double ramp) => double.CopySign(double.Max(0d, ramp), bay.Shape.Rise);
        Seq<(double Along, double Up)> feet = bays.Zip(bays.Tail).Zip(piers, static (pair, pier) =>
            (Pitch: pair.First.Length + pier, Right: Height(pair.First, pair.First.Ramp), Left: Height(pair.Second, -pair.Second.Ramp)))
            .Scan((Along: 0d, Up: 0d), static (at, gap) => (at.Along + gap.Pitch, at.Up + gap.Right - gap.Left)).Strict();
        (double along, double up) = feet[Lead];
        Plane frame = arch.Span.Frame;
        return bays.Zip(feet, (bay, foot) => {
            Point3d start = arch.Span.Start + frame.XAxis * (foot.Along - along) + frame.YAxis * (foot.Up - up);
            return ArchSpan.Validated(start, start + frame.XAxis * bay.Length, arch.Span.Normal);
        }).Traverse(identity).As();
    }
}

[ValueObject<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
internal sealed partial class ArcadeRail {
    public static Fin<ArcadeRail> Of(Curve curve)
        => Fault.Unless(curve.IsValid, RhinoReason.Invalid, curve.ObjectType).Bind(_ =>
            Conversions.Present(curve.ToJSON(new SerializationOptions())).Map(Create).ToFin(Fault.Of(RhinoReason.Unwritable, curve.ObjectType)));

    public Fin<ArcadeRail> Moved(Transform motion)
        => Read(curve => Fault.Unless(curve.Transform(motion), RhinoReason.Declined, motion).Bind(_ => Of(curve)));

    internal Fin<Seq<Line>> Bays(Seq<Option<double>> widths, Seq<double> piers)
        => Read(curve => new CurveBays(widths, piers).On(curve).MapFail(inner => Fault.Of(ArchReason.CurveShort, widths.Count, inner: inner)));

    internal Fin<T> Read<T>(Func<Curve, Fin<T>> read) {
        using CommonObject? decoded = CommonObject.FromJSON(_value);
        return decoded is Curve { IsValid: true } curve ? read(curve) : Fault.Of(RhinoReason.Unreadable, nameof(ArcadeRail));
    }
}
