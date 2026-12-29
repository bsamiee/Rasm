using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Imaging.Pixels;
using Rasm.Materials.Designs;
using Rasm.Materials.Forming;

namespace Rasm.Materials.Metal.Benchmarks;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Metal", "MaterialInfluence", CpuCounterDiagnoser.ProcessCounters)]
public class MaterialInfluenceBenchmarks : MaterialBenchmarks {
    [Params("pointing.mortar.body.color", "wall.units.joint", "wall.kiln.temperature")]
    public string Control { get; init; } = "";

    [Params(256, 512, 1_024)]
    public override int Texels { get; init; }

    private protected override (MaterialDesign Design, MaterialDomain.Tile Tile) Source(MetalMaterials library, PixelExtent extent) {
        MaterialDesign wall = MaterialDesign.Of("wall", MaterialPresets.material_fired_clay_extruded, library)
            .Bind(static clay => clay.Edit(MaterialEdit.Add("pointing", MaterialPresets.material_pointing_cement))).ThrowIfFail();
        return (wall, new MaterialDomain.Tile(extent) { Width = UnitsNet.Length.FromMeters(1) });
    }

    [Benchmark]
    public double Found() {
        using MaterialInfluence influence = MaterialInfluence.Of(Resource, Control).Run();
        return influence.Share;
    }

    protected override void Verify() => DigestValidator.RequireFiniteInRange(nameof(Found), Found(), 0.01, 1d);
}
