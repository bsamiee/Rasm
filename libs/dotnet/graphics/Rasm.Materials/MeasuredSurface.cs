using System.Collections.Generic;
using System.ComponentModel;
using System.Numerics;
using CommunityToolkit.HighPerformance;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials.Forming;
using Rasm.Materials.Maps;
using Rasm.Traversals;

namespace Rasm.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("One property measured on an object, a texel for each of its atlas")]
public sealed record MeasuredPlane(material_property Property, PixelFrame Values) {
    [Description("Radius in meters a convexity was measured within, 0 for anything else")]
    public float Radius { get; init; }
}

[Description("What was measured on an object laid flat, with the share of each texel it covers")]
public sealed record MeasuredSurface(PixelFrame Coverage, UnitsNet.Length Texel, Seq<MeasuredPlane> Planes) {
    public Option<PixelFrame> Plane(material_property property, float radius = 0f)
        => Planes.Find(plane => plane.Property == property && plane.Radius == radius).Map(static plane => plane.Values);

    [Description("This surface after a change around it: what was measured again, over what was not. A value that moved by no more than both may be off stays as it was, so a change that barely reaches a surface leaves it the same bit for bit")]
    public MeasuredSurface After(MeasuredSurface earlier, Func<material_property, float> error)
        => this with {
            Planes = (earlier.Planes.Filter(plane => !Planes.Exists(again => again.Property == plane.Property)) + Planes.Map(plane => plane with {
                Values = earlier.Plane(plane.Property, plane.Radius).Filter(held => held.Size == plane.Values.Size).Map(held => {
                    Vector4 most = new(2f * error(plane.Property));
                    return plane.Values.Sampled(plane.Values.Content, index =>
                        Vector4.LessThanOrEqualAll(Vector4.Abs(plane.Values[index] - held[index]), most) ? held[index] : plane.Values[index]);
                }).IfNone(plane.Values),
            })).Strict(),
        };

    [Description("This surface with a window of it measured again, as those that a moved neighbor changed. Everything outside the window stays")]
    public MeasuredSurface With(MeasuredSurface window) {
        return this with {
            Coverage = Laid(Coverage, window.Coverage),
            Planes = Planes.Map(plane => plane with { Values = window.Plane(plane.Property, plane.Radius).Fold(plane.Values, Laid) }).Strict(),
        };

        static PixelFrame Laid(PixelFrame held, PixelFrame part) => held.Sampled(held.Content, index => {
            (int row, int column) = int.DivRem(index, held.Size.Width);
            (int x, int y) = (held.Origin.X + column - part.Origin.X, held.Origin.Y + row - part.Origin.Y);
            return x >= 0 && x < part.Size.Width && y >= 0 && y < part.Size.Height ? part[(y * part.Size.Width) + x] : held[index];
        });
    }

    // --- [READING]

    [Description("How one lane of a property spreads over surfaces, by the square meters each texel covers. A place past the reach of the measuring holds no number and counts for nothing")]
    public static Fin<EmpiricalDistribution> Spread(Seq<MeasuredSurface> surfaces, material_property property, int lane = 0) {
        return surfaces.Traverse(surface => surface.Plane(property).Map(plane => Areas(surface, plane))).As().ToFin(Fault.Of(ImagingReason.Missing, property))
            .Bind(static rows => EmpiricalDistribution.Of(rows.AsEnumerable().SelectMany(static row => row)));

        IEnumerable<(double Value, double Area)> Areas(MeasuredSurface surface, PixelFrame plane) {
            double texel = double.Pow(surface.Texel.Meters.ToDouble(), 2d);
            return Enumerable.Range(0, plane.Size.Width * plane.Size.Height).Where(index => float.Abs(plane[index][lane]) < float.MaxValue)
                .Select(index => ((double)plane[index][lane], texel * surface.Coverage[index].X));
        }
    }

    [Description("""
        What was measured, as a design that forms on the object reads it: gone on with past each border, and in meters of a material that lies so many times its size there.
        A distance to something past the reach of the measuring counts as that reach
        """)]
    public Seq<MeasuredPlane> Given(double scale = 1d, float reach = float.MaxValue)
        => Planes.Map(plane => {
            MaterialChannel channel = plane.Property.Channel;
            ReadOnlyMemory2D<float>[] lanes = [.. toSeq(Enumerable.Range(0, channel.Lanes)).Map(lane => Lane(plane.Property, lane, plane.Radius, margin: 2)).Somes()];
            (float unit, float most) = channel.Unit switch {
                parameter_unit.meter => ((float)(1d / scale), reach),
                parameter_unit.per_meter => ((float)scale, float.MaxValue),
                _ => (1f, float.MaxValue),
            };
            return plane with {
                Radius = (float)(plane.Radius / scale),
                Values = Coverage.Sampled(Coverage.Content, index => {
                    (int row, int column) = int.DivRem(index, Coverage.Size.Width);
                    Vector4 value = default;
                    for (int lane = 0; lane < lanes.Length; lane++)
                        value[lane] = unit * (lanes[lane].Span[row, column] is var held && float.IsNaN(held) ? float.Clamp(channel.Unformed[lane], -most, most) : held);
                    return value;
                }),
            };
        }).Strict();

    [Description("The same in textures of a library, which last as long as the scope that asks. A raster planned from them keeps them for itself")]
    public IO<Seq<MaterialSupply>> Supplies(MaterialLibrary library, double scale = 1d, float reach = float.MaxValue)
        => Given(scale, reach).MapM(plane => use(library.Texture(plane.Values)).Map(texture => new MaterialSupply(texture, plane)));

    public Option<ReadOnlyMemory2D<float>> Lane(material_property property, int lane = 0, float radius = 0f, int margin = 4)
        => Plane(property, radius).Filter(_ => lane is >= 0 and < 4).Map(plane => {
            (int width, int height) = (plane.Size.Width, plane.Size.Height);
            bool[] filled = [.. Enumerable.Range(0, width * height).Select(index => Coverage[index].X > 0f)];
            float[] values = [.. filled.Select((covered, index) => covered && float.Abs(plane[index][lane]) < float.MaxValue ? plane[index][lane] : float.NaN)];
            for (int ring = 0; ring < margin; ring++)
                foreach ((int index, float value) in Ring(filled, values, width))
                    (filled[index], values[index]) = (true, value);
            return new ReadOnlyMemory2D<float>(values, height, width);
        });

    private static (int Index, float Value)[] Ring(bool[] filled, float[] values, int width)
        => [.. ParallelEnumerable.Range(0, filled.Length).Where(index => !filled[index]).SelectMany(index => {
            (int row, int column) = int.DivRem(index, width);
            (int found, int reached, float sum) = (0, 0, 0f);
            for (int y = int.Max(0, row - 1); y <= int.Min(filled.Length / width - 1, row + 1); y++)
                for (int at = y * width + int.Max(0, column - 1); at <= y * width + int.Min(width - 1, column + 1); at++)
                    if (filled[at])
                        (found, reached, sum) = float.IsNaN(values[at]) ? (found + 1, reached, sum) : (found + 1, reached + 1, sum + values[at]);
            return found is 0 ? System.Array.Empty<(int, float)>() : [(index, reached is 0 ? float.NaN : sum / reached)];
        })];
}
