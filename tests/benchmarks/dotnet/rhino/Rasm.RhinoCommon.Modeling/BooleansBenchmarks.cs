using System.Collections.Generic;
using System.Globalization;
using System.Text.Json;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Booleans;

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
    private Operands<Brep>? _operands;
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
            return (Brep.CreateFromBox(new BoundingBox(corner, corner + new Vector3d(Bay, Bay, Bay * (1 + index % 3)))), next);
        }).Items;
        _blocks = toSeq(blocks);
        _operands = Case.Operation == SetOperation.Union
            ? new Operands<Brep>(_blocks)
            : new Operands<Brep>(toSeq(blocks.Where(static (_, index) => int.IsEvenInteger(index))).Strict(), toSeq(blocks.Where(static (_, index) => int.IsOddInteger(index))).Strict());
        _expected = DigestValidator.RequireNonZeroDigest(Case.Name, Digest(Solid()));
    }

    [Benchmark]
    public Shapes<Brep> Solid() => RhinoBenchHost.Run(new SolidBoolean(Case.Operation).Run(ModelingFixtures.Tolerances, ProceduralFixtures.Required(_operands)));

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(Case.Name, _expected, Digest(Solid()));
        } finally {
            _blocks.Iter(static block => block.Dispose());
        }
    }

    private static ulong Digest(Shapes<Brep> made) {
        DigestValidator.Require("booleans-solid", !made.Values.IsEmpty && made.Values.ForAll(static piece => piece.IsValid && piece.IsSolid));
        return DigestValidator.HashSpan([made.Values.Count, ModelingFixtures.Faces(made.Values), .. made.Sources.Bind(static from => from)]);
    }
}
