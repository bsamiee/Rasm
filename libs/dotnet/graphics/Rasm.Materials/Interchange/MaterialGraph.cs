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

    private sealed record Root(string Name, XElement Shader, Option<XElement> Displacement, Option<XElement> Material) {
        internal Seq<XElement> Reached { get; } = Beyond([], Shader.Cons(Displacement.ToSeq()) + Material.ToSeq());

        private static Seq<XElement> Beyond(Seq<XElement> known, Seq<XElement> edge) {
            Seq<XElement> held = (known + edge).Strict();
            Seq<XElement> found = edge.Bind(static node => toSeq(node.Elements())).Choose(Referenced).Distinct().Filter(node => !held.Exists(other => ReferenceEquals(other, node))).Strict();
            return found.IsEmpty ? held : Beyond(held, found);
        }
    }

    private static readonly double s_micrometer = (double)UnitsNet.Length.FromMicrometers(1d).Meters;
    private static readonly FrozenSet<string> s_images = FrozenSet.Create(StringComparer.Ordinal, "image", "tiledimage", "gltf_image", "gltf_colorimage", "gltf_normalmap", "UsdUVTexture");
    private static readonly FrozenSet<string> s_placed = FrozenSet.Create(StringComparer.Ordinal, "geompropvalue", "UsdPrimvarReader", "texcoord", "displacement", "surfacematerial", "nodegraph", "output");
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
        ("maxcomponent", ["in"], static (v, _) => new Vector4(SurfaceModel.Largest(v[0].AsVector3()))), ("mincomponent", ["in"], static (v, _) => new Vector4(float.Min(v[0].X, float.Min(v[0].Y, v[0].Z)))),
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

    private readonly Seq<Root> _roots;
    private readonly FrozenDictionary<XElement, PixelFrame> _pictures;
    private readonly PixelExtent _size;
    private readonly Func<(XElement Node, string Output), Option<Signal>> _outputs;

    private MaterialGraph(Seq<Root> roots, FrozenDictionary<XElement, PixelFrame> pictures) {
        (_roots, _pictures) = (roots, pictures);
        _size = toSeq(pictures.Values).Map(static picture => picture.Size).OrderByDescending(static size => (long)size.Width * size.Height).FirstOrDefault(PixelExtent.Validated(1, 1).ThrowIfFail());
        _outputs = memoUnsafe<(XElement Node, string Output), Option<Signal>>(row => Output(row.Node, row.Output));
    }

    internal static IO<MaterialGraph> Opened(XDocument document, Func<string, IO<PixelFrame>> open)
        => from roots in IO.lift(() => Roots(document))
           from located in IO.lift(() => roots.Bind(static root => root.Reached).Distinct().Filter(static node => s_images.Contains(node.Name.LocalName))
               .Choose(node => Located(node).Map(file => (Node: node, File: file, Space: Transformed(node)))).Strict())
           from pictures in located.Map(static row => row.File).Distinct().MapM(file => +(open(file).Map(frame => (File: file, Frame: Some(frame)))
               | @catch(static error => !error.Is(Errors.Cancelled), _ => IO.pure((File: file, Frame: Option<PixelFrame>.None)))))
           let opened = pictures.ToFrozenDictionary(static row => row.File, static row => row.Frame, StringComparer.Ordinal)
           let decoded = located.Map(static row => (row.File, row.Space)).Distinct().ToFrozenDictionary(static row => row, row => opened[row.File].Map(frame => row.Space.Match(
               Some: space => frame.Map(new PixelContent.Values(), space.Transform(ColorEncoding.LinearSrgb)), None: () => frame)))
           select new MaterialGraph(roots, located.Choose(row => decoded[(row.File, row.Space)].Map(frame => (row.Node, Frame: frame))).ToFrozenDictionary(static row => row.Node, static row => row.Frame));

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
        double scale = Scale(input) / (Name(input) is SurfaceModel.FilmThickness && input.Attribute("unit") is not null ? s_micrometer : 1d);
        return held.Map(signal => scale is 1d ? signal : signal.Map(value => value * (float)scale));
    }

    private static Option<XElement> Referenced(XElement input)
        => Optional((string?)input.Attribute("nodename")).Bind(name => Child(Scope(input), name)) || Optional((string?)input.Attribute("nodegraph")).Bind(name => Child(input.Document?.Root, name))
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
        (Option<WrapMode> across, Option<WrapMode> down) = (Edge("uaddressmode", "wrapS"), Edge("vaddressmode", "wrapT"));
        return Some((across.IfNone(WrapMode.Periodic), down.IfNone(WrapMode.Periodic))).Filter(_ => across.IsSome || down.IsSome);

        Option<WrapMode> Edge(string port, string usd) => (Port(node, port) || Port(node, usd)).Bind(static input => Optional((string?)input.Attribute("value"))).Bind(static text => MaterialExr.Address(text).ToOption());
    }

    private static MapPlacement Placed(Seq<XElement> images) {
        (WrapMode Across, WrapMode Down) edges = images.Choose(Edges).Head.IfNone((WrapMode.Periodic, WrapMode.Periodic));
        return images.Choose(static node => Port(node, "texcoord") || Port(node, "st")).Choose(Chart).Head.Match<MapPlacement>(
            Some: chart => new MapPlacement.Unwrapped(Some(chart)) { Edges = edges },
            None: () => new MapPlacement.Tile(images.Choose(static node => Port(node, "realworldimagesize")).Choose(static input => Optional((string?)input.Attribute("value")).Bind(Parsed)
                .Map(value => UnitsNet.Length.FromMeters(value.X * Scale(input)))).Head) { Edges = edges });

        static Option<string> Chart(XElement input) => Referenced(input).Bind(static node => node.Name.LocalName switch {
            "geompropvalue" => Port(node, "geomprop").Bind(static named => Optional((string?)named.Attribute("value"))),
            "UsdPrimvarReader" => Port(node, "varname").Bind(static named => Optional((string?)named.Attribute("value"))),
            _ => (Port(node, "texcoord") || Port(node, "in")).Bind(Chart),
        });
    }

    // --- [MATERIALS]

    private static Seq<Root> Roots(XDocument document) {
        Seq<XElement> materials = toSeq(document.Descendants("surfacematerial")).Strict();
        FrozenSet<string> used = document.Descendants("input").Select(static input => (string?)input.Attribute("nodename")).OfType<string>().ToFrozenSet(StringComparer.Ordinal);
        return materials.IsEmpty
            ? toSeq(document.Descendants()).Filter(node => (string?)node.Attribute("type") is "surfaceshader" && node.Name.LocalName is not ("input" or "output") && !used.Contains(Name(node)))
                .Map(shader => new Root(Name(shader), shader, Optional(document.Descendants("displacement").FirstOrDefault()), None)).Strict()
            : materials.Choose(static material => Port(material, "surfaceshader").Bind(Shown).Map(shader =>
                new Root(Name(material), shader, Port(material, "displacementshader").Bind(Shown), Some(material)))).Strict();
    }

    internal Fin<Seq<MaterialImport>> Materials => Fault.Unless(!_roots.IsEmpty, ImagingReason.NoSamples, "surfacematerial").Bind(_ => _roots.Traverse(Formed).As());

    private static Option<XElement> Shown(XElement input)
        => Referenced(input).Bind(found => found.Name.LocalName is "nodegraph" ? Outlet(found, (string?)input.Attribute("output")).Bind(Shown) : Some(found));

    private Fin<MaterialImport> Formed(Root root)
        => from description in MaterialExr.Read(root.Material.Bind(Statement).Bind(static text => Optional(JsonSerializer.Deserialize<ImmutableDictionary<string, string>>(text, JsonSerializerOptions.Strict)))
               .Map(static fields => toMap(fields.Select(static field => (field.Key, field.Value)))).IfNone(Map<string, string>()))
           from surface in Texel(root.Shader, SurfaceModel.Coated(description.Values)).ToFin(Fault.Of(ImagingReason.Unsupported, $"{root.Name}: {root.Shader.Name.LocalName}"))
           let height = root.Displacement.Bind(node => (Input(node, "displacement"), Input(node, "scale")).Apply(static (raised, scale) => Signal.From(static (v, _) => v[0] * v[1], 1, [raised, scale])).As())
           let shade = root.Material.Bind(material => Input(material, "occlusion"))
           let mixed = root.Reached.Exists(static node => node.Name.LocalName is "mix" && (string?)node.Attribute("type") is "surfaceshader")
           let written = (root.Reached.Bind(static node => SurfaceModel.Listed.TryGetValue(node.Name.LocalName, out SurfaceModel? model) ? model.Stated(name => Port(node, name).IsSome) : [])
               + height.Map(static _ => material_property.height).ToSeq() + shade.Map(static _ => material_property.visibility).ToSeq()
               + (mixed ? Seq(material_property.haze, material_property.haze_roughness, material_property.haze_anisotropy) : [])).Distinct().Strict()
           from maps in MaterialMaps.Of(_size, new Rectangle(0, 0, _size.Width, _size.Height), written, index => Sampled(surface(description.Values.Texel, index), index, height, shade))
           from whole in description.Completed(maps, written)
           let images = root.Reached.Filter(static node => s_images.Contains(node.Name.LocalName)).Strict()
           select new MaterialImport(root.Name, whole.Placement is MapPlacement.Constant || description.Across.IsSome ? whole : whole with { Placement = Placed(images) },
               (root.Reached.Map(static node => node.Name.LocalName).Filter(static category => !s_operations.ContainsKey(category) && !SurfaceModel.Listed.ContainsKey(category) && !s_images.Contains(category)
                       && !s_placed.Contains(category) && category is not "swizzle")
                   + images.Filter(node => !_pictures.ContainsKey(node)).Choose(Located)
                   + images.Filter(IsColor).Choose(static node => Written(node, "file")).Choose(Stated).Filter(static space => !s_spaces.ContainsKey(space) && !s_untransformed.Contains(space))).Distinct().Strict());

    private static material_texel Sampled(material_texel texel, int index, Option<Signal> height, Option<Signal> shade) {
        float raised = height.Map(signal => signal.At(index).X).IfNone(texel.height);
        return texel with { height = raised, coat_height = raised, visibility = shade.Map(signal => signal.At(index).X).IfNone(texel.visibility) };
    }

    private Option<Func<material_texel, int, material_texel>> Texel(XElement shader, Option<metal_surface_properties> coated) => shader.Name.LocalName switch {
        "mix" => (Port(shader, "bg").Bind(Shown).Bind(under => Texel(under, coated)), Port(shader, "fg").Bind(Shown).Bind(over => Texel(over, coated)), Input(shader, "mix")).Apply(static (under, over, share) =>
            (Func<material_texel, int, material_texel>)((start, index) => SurfaceModel.Mixed(under(start, index), over(start, index), share.At(index).X))).As(),
        var category when SurfaceModel.Listed.TryGetValue(category, out SurfaceModel? model) => Some(Raised(shader, model, coated)),
        _ => None,
    };

    private Func<material_texel, int, material_texel> Raised(XElement shader, SurfaceModel model, Option<metal_surface_properties> coated) {
        FrozenDictionary<string, Signal> ports = (toSeq(shader.Elements("input")) + Definition(shader).ToSeq().Bind(static definition => toSeq(definition.Elements("input")))).Map(Name).Distinct()
            .Choose(name => Input(shader, name).Map(signal => (Name: name, Signal: signal))).ToFrozenDictionary(static row => row.Name, static row => row.Signal, StringComparer.Ordinal);
        return (start, index) => model.Raise(start, name => ports.TryGetValue(name, out Signal? signal) ? signal.At(index) : Vector4.Zero, coated);
    }
}
