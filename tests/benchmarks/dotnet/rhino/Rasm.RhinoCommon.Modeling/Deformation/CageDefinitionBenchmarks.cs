using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Deformation;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Modeling", "macOS")]
public class CageDefinitionBenchmarks {
    private static readonly Transform s_unitToWorld = Transform.Scale(Plane.WorldXY, 10d, 10d, 10d);
    private EnvIO? _scope;
    private CageDefinition? _cage;

    [Params(4, 16)]
    public int PointsPerAxis { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _scope = EnvIO.New(token: CancellationToken.None);
        _ = RhinoBenchHost.Run(RhinoBenchHost.Native.Scoped(Some(_scope)));
        _cage = CageDirection.Validated(order: 4, pointCount: PointsPerAxis).Bind(static direction => CageDefinition.Validated(s_unitToWorld, direction, direction, direction)).ThrowIfFail();
        _ = Checked();
    }

    [Benchmark]
    public ObjectType Create()
        => RhinoBenchHost.Run(new CageControl.Volume(ProceduralFixtures.Required(_cage)).Create().Map(static control => control.ObjectType).Bracket().OnMainThread);

    [GlobalCleanup]
    public void Verify() {
        try {
            _ = Checked();
        } finally {
            _ = RhinoBenchHost.OnMainThread(() => _scope?.Dispose());
        }
    }

    private Unit Checked() {
        CageDefinition read = RhinoBenchHost.Run(new CageControl.Volume(ProceduralFixtures.Required(_cage)).Create().Bind(static control => CageDefinition.Read(control)).Bracket().OnMainThread);
        DigestValidator.RequireEqual(string.Create(CultureInfo.InvariantCulture, $"cage-{PointsPerAxis}"), PointsPerAxis * PointsPerAxis * PointsPerAxis, read.Points.Count);
        DigestValidator.Require(string.Create(CultureInfo.InvariantCulture, $"cage-{PointsPerAxis}-axes"),
            (read.R.PointCount, read.S.PointCount, read.T.PointCount) == (PointsPerAxis, PointsPerAxis, PointsPerAxis));
        return unit;
    }
}
