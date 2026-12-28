using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Imaging.Pixels;
using Rasm.Materials.Designs;
using Rasm.Materials.Forming;

namespace Rasm.Materials.Metal.Benchmarks;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Metal", "MaterialInfluence", CpuCounterDiagnoser.ProcessCounters)]
public class MaterialInfluenceBenchmarks {
    private MaterialRaster? _raster;

    [Params("pointing.mortar.body.color", "wall.units.joint", "wall.kiln.temperature")]
    public string Control { get; init; } = "";

    [Params(256, 512, 1_024)]
    public int Texels { get; init; }

    [GlobalSetup]
    public void Prepare() {
        MetalMaterials library = MetalMaterials.Default.Run();
        MaterialDesign wall = MaterialDesign.Of("wall", MaterialPresets.material_fired_clay_extruded, library)
            .Bind(static clay => clay.Edit(MaterialEdit.Add("pointing", MaterialPresets.material_pointing_cement))).ThrowIfFail();
        _raster = (from program in library.Compile(wall)
                   from raster in program.Raster(new MaterialDomain.Tile(PixelExtent.Validated(Texels, Texels).ThrowIfFail()) { Width = UnitsNet.Length.FromMeters(1) })
                   select raster).Run();
        Verify();
    }

    [Benchmark]
    public double Found() {
        using MaterialInfluence influence = MaterialInfluence.Of(DigestValidator.Required(_raster), Control).Run();
        return influence.Share;
    }

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireFiniteInRange(nameof(Found), Found(), 0.01, 1d);
}
