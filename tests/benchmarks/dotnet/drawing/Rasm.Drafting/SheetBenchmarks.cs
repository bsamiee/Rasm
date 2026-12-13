using System.Collections.Generic;
using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using UnitsNet;

namespace Rasm.Drafting.Benchmarks;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SheetCase(string Name, SheetSize.Standard Size, SheetOrientation Orientation) {
    public override string ToString() => Name;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Sheets")]
public class SheetBenchmarks {
    private const int Probes = 1_024;
    private Sheet? _sheet;
    private ImmutableArray<(UnitsNet.Length X, UnitsNet.Length Y)> _probes = [];
    private (ulong Located, ulong Framed) _expected;

    [ParamsSource(nameof(Cases))]
    public SheetCase Case { get; init; } = Cases().First();

    public static IEnumerable<SheetCase> Cases() => [
        new("iso-a4-portrait", SheetSize.Standard.A4, SheetOrientation.Portrait),
        new("iso-a0-landscape", SheetSize.Standard.A0, SheetOrientation.Landscape),
        new("asme-ansi-a-portrait", SheetSize.Standard.AnsiA, SheetOrientation.Portrait),
        new("asme-ansi-e-landscape", SheetSize.Standard.AnsiE, SheetOrientation.Landscape),
        new("ncs-arch-a-portrait", SheetSize.Standard.ArchA, SheetOrientation.Portrait),
        new("ncs-arch-e-landscape", SheetSize.Standard.ArchE, SheetOrientation.Landscape),
    ];

    [GlobalSetup]
    public void Prepare() {
        Sheet sheet = new(Case.Size, Case.Orientation, Case.Size.Convention);
        (UnitsNet.Length width, UnitsNet.Length height) = sheet.Extent;
        _sheet = sheet;
        _probes = new DeterministicLcg(61u).Generate(Probes, (rng, _) => {
            (double u, DeterministicLcg afterU) = rng.NextRange(-0.05d, 1.05d);
            (double v, DeterministicLcg next) = afterU.NextRange(-0.05d, 1.05d);
            return ((width * (decimal)u, height * (decimal)v), next);
        }).Items;
        _expected = Digests();
    }

    [Benchmark(OperationsPerInvoke = Probes)]
    public int Locate() {
        Sheet sheet = ProceduralFixtures.Required(_sheet);
        int located = 0;
        foreach ((UnitsNet.Length x, UnitsNet.Length y) in _probes.AsSpan())
            located += sheet.Locate(x, y).Map(static zone => zone.Length).IfNone(0);
        return located;
    }

    [Benchmark]
    public Seq<FrameMark> Frame() => ProceduralFixtures.Required(_sheet).Frame.Strict();

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(Case.Name, _expected, Digests());

    private (ulong Located, ulong Framed) Digests() {
        Sheet sheet = ProceduralFixtures.Required(_sheet);
        Seq<Option<string>> zones = toSeq(_probes).Map(probe => sheet.Locate(probe.X, probe.Y)).Strict();
        Seq<FrameMark> frame = Frame();
        DigestValidator.Require(Case.Name, zones.Exists(static zone => zone.IsSome) && zones.Exists(static zone => zone.IsNone) && frame.Exists(static mark => mark is FrameMark.Label));
        DigestValidator.RequireEqual(Case.Name, zones.Somes().Sum(static label => label.Length), Locate());
        return (DraftingFixtures.Digest(Case.Name, zones.Map(static (zone, index) => zone.Map(label =>
                string.Create(CultureInfo.InvariantCulture, $"{index}:{label}"))).Somes()),
            DraftingFixtures.Digest(Case.Name, frame.Map(static mark => mark.ToString())));
    }
}
