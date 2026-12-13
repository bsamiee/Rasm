using System.Collections.Generic;
using System.Globalization;
using System.Text.Json;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;

namespace Rasm.RhinoCommon.Modeling.Benchmarks;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record BooleansCase(string Name, SetOperation Operation, int Solids) {
    public override string ToString() => Name;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Modeling")]
public class BooleansBenchmarks {
    private const double Bay = 10d;
    private Seq<Brep> _blocks = [];
    private Boolean<Brep>? _operation;
    private ulong _expected;

    [ParamsSource(nameof(Cases))]
    public BooleansCase Case { get; init; } = Cases().First();

    public static IEnumerable<BooleansCase> Cases()
        => from operation in Seq((Name: nameof(SetOperation.Union), Value: SetOperation.Union),
                                  (Name: nameof(SetOperation.Difference), Value: SetOperation.Difference),
                                  (Name: nameof(SetOperation.Intersection), Value: SetOperation.Intersection))
           from solids in Seq(4, 32)
           select new BooleansCase(string.Create(CultureInfo.InvariantCulture, $"{JsonNamingPolicy.KebabCaseLower.ConvertName(operation.Name)}-{solids}"), operation.Value, solids);

    [GlobalSetup]
    public void Prepare() {
        int columns = (int)double.Ceiling(double.Sqrt(Case.Solids));
        ImmutableArray<Brep> blocks = new DeterministicLcg(311u).Generate(Case.Solids, (rng, index) => {
            (Vector3d offset, DeterministicLcg next) = rng.NextVector(0.4d);
            Point3d corner = new Point3d(index % columns * Bay * 0.75d, index / columns * Bay * 0.75d, 0d) + offset;
            return (Brep.CreateFromBox(new BoundingBox(corner, corner + new Vector3d(Bay, Bay, Bay * (1 + (index % 3))))), next);
        }).Items;
        _blocks = toSeq(blocks);
        _operation = Case.Operation == SetOperation.Union
            ? new Boolean<Brep>(SetOperation.Union, _blocks, [])
            : toSeq(blocks.Index()).Partition(static block => int.IsEvenInteger(block.Index)) switch {
                var (left, right) => new Boolean<Brep>(Case.Operation, left.Map(static block => block.Item), right.Map(static block => block.Item)),
            };
        _expected = DigestValidator.RequireNonZeroDigest(Case.Name, Digest(Solid()));
    }

    [Benchmark]
    public Seq<Grouped<Brep, int>> Solid() => RhinoBenchHost.Run(Booleans.Solid(ModelingFixtures.Tolerances, ProceduralFixtures.Required(_operation), manifoldOnly: true));

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(Case.Name, _expected, Digest(Solid()));
        } finally {
            _blocks.Iter(static block => block.Dispose());
        }
    }

    private static ulong Digest(Seq<Grouped<Brep, int>> grouped) {
        DigestValidator.Require("booleans-solid", !grouped.IsEmpty && grouped.ForAll(static group => group.Value.IsValid && group.Value.IsSolid));
        return DigestValidator.HashSpan([grouped.Count, ModelingFixtures.Faces(grouped.Map(static group => group.Value)), .. grouped.Bind(static group => group.From)]);
    }
}
