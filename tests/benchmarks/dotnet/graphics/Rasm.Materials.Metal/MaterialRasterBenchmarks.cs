using System.Numerics;
using System.Runtime.Intrinsics;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials.Designs;
using Rasm.Materials.Forming;
using Rasm.Materials.Maps;

namespace Rasm.Materials.Metal.Benchmarks;

// --- [BENCHMARKS] ----------------------------------------------------------------------

public abstract class MaterialBenchmarks : MetalBenchmarks<MaterialRaster> {
    public abstract int Texels { get; init; }

    protected sealed override IO<MaterialRaster> Open
        => from library in MetalMaterials.Default
           let source = Source(library, PixelExtent.Validated(Texels, Texels).ThrowIfFail())
           from program in use(library.Compile(source.Design))
           from raster in program.Raster(source.Tile)
           select raster;

    private protected abstract (MaterialDesign Design, MaterialDomain.Tile Tile) Source(MetalMaterials library, PixelExtent extent);
}

[BenchmarkCategory("Metal", "MaterialRaster", CpuCounterDiagnoser.ProcessCounters)]
public class MaterialRasterBenchmarks : MaterialBenchmarks {
    private const float Below = 0.003f;

    private MaterialDesign? _design;
    private int _moves;

    [Params(512, 2048)]
    public override int Texels { get; init; }

    private protected override (MaterialDesign Design, MaterialDomain.Tile Tile) Source(MetalMaterials library, PixelExtent extent) {
        PixelExtent size = PixelExtent.Validated(1024, 1024).ThrowIfFail();
        PixelFrame picture = new(default, size, size, new PixelContent.Values(), index => new Vector4((float)(index % size.Width) / (size.Width - 1)));
        material_texture texture = new() {
            color = Vector128.Create(0.5f, 0.25f, 0.125f, 1f), ior = 1.5f,
            film_ior = MaterialPresets.material_texture_photograph.Read(static (ref material_texture stage) => ref stage.film_ior).ToFin().ThrowIfFail(),
        };
        _design = MaterialDesign.Of("body", texture, library).Bind(body => body.Edit(
            MaterialEdit.Field("ramp", new field_picture { sampling = field_sampling.linear }),
            MaterialEdit.Set($"ramp.{nameof(field_picture.picture)}", picture),
            body.Control("body", static (ref material_texture stage) => ref stage.roughness).Follow("ramp", (0d, 0.25f), (1d, 0.75f)),
            MaterialEdit.Add("relief", new material_displacement { height = Below }),
            MaterialEdit.Add("cover", new material_displacement()))).ThrowIfFail();
        return (_design, new MaterialDomain.Tile(extent) { Edges = (WrapMode.Clamp, WrapMode.Clamp) });
    }

    [Benchmark]
    public int EditThird() {
        using MaterialPlanes planes = Moved();
        return planes.Textures.Count;
    }

    private MaterialPlanes Moved() {
        MaterialDesign edited = DigestValidator.Required(_design).Edit(MaterialEdit.Set("cover.height", Height(_moves++))).ThrowIfFail();
        return Resource.Follow(edited, [MaterialProperty.SpecularRoughness, MaterialProperty.Height]).Run(Scope)
            .IfNone(static () => throw new InvalidOperationException(nameof(MaterialRaster.Follow)));
    }

    private static float Height(int move) => 0.001f * (1 + move % 2);

    protected override void Verify() {
        for (int move = 0; move < 2; move++) {
            float height = Below + Height(_moves);
            using MaterialPlanes planes = Moved();
            LaneRange roughness = planes.Measure.Range(MaterialProperty.SpecularRoughness).IfNone(static () => throw new InvalidOperationException(nameof(MaterialMeasure.Range)));
            DigestValidator.RequireFiniteInRange(nameof(MaterialProperty.Height), planes.Measure.Constants.Texel.height, height - 1e-6f, height + 1e-6f);
            DigestValidator.Require(nameof(MaterialProperty.SpecularRoughness), roughness.Least.X is >= 0.25f and < 0.26f && roughness.Most.X is <= 0.75f and > 0.74f);
        }
    }
}
