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

[BenchmarkCategory("Metal", "MaterialRaster", CpuCounterDiagnoser.ProcessCounters)]
public class MaterialRasterBenchmarks {
    private const int PictureSide = 1024;
    private const float Below = 0.003f;

    private EnvIO? _scope;
    private MaterialDesign? _design;
    private MaterialRaster? _raster;
    private int _moves;

    [Params(512, 2048)]
    public int Texels { get; init; }

    [GlobalSetup]
    public void Prepare() {
        EnvIO scope = EnvIO.New(token: CancellationToken.None);
        _scope = scope;
        PixelExtent size = PixelExtent.Validated(PictureSide, PictureSide).ThrowIfFail();
        PixelFrame picture = new PixelFrame(default, size, size, new PixelContent.Values(), static _ => { })
            .Sampled(new PixelContent.Values(), static index => new Vector4((float)(index % PictureSide) / (PictureSide - 1)));
        material_texture texture = new() {
            color = Vector128.Create(0.5f, 0.25f, 0.125f, 1f), ior = 1.5f,
            film_ior = MaterialPresets.material_texture_photograph.Read(static (ref material_texture stage) => ref stage.film_ior).ToFin().ThrowIfFail(),
        };
        (MaterialDesign design, MaterialRaster raster) = (from library in MetalMaterials.Default
                                                          from made in IO.lift(MaterialDesign.Of("body", texture, library)
                                                              .Bind(body => body.Edit(
                                                                  MaterialEdit.Field("ramp", new field_picture { sampling = field_sampling.linear }),
                                                                  MaterialEdit.Set($"ramp.{nameof(field_picture.picture)}", picture),
                                                                  body.Control("body", static (ref material_texture stage) => ref stage.roughness).Follow("ramp", (0d, 0.25f), (1d, 0.75f)),
                                                                  MaterialEdit.Add("relief", new material_displacement { height = Below }),
                                                                  MaterialEdit.Add("cover", new material_displacement()))))
                                                          from extent in IO.lift(PixelExtent.Validated(Texels, Texels))
                                                          from program in use(library.Compile(made))
                                                          from held in use(program.Raster(new MaterialDomain.Tile(extent) { Edges = (WrapMode.Clamp, WrapMode.Clamp) }))
                                                          select (made, held)).Run(scope);
        (_design, _raster) = (design, raster);
        Verify();
    }

    [Benchmark]
    public int EditThird() {
        using MaterialPlanes planes = Moved();
        return planes.Textures.Count;
    }

    [GlobalCleanup]
    public void Close() {
        Verify();
        _scope?.Dispose();
    }

    private void Verify() {
        for (int move = 0; move < 2; move++) {
            float height = Below + Height(_moves);
            using MaterialPlanes planes = Moved();
            LaneRange roughness = planes.Measure.Range(MaterialProperty.SpecularRoughness).IfNone(static () => throw new InvalidOperationException(nameof(MaterialMeasure.Range)));
            DigestValidator.RequireFiniteInRange(nameof(MaterialProperty.Height), planes.Measure.Constants.Texel.height, height - 1e-6f, height + 1e-6f);
            DigestValidator.Require(nameof(MaterialProperty.SpecularRoughness), roughness.Least.X is >= 0.25f and < 0.26f && roughness.Most.X is <= 0.75f and > 0.74f);
        }
    }

    private MaterialPlanes Moved()
        => DigestValidator.Required(_design).Edit(MaterialEdit.Set("cover.height", Height(_moves++))).ThrowIfFail() switch {
            var edited => DigestValidator.Required(_raster).Follow(edited, [MaterialProperty.SpecularRoughness, MaterialProperty.Height]).Run(DigestValidator.Required(_scope))
                .IfNone(static () => throw new InvalidOperationException(nameof(MaterialRaster.Follow))),
        };

    private static float Height(int move) => 0.001f * (1 + move % 2);
}
