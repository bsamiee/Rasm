using Arches.Placement;

namespace Arches.Arcades;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record ArchRow(int Bays = 1) {
    public Option<double> Pier { get; init; }
    public Option<ArchRail> Rail { get; init; }

    public Fin<Seq<ArchSpan>> Spans(Arch arch)
        => from valid in Fault.Unless(Bays > 0, ArchReason.NoArch, Bays)
           from bounded in Fault.Unless(Bays <= arch.RowCapacity, ArchReason.TooManyBays, Bays)
           from pier in Fault.Unless(arch.Pier is >= 0d and < double.PositiveInfinity, ArchReason.Degenerate, arch.Pier)
           from spans in Rail.Match<Fin<Seq<ArchSpan>>>(
               Some: rail => rail.Bays(arch.Pier, Bays, arch.Length)
                   .Bind(bays => bays.Traverse(arch.Span.Along).As()),
               None: () => toSeq(Enumerable.Range(0, Bays)).Map(bay => arch.Span.Frame.XAxis * (bay * (arch.Length + arch.Pier)))
                   .Traverse(translation => ArchSpan.Validated(arch.Span.Start + translation, arch.Span.End + translation, arch.Span.Normal)).As())
           select spans;
}
