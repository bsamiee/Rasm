using System.Collections.Generic;
using System.Drawing;
using System.Numerics;
using System.Runtime.Intrinsics;
using System.Text.Json;
using System.Xml.Linq;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials.Maps;
using Rasm.Traversals;
using UnitsNet;
using static Rasm.Imaging.Shading.ShadingTypes;
using static Rasm.Materials.Interchange.MaterialExpression;

namespace Rasm.Materials.Interchange;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class MaterialGraph {
    private delegate Vector4 Operation(ReadOnlySpan<Vector4> values, int lanes);

    private sealed record Signal(Func<int, Vector4> At, bool Varies) {
        internal static Signal Of(Vector4 value) => new(_ => value, Varies: false);

        internal static Signal From(Operation operation, int lanes, ImmutableArray<Signal> inputs) {
            return inputs.Any(static input => input.Varies) ? new(Applied, Varies: true) : Of(Applied(0));

            Vector4 Applied(int index) {
                Span<Vector4> values = stackalloc Vector4[inputs.Length];
                for (int at = 0; at < values.Length; at++)
                    values[at] = inputs[at].At(index);
                return operation(values, lanes);
            }
        }

        internal Signal Map(Func<Vector4, Vector4> change) => Varies ? new(index => change(At(index)), Varies: true) : Of(change(At(0)));
    }

    private const string FilmThickness = "thin_film_thickness";
    private static readonly double s_micrometer = (double)UnitsNet.Length.FromMicrometers(1d).Meters;
    private static readonly FrozenSet<string> s_images = FrozenSet.Create(StringComparer.Ordinal, "image", "tiledimage", "gltf_image", "gltf_colorimage", "gltf_normalmap", "UsdUVTexture");
    private static readonly FrozenSet<string> s_placed = FrozenSet.Create(StringComparer.Ordinal, "geompropvalue", "texcoord", "displacement", "surfacematerial", "nodegraph", "output");
    private static readonly FrozenSet<string> s_untransformed = FrozenSet.Create(StringComparer.Ordinal, "lin_rec709", "lin_rec709_scene", "raw", "none", "data", "");

    private static readonly FrozenDictionary<string, ColorEncoding> s_spaces = new Dictionary<string, ColorEncoding>(StringComparer.Ordinal) {
        ["srgb_texture"] = ColorEncoding.Srgb, ["srgb_rec709_scene"] = ColorEncoding.Srgb, ["sRGB"] = ColorEncoding.Srgb,
        ["acescg"] = ColorEncoding.Linear(Gamut.Acescg), ["lin_ap1"] = ColorEncoding.Linear(Gamut.Acescg), ["lin_ap1_scene"] = ColorEncoding.Linear(Gamut.Acescg),
        ["lin_displayp3"] = ColorEncoding.Linear(Gamut.DisplayP3), ["lin_p3d65_scene"] = ColorEncoding.Linear(Gamut.DisplayP3), ["lin_rec2020_scene"] = ColorEncoding.Linear(Gamut.Rec2020),
        ["srgb_displayp3"] = ColorEncoding.Srgb with { Gamut = Gamut.DisplayP3 }, ["srgb_p3d65_scene"] = ColorEncoding.Srgb with { Gamut = Gamut.DisplayP3 },
        ["g22_rec709"] = new(Gamut.StandardRgb, new Transfer.Gamma(2.2f)), ["g22_rec709_scene"] = new(Gamut.StandardRgb, new Transfer.Gamma(2.2f)),
        ["g18_rec709"] = new(Gamut.StandardRgb, new Transfer.Gamma(1.8f)), ["g22_ap1"] = new(Gamut.Acescg, new Transfer.Gamma(2.2f)), ["rec709_display"] = new(Gamut.StandardRgb, Transfer.Gamma.Rec709),
    }.ToFrozenDictionary(StringComparer.Ordinal);

    private static readonly FrozenDictionary<string, (ImmutableArray<string> Ports, Operation Apply)> s_operations = new (string Node, ImmutableArray<string> Ports, Operation Apply)[] {
        ("constant", ["value"], static (v, _) => v[0]), ("dot", ["in"], static (v, _) => v[0]), ("convert", ["in"], static (v, _) => v[0]),
        ("add", ["in1", "in2"], static (v, _) => v[0] + v[1]), ("subtract", ["in1", "in2"], static (v, _) => v[0] - v[1]),
        ("multiply", ["in1", "in2"], static (v, _) => v[0] * v[1]), ("divide", ["in1", "in2"], static (v, _) => v[0] / v[1]),
        ("modulo", ["in1", "in2"], static (v, _) => v[0] - (v[1] * Vector128.Floor((v[0] / v[1]).AsVector128()).AsVector4())), ("invert", ["in", "amount"], static (v, _) => v[1] - v[0]),
        ("absval", ["in"], static (v, _) => Vector4.Abs(v[0])), ("floor", ["in"], static (v, _) => Vector128.Floor(v[0].AsVector128()).AsVector4()), ("ceil", ["in"], static (v, _) => Vector128.Ceiling(v[0].AsVector128()).AsVector4()),
        ("round", ["in"], static (v, _) => Vector128.Round(v[0].AsVector128()).AsVector4()), ("sign", ["in"], static (v, _) => Each(v[0], static lane => float.Sign(lane))),
        ("power", ["in1", "in2"], static (v, _) => Paired(v[0], v[1], float.Pow)), ("safepower", ["in1", "in2"], static (v, _) => Paired(v[0], v[1], static (x, y) => float.CopySign(float.Pow(float.Abs(x), y), x))),
        ("sqrt", ["in"], static (v, _) => Vector4.SquareRoot(v[0])), ("ln", ["in"], static (v, _) => Each(v[0], float.Log)), ("exp", ["in"], static (v, _) => Each(v[0], float.Exp)),
        ("sin", ["in"], static (v, _) => Each(v[0], float.Sin)), ("cos", ["in"], static (v, _) => Each(v[0], float.Cos)), ("tan", ["in"], static (v, _) => Each(v[0], float.Tan)),
        ("asin", ["in"], static (v, _) => Each(v[0], float.Asin)), ("acos", ["in"], static (v, _) => Each(v[0], float.Acos)), ("atan2", ["iny", "inx"], static (v, _) => Paired(v[0], v[1], float.Atan2)),
        ("min", ["in1", "in2"], static (v, _) => Vector4.Min(v[0], v[1])), ("max", ["in1", "in2"], static (v, _) => Vector4.Max(v[0], v[1])),
        ("clamp", ["in", "low", "high"], static (v, _) => Vector4.Min(Vector4.Max(v[0], v[1]), v[2])), ("mix", ["bg", "fg", "mix"], static (v, _) => v[0] + ((v[1] - v[0]) * v[2])),
        ("remap", ["in", "inlow", "inhigh", "outlow", "outhigh"], static (v, _) => v[3] + ((v[0] - v[1]) / (v[2] - v[1]) * (v[4] - v[3]))),
        ("range", ["in", "inlow", "inhigh", "gamma", "outlow", "outhigh", "doclamp"], static (v, _) => {
            Vector4 share = Paired((v[0] - v[1]) / (v[2] - v[1]), Vector4.One / v[3], static (x, y) => y is 1f ? x : float.CopySign(float.Pow(float.Abs(x), y), x));
            Vector4 placed = v[4] + (share * (v[5] - v[4]));
            return v[6].X > 0f ? Vector4.Min(Vector4.Max(placed, v[4]), v[5]) : placed;
        }),
        ("smoothstep", ["in", "low", "high"], static (v, _) => {
            Vector4 share = Vector4.Min(Vector4.Max((v[0] - v[1]) / (v[2] - v[1]), Vector4.Zero), Vector4.One);
            return share * share * (new Vector4(3f) - (share * 2f));
        }),
        ("contrast", ["in", "amount", "pivot"], static (v, _) => ((v[0] - v[2]) * v[1]) + v[2]),
        ("saturate", ["in", "amount", "lumacoeffs"], static (v, _) => Vector4.Lerp(new Vector4(new Vector3(Vector3.Dot(v[0].AsVector3(), v[2].AsVector3())), v[0].W), v[0], v[1].X)),
        ("luminance", ["in", "lumacoeffs"], static (v, _) => new Vector4(new Vector3(Vector3.Dot(v[0].AsVector3(), v[1].AsVector3())), v[0].W)),
        ("dotproduct", ["in1", "in2"], static (v, lanes) => new Vector4(Vector4.Dot(Kept(v[0], lanes), Kept(v[1], lanes)))),
        ("magnitude", ["in"], static (v, lanes) => new Vector4(Kept(v[0], lanes).Length())), ("normalize", ["in"], static (v, lanes) => Unit(Kept(v[0], lanes))),
        ("maxcomponent", ["in"], static (v, _) => new Vector4(MetallicRoughness.Largest(v[0].AsVector3()))), ("mincomponent", ["in"], static (v, _) => new Vector4(float.Min(v[0].X, float.Min(v[0].Y, v[0].Z)))),
        ("crossproduct", ["in1", "in2"], static (v, _) => new Vector4(Vector3.Cross(v[0].AsVector3(), v[1].AsVector3()), 0f)),
        ("combine2", ["in1", "in2"], static (v, _) => new Vector4(v[0].X, v[1].X, 0f, 0f)), ("combine3", ["in1", "in2", "in3"], static (v, _) => new Vector4(v[0].X, v[1].X, v[2].X, 1f)),
        ("combine4", ["in1", "in2", "in3", "in4"], static (v, _) => new Vector4(v[0].X, v[1].X, v[2].X, v[3].X)),
        ("separate2", ["in"], static (v, _) => v[0]), ("separate3", ["in"], static (v, _) => v[0]), ("separate4", ["in"], static (v, _) => v[0]),
        ("extract", ["in", "index"], static (v, _) => new Vector4(v[0][int.Clamp((int)v[1].X, 0, 3)])),
        ("ifgreater", ["value1", "value2", "in1", "in2"], static (v, _) => v[0].X > v[1].X ? v[2] : v[3]), ("ifgreatereq", ["value1", "value2", "in1", "in2"], static (v, _) => v[0].X >= v[1].X ? v[2] : v[3]),
        ("ifequal", ["value1", "value2", "in1", "in2"], static (v, _) => v[0].X == v[1].X ? v[2] : v[3]),
        ("normalmap", ["in", "scale"], static (v, _) => Facing(v[0], v[1])), ("normal", [], static (_, _) => Vector4.UnitZ), ("tangent", [], static (_, _) => Vector4.UnitX), ("bitangent", [], static (_, _) => Vector4.UnitY),
        ("rotate3d", ["in", "amount", "axis"], static (v, _) => new Vector4(Vector3.Transform(v[0].AsVector3(), Quaternion.CreateFromAxisAngle(Unit(Kept(v[2], 3)).AsVector3(), float.DegreesToRadians(v[1].X))), 0f)),
    }.ToFrozenDictionary(static row => row.Node, static row => (row.Ports, row.Apply), StringComparer.Ordinal);

    private static readonly FrozenDictionary<string, Func<material_texel, Func<string, Vector4>, material_texel>> s_surfaces
        = new Dictionary<string, Func<material_texel, Func<string, Vector4>, material_texel>>(StringComparer.Ordinal) {
            ["open_pbr_surface"] = OpenPbr, ["standard_surface"] = static (start, port) => OpenPbr(start, name => Standard(port, name)), ["gltf_pbr"] = Gltf, ["UsdPreviewSurface"] = Preview,
        }.ToFrozenDictionary(StringComparer.Ordinal);

    private readonly XDocument _document;
    private readonly FrozenDictionary<XElement, PixelFrame> _pictures;
    private readonly PixelExtent _size;
    private readonly Func<(XElement Node, string Output), Option<Signal>> _outputs;

    private MaterialGraph(XDocument document, FrozenDictionary<XElement, PixelFrame> pictures) {
        (_document, _pictures) = (document, pictures);
        _size = toSeq(pictures.Values).Map(static picture => picture.Size).OrderByDescending(static size => (long)size.Width * size.Height).FirstOrDefault(PixelExtent.Validated(1, 1).ThrowIfFail());
        _outputs = memoUnsafe<(XElement Node, string Output), Option<Signal>>(row => Output(row.Node, row.Output));
    }

    internal static IO<MaterialGraph> Opened(XDocument document, Func<string, IO<PixelFrame>> open)
        => from located in IO.lift(() => toSeq(document.Descendants().Where(static node => s_images.Contains(node.Name.LocalName)))
               .Choose(node => Located(node).Map(file => (Node: node, File: file, Space: Transformed(node)))).Strict())
           from pictures in located.Map(static row => row.File).Distinct().MapM(file => +(open(file).Map(frame => (File: file, Frame: Some(frame)))
               | @catch(static error => !error.Is(Errors.Cancelled), _ => IO.pure((File: file, Frame: Option<PixelFrame>.None)))))
           let opened = pictures.ToFrozenDictionary(static row => row.File, static row => row.Frame, StringComparer.Ordinal)
           let decoded = located.Map(static row => (row.File, row.Space)).Distinct().ToFrozenDictionary(static row => row, row => opened[row.File].Map(frame => row.Space.Match(
               Some: space => frame.Map(new PixelContent.Values(), space.Transform(ColorEncoding.LinearSrgb)), None: () => frame)))
           select new MaterialGraph(document, located.Choose(row => decoded[(row.File, row.Space)].Map(frame => (row.Node, Frame: frame))).ToFrozenDictionary(static row => row.Node, static row => row.Frame));

    // --- [PICTURES]

    private static Option<string> Located(XElement node)
        => from file in Written(node, "file")
           from name in Optional((string?)file.Attribute("value")).Filter(static name => name.Length > 0)
           select string.Concat(file.AncestorsAndSelf().Reverse().Select(static ancestor => (string?)ancestor.Attribute("fileprefix"))) + name;

    private static Option<XElement> Written(XElement node, string name)
        => Port(node, name).Bind(input => Optional((string?)input.Attribute("interfacename")).Match(
            Some: held => Optional(input.Ancestors("nodegraph").FirstOrDefault()).Bind(graph => Port(graph, held)), None: () => Some(input)));

    private static Option<ColorEncoding> Transformed(XElement node)
        => node.Name.LocalName is "UsdUVTexture" ? Written(node, "sourceColorSpace").Bind(static input => Optional((string?)input.Attribute("value"))).Bind(static name => Optional(s_spaces.GetValueOrDefault(name)))
            : IsColor(node) ? Written(node, "file").Bind(Space) : None;

    private static bool IsColor(XElement element) => (string?)element.Attribute("type") is "color3" or "color4" || element.Name.LocalName is "gltf_colorimage";

    private static Option<string> Stated(XElement element) => Optional(element.AncestorsAndSelf().Select(static held => (string?)held.Attribute("colorspace")).FirstOrDefault(static space => space is not null));

    private static Option<ColorEncoding> Space(XElement element) => Stated(element).Bind(static name => Optional(s_spaces.GetValueOrDefault(name)));

    // --- [SIGNALS]

    private Option<Signal> Input(XElement node, string name)
        => Port(node, name).Bind(Source) || Definition(node).Bind(definition => Port(definition, name)).Bind(Literal);

    private Option<Signal> Source(XElement input) {
        Option<Signal> held = Optional((string?)input.Attribute("interfacename")).Bind(name => Optional(input.Ancestors("nodegraph").FirstOrDefault()).Bind(graph => Port(graph, name))).Bind(Source)
            || Referenced(input).Bind(found => _outputs((found, (string?)input.Attribute("output") ?? "out"))) || Literal(input);
        double scale = Scale(input) / (Name(input) is FilmThickness && input.Attribute("unit") is not null ? s_micrometer : 1d);
        return held.Map(signal => scale is 1d ? signal : signal.Map(value => value * (float)scale));
    }

    private Option<XElement> Referenced(XElement input)
        => Optional((string?)input.Attribute("nodename")).Bind(name => Child(Scope(input), name)) || Optional((string?)input.Attribute("nodegraph")).Bind(name => Child(_document.Root, name))
            || Optional((string?)input.Attribute("interfacename")).Bind(name => Optional(input.Ancestors("nodegraph").FirstOrDefault()).Bind(graph => Port(graph, name))).Bind(Referenced);

    private static XElement? Scope(XElement input) => input.Name.LocalName is "output" ? input.Parent : input.Parent?.Parent;

    private static Option<XElement> Child(XElement? scope, string name)
        => toSeq(scope?.Elements() ?? []).Find(node => node.Name.LocalName is not ("input" or "output") && string.Equals((string?)node.Attribute("name"), name, StringComparison.Ordinal));

    private static Option<XElement> Outlet(XElement graph, string? output)
        => toSeq(graph.Elements("output")).Find(outlet => string.Equals(Name(outlet), output, StringComparison.Ordinal)) || toSeq(graph.Elements("output")).Head;

    private static Option<Signal> Literal(XElement input)
        => Optional((string?)input.Attribute("value")).Bind(Parsed).Map(value => Signal.Of(IsColor(input) ? Space(input).Match(Some: space => space.Transform(ColorEncoding.LinearSrgb)(value), None: () => value) : value))
            || (string?)input.Attribute("defaultgeomprop") switch {
                "Nworld" => Some(Signal.Of(Vector4.UnitZ)),
                "Tworld" => Some(Signal.Of(Vector4.UnitX)),
                "Bworld" => Some(Signal.Of(Vector4.UnitY)),
                _ => Option<Signal>.None,
            };

    private Option<Signal> Output(XElement node, string output) => node.Name.LocalName switch {
        "nodegraph" => Outlet(node, output).Bind(Source),
        "swizzle" => (Input(node, "in"), Written(node, "channels").Bind(static input => Optional((string?)input.Attribute("value")))).Apply(static (signal, channels) => signal.Map(value => Swizzled(value, channels))).As(),
        var category when s_images.Contains(category) => Optional(_pictures.GetValueOrDefault(node)).Bind(picture => Pictured(node, category, picture)).Map(signal => Component(signal, output)),
        var category when s_operations.TryGetValue(category, out (ImmutableArray<string> Ports, Operation Apply) operation) => toSeq(operation.Ports).Traverse(port => Input(node, port)).As()
            .Map(inputs => Component(Signal.From(operation.Apply, Lanes(node, operation.Ports), [.. inputs]), output)),
        _ => None,
    };

    private Option<Signal> Pictured(XElement node, string category, PixelFrame picture) {
        Func<int, Vector4> sample = MaterialMaps.Resized(picture, _size, Edges(node).IfNone((WrapMode.Periodic, WrapMode.Periodic)));
        Signal held = new((string?)node.Attribute("type") is "float" ? index => new Vector4(sample(index).X) : sample, Varies: true);
        return category switch {
            "gltf_image" => Input(node, "factor").Map(factor => Signal.From(static (v, _) => v[0] * v[1], 4, [held, factor])),
            "gltf_colorimage" => Input(node, "color").Map(factor => Signal.From(static (v, _) => v[0] * v[1], 4, [held, factor])),
            "gltf_normalmap" => held.Map(static value => Facing(value, Vector4.One)),
            "UsdUVTexture" => (Input(node, "scale"), Input(node, "bias")).Apply((scale, bias) => Signal.From(static (v, _) => (v[0] * v[1]) + v[2], 4, [held, scale, bias])).As(),
            _ => held,
        };
    }

    private static Signal Component(Signal signal, string output) => output switch {
        "outx" or "outr" or "r" => signal.Map(static value => new Vector4(value.X)),
        "outy" or "outg" or "g" => signal.Map(static value => new Vector4(value.Y)),
        "outz" or "outb" or "b" => signal.Map(static value => new Vector4(value.Z)),
        "outw" or "outa" or "a" => signal.Map(static value => new Vector4(value.W)),
        _ => signal,
    };

    private static int Lanes(XElement node, ImmutableArray<string> ports)
        => toSeq(ports).Head.Bind(name => Port(node, name) || Definition(node).Bind(definition => Port(definition, name))).Map(static input => (string?)input.Attribute("type") switch {
            "vector2" => 2,
            "color3" or "vector3" => 3,
            "color4" or "vector4" => 4,
            _ => 1,
        }).IfNone(4);

    private static Vector4 Swizzled(Vector4 value, string channels) {
        Seq<float> lanes = toSeq(channels).Map(channel => channel switch { 'r' or 'x' => value.X, 'g' or 'y' => value.Y, 'b' or 'z' => value.Z, 'a' or 'w' => value.W, '1' => 1f, _ => 0f }).Strict();
        return lanes.Count is 1 ? new Vector4(lanes[0]) : new Vector4(lanes[0], lanes.At(1).IfNone(0f), lanes.At(2).IfNone(0f), lanes.At(3).IfNone(1f));
    }

    private static Vector4 Each(Vector4 value, Func<float, float> change) => new(change(value.X), change(value.Y), change(value.Z), change(value.W));

    private static Vector4 Paired(Vector4 first, Vector4 second, Func<float, float, float> join) => new(join(first.X, second.X), join(first.Y, second.Y), join(first.Z, second.Z), join(first.W, second.W));

    private static Vector4 Kept(Vector4 value, int lanes) => new(value.X, lanes > 1 ? value.Y : 0f, lanes > 2 ? value.Z : 0f, lanes > 3 ? value.W : 0f);

    private static Vector4 Unit(Vector4 value) => value.Length() switch { > 0f and var length => value / length, _ => Vector4.Zero };

    private static Vector4 Facing(Vector4 encoded, Vector4 scale) => Unit(new Vector4(((encoded.AsVector3() * 2f) - Vector3.One) * new Vector3(scale.X, scale.Y, 1f), 0f));

    // --- [PLACEMENT]

    private static Option<(WrapMode Across, WrapMode Down)> Edges(XElement node) {
        (Option<WrapMode> across, Option<WrapMode> down) = (Edge("uaddressmode"), Edge("vaddressmode"));
        return Some((across.IfNone(WrapMode.Periodic), down.IfNone(WrapMode.Periodic))).Filter(_ => across.IsSome || down.IsSome);

        Option<WrapMode> Edge(string port) => Port(node, port).Bind(static input => Optional((string?)input.Attribute("value"))).Bind(static text => MaterialExr.Address(text).ToOption());
    }

    private static MapPlacement Placed(Seq<XElement> images, Option<UnitsNet.Length> pitch, PixelExtent size) {
        (WrapMode Across, WrapMode Down) edges = images.Choose(Edges).Head.IfNone((WrapMode.Periodic, WrapMode.Periodic));
        Option<UnitsNet.Length> width = images.Choose(static node => Port(node, "realworldimagesize")).Choose(static input => Optional((string?)input.Attribute("value")).Bind(Parsed)
            .Map(value => UnitsNet.Length.FromMeters(value.X * Scale(input)))).Head || pitch.Map(held => held * size.Width);
        return images.Choose(static node => Port(node, "texcoord")).Choose(Chart).Head.Match<MapPlacement>(
            Some: chart => new MapPlacement.Unwrapped(Some(chart), pitch) { Edges = edges }, None: () => new MapPlacement.Tile(width) { Edges = edges });

        static Option<string> Chart(XElement input) => Optional((string?)input.Attribute("nodename")).Bind(name => Child(Scope(input), name)).Filter(static node => node.Name.LocalName is "geompropvalue")
            .Bind(static node => Port(node, "geomprop")).Bind(static named => Optional((string?)named.Attribute("value")));
    }

    // --- [MATERIALS]

    internal Fin<Seq<MaterialImport>> Materials {
        get {
            Seq<XElement> materials = toSeq(_document.Descendants("surfacematerial")).Strict();
            FrozenSet<string> used = _document.Descendants("input").Select(static input => (string?)input.Attribute("nodename")).OfType<string>().ToFrozenSet(StringComparer.Ordinal);
            Seq<(string Name, XElement Shader, Option<XElement> Displacement, Option<string> Statement)> found = materials.IsEmpty
                ? toSeq(_document.Descendants()).Filter(node => (string?)node.Attribute("type") is "surfaceshader" && node.Name.LocalName is not ("input" or "output") && !used.Contains(Name(node)))
                    .Map(shader => (Name(shader), shader, Optional(_document.Descendants("displacement").FirstOrDefault()), Option<string>.None)).Strict()
                : materials.Choose(material => Port(material, "surfaceshader").Bind(Shown).Map(shader =>
                    (Name(material), shader, Port(material, "displacementshader").Bind(Shown), Statement(material)))).Strict();
            return Fault.Unless(!found.IsEmpty, ImagingReason.NoSamples, "surfacematerial").Bind(_ => found.Traverse(row => Formed(row.Name, row.Shader, row.Displacement, row.Statement)).As());
        }
    }

    private Option<XElement> Shown(XElement input)
        => Referenced(input).Bind(found => found.Name.LocalName is "nodegraph" ? Outlet(found, (string?)input.Attribute("output")).Bind(Shown) : Some(found));

    private Fin<MaterialImport> Formed(string name, XElement shader, Option<XElement> displacement, Option<string> statement)
        => from description in MaterialExr.Read(statement.Bind(static text => Optional(JsonSerializer.Deserialize<ImmutableDictionary<string, string>>(text, JsonSerializerOptions.Strict)))
               .Map(static fields => toMap(fields.Select(static field => (field.Key, field.Value)))).IfNone(Map<string, string>()))
           from surface in Texel(shader).ToFin(Fault.Of(ImagingReason.Unsupported, $"{name}: {shader.Name.LocalName}"))
           let height = displacement.Bind(node => (Input(node, "displacement"), Input(node, "scale")).Apply(static (raised, scale) => Signal.From(static (v, _) => v[0] * v[1], 1, [raised, scale])).As())
           let reached = Reached(shader.Cons(displacement.ToSeq()))
           let layered = reached.Exists(static node => node.Name.LocalName is "mix" && (string?)node.Attribute("type") is "surfaceshader")
           let shaded = shader.Name.LocalName is "gltf_pbr" or "UsdPreviewSurface"
           let written = FidelityTable.OpenPbr.Stated.Add(material_property.visibility).Filter(property => property switch {
               material_property.visibility => shaded,
               material_property.slope_variance or material_property.slope_covariance or material_property.coat_slope_variance or material_property.coat_slope_covariance
                   or material_property.coat_thickness or material_property.coat_height or material_property.haze_within => false,
               material_property.height => height.IsSome,
               material_property.haze or material_property.haze_roughness or material_property.haze_anisotropy => layered,
               _ => true,
           }).Strict()
           let raised = height.Map<Func<int, material_texel, material_texel>>(static signal => (index, texel) => { float meters = signal.At(index).X; return texel with { height = meters, coat_height = meters }; }).IfNone(static (_, texel) => texel)
           from maps in MaterialMaps.Of(_size, new Rectangle(0, 0, _size.Width, _size.Height), written, index => raised(index, surface(description.Values.Texel, index)))
           from whole in description.Completed(maps, written)
           let images = reached.Filter(static node => s_images.Contains(node.Name.LocalName)).Strict()
           select new MaterialImport(name, whole.Placement is MapPlacement.Constant ? whole : whole with { Placement = Placed(images, description.Pitch, _size) },
               (reached.Map(static node => node.Name.LocalName).Filter(static category => !s_operations.ContainsKey(category) && !s_surfaces.ContainsKey(category) && !s_images.Contains(category)
                       && !s_placed.Contains(category) && category is not "swizzle")
                   + images.Filter(node => !_pictures.ContainsKey(node)).Choose(Located)
                   + images.Filter(IsColor).Choose(static node => Written(node, "file")).Choose(Stated).Filter(static space => !s_spaces.ContainsKey(space) && !s_untransformed.Contains(space))).Distinct().Strict());

    private Seq<XElement> Reached(Seq<XElement> roots) {
        return Next(roots, roots);

        Seq<XElement> Next(Seq<XElement> held, Seq<XElement> edge) {
            Seq<XElement> found = edge.Bind(static node => toSeq(node.Elements())).Choose(Referenced).Distinct().Filter(node => !held.Exists(known => ReferenceEquals(known, node))).Strict();
            return found.IsEmpty ? held : Next(held + found, found);
        }
    }

    private Option<Func<material_texel, int, material_texel>> Texel(XElement shader) => shader.Name.LocalName switch {
        "mix" => (Port(shader, "bg").Bind(Shown).Bind(Texel), Port(shader, "fg").Bind(Shown).Bind(Texel), Input(shader, "mix")).Apply(static (under, over, share) =>
            (Func<material_texel, int, material_texel>)((start, index) => Mixed(under(start, index), over(start, index), share.At(index).X))).As(),
        var category when s_surfaces.TryGetValue(category, out Func<material_texel, Func<string, Vector4>, material_texel>? raise) => Definition(shader).Map(definition => {
            FrozenDictionary<string, Signal> ports = toSeq(definition.Elements("input")).Choose(port => Input(shader, Name(port)).Map(signal => (Name: Name(port), Signal: signal)))
                .ToFrozenDictionary(static row => row.Name, static row => row.Signal, StringComparer.Ordinal);
            return (Func<material_texel, int, material_texel>)((start, index) => raise(start, name => ports.TryGetValue(name, out Signal? signal) ? signal.At(index) : Vector4.Zero));
        }),
        _ => None,
    };

    // --- [SURFACES]

    private static Vector4 Weighted(Vector4 color, Vector4 weight) => Vector4.Clamp(new Vector4(color.AsVector3(), weight.X), Vector4.Zero, Vector4.One);

    private static float Share(Vector4 value) => float.Clamp(value.X, 0f, 1f);

    private static material_texel OpenPbr(material_texel start, Func<string, Vector4> port) {
        float metal = Share(port("base_metalness"));
        Vector4 normal = port("geometry_normal");
        Vector4 outer = port("geometry_coat_normal");
        (Vector3 clear, float depth) = (Weighted(port("transmission_color"), Vector4.One).AsVector3(), float.Max(port("transmission_depth").X, 0f));
        Vector3 optical = MaterialX.Each(Vector3.Max(clear, new Vector3(float.ScaleB(1f, -126))), static lane => -float.Log(lane));
        Vector3 scattered = port("transmission_scatter").AsVector3();
        float abbe = port("transmission_dispersion_abbe_number").X;
        Vector4 specular = Weighted(port("specular_color"), port("specular_weight"));
        Vector4 matte = Weighted(port("base_color"), port("base_weight"));
        Vector3 reflecting = Vector3.Clamp(port("base_color").AsVector3() * port("base_weight").X, Vector3.Zero, new Vector3(1.1f));
        return start with {
            surface = start.surface with {
                @base = matte.AsVector128(),
                conductor = new Vector4(metal > 0f ? reflecting : Vector3.One, metal).AsVector128(),
                edge = metal > 0f ? specular.AsVector3() : Vector3.One,
                conductor_weight = metal > 0f ? specular.W : 1f,
                diffuse_roughness = Share(port("base_diffuse_roughness")),
                specular = specular.AsVector128(),
                roughness = Share(port("specular_roughness")),
                ior = float.Clamp(port("specular_ior").X, 1f, 5f),
                anisotropy = Stretched(port("specular_roughness_anisotropy"), port("geometry_tangent"), normal),
                transmission = Weighted(port("transmission_color"), port("transmission_weight")).AsVector128(),
                transmission_depth = depth,
                scattering = new Vector4(depth > 0f ? new Vector3(Part(scattered.X, optical.X), Part(scattered.Y, optical.Y), Part(scattered.Z, optical.Z)) : Vector3.Zero, port("transmission_scatter_anisotropy").X).AsVector128(),
                dispersion = abbe > 0f ? float.Clamp(port("transmission_dispersion_scale").X / abbe, 0f, 0.2f) : 0f,
                thin_wall = Share(port("geometry_thin_walled")),
                subsurface = Weighted(port("subsurface_color"), port("subsurface_weight")).AsVector128(),
                subsurface_radius = new Vector4(Vector3.Max(port("subsurface_radius_scale").AsVector3() * port("subsurface_radius").X, Vector3.Zero), port("subsurface_scatter_anisotropy").X).AsVector128(),
                coat = Weighted(port("coat_color"), port("coat_weight")).AsVector128(),
                coat_roughness = Share(port("coat_roughness")),
                coat_ior = float.Clamp(port("coat_ior").X, 1f, 5f),
                coat_anisotropy = Stretched(port("coat_roughness_anisotropy"), port("geometry_coat_tangent"), outer),
                coat_darkening = Share(port("coat_darkening")),
                fuzz = Weighted(port("fuzz_color"), port("fuzz_weight")).AsVector128(),
                fuzz_roughness = Share(port("fuzz_roughness")),
                film_weight = Share(port("thin_film_weight")),
                film_thickness = float.Max(port(FilmThickness).X, 0f),
                film_ior = float.Clamp(port("thin_film_ior").X, 1f, 5f),
                emission = new Vector4(Vector3.Max(port("emission_color").AsVector3(), Vector3.Zero), float.Max(port("emission_luminance").X, 0f)).AsVector128(),
                opacity = Share(port("geometry_opacity")),
            },
            slope = MetallicRoughness.SlopeOf(normal.AsVector3()),
            coat_slope = MetallicRoughness.SlopeOf(outer.AsVector3()),
        };

        static float Part(float scattering, float extinction) => extinction > 0f ? float.Clamp(scattering / extinction, 0f, 1f) : 0f;
    }

    private static Vector64<float> Stretched(Vector4 strength, Vector4 tangent, Vector4 normal) {
        Vector3 facing = Unit(Kept(normal, 3)).AsVector3();
        Vector3 across = Vector3.Normalize(Vector3.UnitX - (facing * facing.X));
        Vector3 along = Vector3.Cross(facing, across);
        float turn = float.Atan2(Vector3.Dot(tangent.AsVector3(), along), Vector3.Dot(tangent.AsVector3(), across));
        return metal_surface_properties.SlopeMoment(Share(strength), Angle.FromRadians(-turn));
    }

    private static Vector4 Standard(Func<string, Vector4> port, string name) => name switch {
        "base_weight" => port("base"),
        "base_metalness" => port("metalness"),
        "base_diffuse_roughness" => port("diffuse_roughness"),
        "specular_weight" => port("specular"),
        "specular_roughness" => Widened(port("specular_roughness").X, port("specular_anisotropy").X),
        "specular_ior" => port("specular_IOR"),
        "specular_roughness_anisotropy" => port("specular_anisotropy"),
        "transmission_weight" => port("transmission"),
        "transmission_dispersion_scale" => new Vector4(port("transmission_dispersion").X > 0f ? 1f : 0f),
        "transmission_dispersion_abbe_number" => port("transmission_dispersion"),
        "subsurface_weight" => port("subsurface"),
        "subsurface_radius" => port("subsurface_scale"),
        "subsurface_radius_scale" => port("subsurface_radius"),
        "subsurface_scatter_anisotropy" => port("subsurface_anisotropy"),
        "fuzz_weight" => port("sheen"),
        "fuzz_color" => port("sheen_color"),
        "fuzz_roughness" => new Vector4(surface_sheen_fuzz(Share(port("sheen_roughness")))),
        "coat_weight" => port("coat"),
        "coat_roughness" => Widened(port("coat_roughness").X, port("coat_anisotropy").X),
        "coat_ior" => port("coat_IOR"),
        "coat_roughness_anisotropy" => port("coat_anisotropy"),
        "coat_darkening" => Vector4.Zero,
        "thin_film_weight" => new Vector4(port(FilmThickness).X > 0f ? 1f : 0f),
        FilmThickness => port(FilmThickness) / 1000f,
        "thin_film_ior" => port("thin_film_IOR"),
        "emission_luminance" => port("emission"),
        "geometry_opacity" => new Vector4(Vector3.Dot(port("opacity").AsVector3(), new Vector3(1f / 3f))),
        "geometry_thin_walled" => port("thin_walled"),
        "geometry_normal" => port("normal"),
        "geometry_coat_normal" => port("coat_normal"),
        "geometry_tangent" => Turned(port("tangent"), port("normal"), port("specular_rotation").X),
        "geometry_coat_tangent" => Turned(port("tangent"), port("coat_normal"), port("coat_rotation").X),
        _ => port(name),
    };

    private static Vector4 Widened(float roughness, float anisotropy) {
        float narrowing = 1f - float.Clamp(anisotropy, 0f, 0.98f);
        return new Vector4(roughness * float.Pow(0.5f * (narrowing + (1f / narrowing)), 0.25f));
    }

    private static Vector4 Turned(Vector4 tangent, Vector4 normal, float turns)
        => new(Vector3.Transform(tangent.AsVector3(), Quaternion.CreateFromAxisAngle(Unit(Kept(normal, 3)).AsVector3(), float.Tau * turns)), 0f);

    private static material_texel Gltf(material_texel start, Func<string, Vector4> port) {
        float elongation = port("anisotropy_strength").X;
        (float sin, float cos) = float.SinCos(-2f * port("anisotropy_rotation").X);
        float distance = port("attenuation_distance").X;
        return Joined(start, new MetallicRoughness {
            Body = port("base_color").AsVector3(), Metal = port("base_color").AsVector3(), Metalness = Share(port("metallic")), Index = float.Max(port("ior").X, 1f),
            Reflectance = Vector3.Min(port("specular_color").AsVector3() * surface_index_reflect(float.Max(port("ior").X, 1f)), Vector3.One) * port("specular").X,
            Opacity = (port("alpha_mode").X, port("alpha").X) switch { (0f, _) => 1f, (1f, var alpha) => alpha >= port("alpha_cutoff").X ? 1f : 0f, (_, var alpha) => alpha },
            Roughness = surface_elongation_roughness(Share(port("roughness")), elongation), Stretch = surface_elongation_stretch(Share(port("roughness")), elongation) * new Vector2(cos, sin),
            Slope = MetallicRoughness.SlopeOf(port("normal").AsVector3()), CoatSlope = MetallicRoughness.SlopeOf(port("clearcoat_normal").AsVector3()), Visibility = Share(port("occlusion")),
            Coat = CoatFinish.Plain(Share(port("clearcoat"))), CoatRoughness = Share(port("clearcoat_roughness")), Transmission = Share(port("transmission")),
            Attenuation = port("attenuation_color").AsVector3(), Depth = float.IsFinite(distance) ? distance : 0f, Dispersion = port("dispersion").X / 20f, Thickness = port("thickness").X,
            ThinWall = port("transmission").X > 0f && port("thickness").X <= 0f ? 1f : 0f, Sheen = port("sheen_color").AsVector3(), SheenRoughness = Share(port("sheen_roughness")),
            Film = Share(port("iridescence")), FilmThickness = port("iridescence_thickness").X / 1000f, FilmIndex = port("iridescence_ior").X, Emission = port("emissive").AsVector3() * port("emissive_strength").X,
        });
    }

    private static material_texel Preview(material_texel start, Func<string, Vector4> port) {
        float index = float.Max(port("ior").X, 1f);
        (Vector3 color, float metalness) = port("useSpecularWorkflow").X > 0f
            ? MetallicRoughness.Divided(port("diffuseColor").AsVector3(), port("specularColor").AsVector3()) : (port("diffuseColor").AsVector3(), Share(port("metallic")));
        return Joined(start, new MetallicRoughness {
            Body = color, Metal = color, Metalness = metalness, Index = index, Reflectance = new Vector3(surface_index_reflect(index)), Roughness = Share(port("roughness")),
            Opacity = port("opacityThreshold").X switch { > 0f and var threshold => port("opacity").X >= threshold ? 1f : 0f, _ => Share(port("opacity")) },
            Slope = MetallicRoughness.SlopeOf(port("normal").AsVector3()), CoatSlope = MetallicRoughness.SlopeOf(port("normal").AsVector3()), Visibility = Share(port("occlusion")),
            Coat = CoatFinish.Plain(Share(port("clearcoat"))), CoatRoughness = Share(port("clearcoatRoughness")), Attenuation = Vector3.One, Emission = port("emissiveColor").AsVector3(),
            FilmIndex = material_texel.Unformed.surface.film_ior,
        });
    }

    private static material_texel Joined(material_texel start, MetallicRoughness surface) {
        material_texel raised = surface.Texel(known: false);
        return start with { surface = raised.surface, slope = raised.slope, coat_slope = raised.coat_slope, visibility = raised.visibility };
    }

    private static material_texel Mixed(material_texel under, material_texel over, float share) {
        (metal_surface_properties a, metal_surface_properties b) = (under.surface, over.surface);
        (float body, float metal) = (Part(1f - a.conductor[3], 1f - b.conductor[3]), Part(a.conductor[3], b.conductor[3]));
        bool parted = a.roughness != b.roughness || a.anisotropy != b.anisotropy;
        (metal_surface_properties narrow, metal_surface_properties wide, float broad) = a.roughness <= b.roughness ? (a, b, share) : (b, a, 1f - share);
        Vector3 taken = Reflected(wide) * broad;
        Vector3 whole = Vector3.Max(taken + (Reflected(narrow) * (1f - broad)), new Vector3(1e-9f));
        Vector3 haze = taken / whole;
        float strongest = MetallicRoughness.Largest(haze);
        return under with {
            surface = a with {
                @base = Between(a.@base, b.@base, body),
                conductor = Between(a.conductor, b.conductor, metal).WithElement(3, float.Lerp(a.conductor[3], b.conductor[3], share)),
                edge = Vector3.Lerp(a.edge, b.edge, metal),
                conductor_weight = float.Lerp(a.conductor_weight, b.conductor_weight, metal),
                diffuse_roughness = float.Lerp(a.diffuse_roughness, b.diffuse_roughness, body),
                specular = Between(narrow.specular, parted ? narrow.specular : wide.specular, a.roughness <= b.roughness ? body : 1f - body),
                ior = float.Lerp(a.ior, b.ior, body),
                roughness = narrow.roughness,
                anisotropy = narrow.anisotropy,
                haze = parted ? new Vector4(strongest > 0f ? haze / strongest : Vector3.One, strongest).AsVector128() : Between(a.haze, b.haze, share),
                haze_roughness = parted ? wide.roughness : float.Lerp(a.haze_roughness, b.haze_roughness, share),
                haze_anisotropy = parted ? wide.anisotropy : a.haze_anisotropy + (share * (b.haze_anisotropy - a.haze_anisotropy)),
                transmission = Between(a.transmission, b.transmission, body),
                transmission_depth = float.Lerp(a.transmission_depth, b.transmission_depth, body),
                scattering = Between(a.scattering, b.scattering, body),
                dispersion = float.Lerp(a.dispersion, b.dispersion, body),
                thin_wall = float.Lerp(a.thin_wall, b.thin_wall, share),
                subsurface = Between(a.subsurface, b.subsurface, body),
                subsurface_radius = Between(a.subsurface_radius, b.subsurface_radius, body),
                coat = Between(a.coat, b.coat, share),
                coat_roughness = float.Lerp(a.coat_roughness, b.coat_roughness, share),
                coat_ior = float.Lerp(a.coat_ior, b.coat_ior, share),
                coat_darkening = float.Lerp(a.coat_darkening, b.coat_darkening, share),
                fuzz = Between(a.fuzz, b.fuzz, share),
                fuzz_roughness = float.Lerp(a.fuzz_roughness, b.fuzz_roughness, share),
                film_weight = float.Lerp(a.film_weight, b.film_weight, share),
                film_thickness = float.Lerp(a.film_thickness, b.film_thickness, share),
                film_ior = float.Lerp(a.film_ior, b.film_ior, share),
                emission = Between(a.emission, b.emission, share),
                opacity = float.Lerp(a.opacity, b.opacity, share),
            },
            slope = Vector2.Lerp(under.slope, over.slope, share),
            coat_slope = Vector2.Lerp(under.coat_slope, over.coat_slope, share),
        };

        float Part(float first, float second) => ((first * (1f - share)) + (second * share)) switch { > 0f and var both => second * share / both, _ => share };

        static Vector128<float> Between(Vector128<float> first, Vector128<float> second, float at) => first + (at * (second - first));

        static Vector3 Reflected(metal_surface_properties surface)
            => Vector3.Lerp(surface.specular.AsVector3() * (surface.specular[3] * surface_index_reflect(surface.ior)), surface.conductor.AsVector3() * surface.conductor_weight, surface.conductor[3]);
    }
}
