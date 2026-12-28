using System.Drawing;
using System.Numerics;
using BenchmarkDotNet.Attributes;
using CommunityToolkit.HighPerformance;
using Rasm.Benchmarking;
using Rasm.Imaging.Pixels;
using Rasm.Materials.Maps;

namespace Rasm.Materials.Benchmarks.Maps;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Maps", CpuCounterDiagnoser.ProcessCounters)]
public class MaterialMapsBenchmarks {
    private const float Steepest = 1f;
    private const float Moisture = 0.25f;

    private static readonly Seq<(material_property Property, int Lanes)> s_varying = [
        (material_property.height, 1), (material_property.specular_roughness, 1), (material_property.slope, 2), (material_property.@base, 4),
    ];

    private PixelExtent _extent = PixelExtent.Reference;
    private Seq<Rectangle> _windows;
    private ImmutableDictionary<(Rectangle Window, material_property Property), float[]> _samples = ImmutableDictionary<(Rectangle Window, material_property Property), float[]>.Empty;
    private MaterialMaps? _wall;
    private MaterialMaps? _brick;

    [Params(512, 1_024, 2_048, 4_096)]
    public int Texels { get; init; }

    private static float Sample(material_property property, int x, int y, int lane) => property switch {
        material_property.slope => ((lane is 0 ? x : y) % 5 - 2) * 0.5f * Steepest,
        _ => ((x * 7 + y * 13 + lane) % 1_024) / 1_024f,
    };

    [GlobalSetup]
    public void Prepare() {
        _extent = PixelExtent.Validated(Texels, Texels).ThrowIfFail();
        int half = Texels / 2;
        Rectangle brick = new(half - 32, half - 16, 64, 32);
        _windows = [new(0, 0, half, half), new(half, 0, half, half), new(0, half, half, half), new(half, half, half, half)];
        _samples = _windows.Map(static window => (Window: window, Shift: 0)).Add((brick, 1)).Bind(row => s_varying.Map(varying => (Key: (row.Window, varying.Property), Samples: (float[])[
            .. Enumerable.Range(0, row.Window.Width * row.Window.Height * varying.Lanes).Select(index => Sample(varying.Property,
                row.Window.X + (index / varying.Lanes % row.Window.Width) + row.Shift, row.Window.Y + (index / varying.Lanes / row.Window.Width), index % varying.Lanes)),
        ]))).ToImmutableDictionary(static row => row.Key, static row => row.Samples);
        (_wall, _brick) = (Laid(), Formed(brick).ThrowIfFail());
        Verify();
    }

    private static MaterialValues Constants => MaterialValues.Empty.With(material_property.moisture, [Moisture]);

    private Fin<MaterialMaps> Formed(Rectangle window)
        => s_varying.Traverse(row => PropertyPlane.Of(row.Property, _extent, window, () => new ReadOnlySpan2D<float>(_samples[(window, row.Property)], window.Height, window.Width * row.Lanes))).As()
            .Bind(static planes => MaterialMaps.Of(Constants, planes));

    [Benchmark]
    public MaterialMaps Laid()
        => _windows.Fold(MaterialMaps.Of(_extent, new(0, 0, Texels, Texels), new MapPlacement.Tile(), Constants, s_varying.Map(static row => row.Property)),
            (wall, window) => from held in wall from part in Formed(window) from laid in held.With(part) select laid).ThrowIfFail();

    [Benchmark]
    public MaterialMaps Swapped() => DigestValidator.Required(_wall).With(DigestValidator.Required(_brick)).ThrowIfFail();

    [Benchmark]
    public LaneRange Normals() => DigestValidator.Required(_wall).Range(material_property.geometry_normal, [], static (_, normal) => normal);

    [GlobalCleanup]
    public void Verify() {
        MaterialMaps wall = Laid();
        DigestValidator.Require(nameof(Laid), wall.Values.Texel.moisture == Moisture && wall.Planes.Length == s_varying.Count
            && ParallelEnumerable.Range(0, Texels * Texels).All(index => s_varying.ForAll(row => wall.Plane(row.Property).Exists(plane => {
                (int y, int x) = int.DivRem(index, Texels);
                Vector4 value = plane[index];
                return Enumerable.Range(0, row.Lanes).All(lane => value[lane] == Sample(row.Property, x, y, lane));
            }))));
        MaterialMaps swapped = Swapped();
        DigestValidator.Require(nameof(Swapped), swapped.Sample(new(Texels / 2, Texels / 2), material_property.height) == Some(new Vector4(Sample(material_property.height, (Texels / 2) + 1, Texels / 2, 0), 0f, 0f, 0f))
            && swapped.Sample(new(0, 0)) == wall.Sample(new(0, 0)) && swapped.Range(material_property.height) == wall.Range(material_property.height));
        LaneRange normals = Normals();
        DigestValidator.RequireFiniteInRange($"{nameof(Normals)}.Z", normals.Least.Z - (1f / float.Sqrt(1f + (2f * Steepest * Steepest))), -1e-6d, 1e-6d);
        DigestValidator.RequireFiniteInRange($"{nameof(Normals)}.X", normals.Most.X - (Steepest / float.Sqrt(1f + (Steepest * Steepest))), -1e-6d, 1e-6d);
        DigestValidator.RequireEqual($"{nameof(Normals)}.Most.Z", 1f, normals.Most.Z);
    }
}
