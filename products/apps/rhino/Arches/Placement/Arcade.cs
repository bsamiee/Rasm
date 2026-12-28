using System.Text.Json.Serialization;

namespace Arches.Placement;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Arcade(int Bays = 1) {
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)]
    public Seq<double> Piers { get; init; }
    public Option<ArcadeRail> Rail { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)]
    public Seq<Option<Arch>> Own { get; init; }

    [JsonIgnore]
    public int Lead => toSeq(Range(0, Bays)).Find(bay => OwnAt(bay).IsNone).IfNone(0);

    internal Seq<Option<double>> Widths => toSeq(Range(0, Bays)).Map(bay => OwnAt(bay).Map(static own => own.Length)).Strict();

    public Option<Arch> OwnAt(int bay) => Own.At(bay).Flatten();

    public Fin<Seq<ArchSpan>> Spans(Arch arch)
        => from valid in Fault.Unless(Bays > 0, ArchReason.NoArch, Bays)
           from bounded in Fault.Unless(Bays <= arch.RowCapacity, ArchReason.TooManyBays, Bays)
           let piers = arch.Piers
           from finite in Fault.Unless(piers.ForAll(static pier => pier is >= 0d and < double.PositiveInfinity), ArchReason.Degenerate, piers)
           from spans in Rail.Match(
               Some: rail => rail.Bays(Widths, piers, arch.Length).Bind(bays => bays.Traverse(arch.Span.Along).As()),
               None: () => Straight(arch, Widths.Map(width => width.IfNone(arch.Length)).Strict(), piers))
           select spans;

    private Fin<Seq<ArchSpan>> Straight(Arch arch, Seq<double> widths, Seq<double> piers) {
        Seq<double> starts = widths.Init.Zip(piers, static (width, pier) => width + pier).Scan(0d, static (at, pitch) => at + pitch).Strict();
        double origin = starts[Lead];
        return widths.Zip(starts).Traverse(bay => {
            Point3d start = arch.Span.Start + arch.Span.Frame.XAxis * (bay.Second - origin);
            return ArchSpan.Validated(start, start + arch.Span.Frame.XAxis * bay.First, arch.Span.Normal);
        }).As();
    }
}
