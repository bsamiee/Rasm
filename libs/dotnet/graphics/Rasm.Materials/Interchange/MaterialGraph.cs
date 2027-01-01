using System.Collections.Generic;
using System.Drawing;
using System.Globalization;
using System.Numerics;
using System.Numerics.Tensors;
using System.Resources;
using System.Runtime.InteropServices;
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

internal sealed record MaterialExpression(Seq<XAttribute> Attributes, Seq<XElement> Nodes) {
    internal const string StatementAttribute = "statement";
    internal const string GainAttribute = "gain";
    private static readonly XElement s_surface = Library("open_pbr_surface.mtlx");
    private static readonly XElement s_standard = Library("stdlib_defs.mtlx");
    private static readonly ImmutableArray<XElement> s_libraries = [s_surface, s_standard, Library("pbrlib_defs.mtlx"), Library("standard_surface.mtlx"), Library("gltf_pbr.mtlx"), Library("usd_preview_surface.mtlx")];

    private static readonly ImmutableArray<XElement> s_definitions = [
        .. s_libraries.SelectMany(static library => library.Elements("nodedef").Select(node => Inherited(library, node))).OrderByDescending(static node => (bool?)node.Attribute("isdefaultversion") ?? true),
    ];

    private static readonly FrozenDictionary<string, XElement> s_named = s_definitions.ToFrozenDictionary(Name, StringComparer.Ordinal);
    private static readonly ILookup<string, XElement> s_categories = s_definitions.ToLookup(static node => MaterialLibrary.Text(Optional((string?)node.Attribute("node"))), StringComparer.Ordinal);
    private static readonly Seq<XElement> s_graphs = toSeq(s_libraries).Bind(Implementations).Strict();

    private static readonly FrozenDictionary<string, double> s_units = s_standard.Elements("unitdef").SelectMany(static node => node.Elements("unit"))
        .ToFrozenDictionary(Name, static node => (double?)node.Attribute("scale") ?? 1d, StringComparer.Ordinal);

    internal static string Version => s_surface.Attribute("version")!.Value;
    internal static XElement Surface { get; } = s_surface.Elements("nodedef").Single(static node => (bool?)node.Attribute("isdefaultversion") is true);

    internal Option<Vector4> Constant { get; private init; }
    internal Option<float> Number => Constant.Map(static value => value.X);

    private static XElement Library(string name) {
        using Stream source = typeof(MaterialExpression).Assembly.GetManifestResourceStream(name) ?? throw new MissingManifestResourceException(name);
        return XElement.Load(source);
    }

    private static XElement Inherited(XElement library, XElement definition)
        => Optional((string?)definition.Attribute("inherit")).Bind(name => toSeq(library.Elements("nodedef")).Find(node => string.Equals(Name(node), name, StringComparison.Ordinal))).Match(
            Some: parent => Merged(definition, Inherited(library, parent)), None: () => definition);

    private static XElement Merged(XElement own, XElement other)
        => new(own.Name, own.Attributes(), own.Elements(), other.Elements().Where(held => !own.Elements(held.Name).Any(stated => string.Equals(Name(stated), Name(held), StringComparison.Ordinal))));

    // --- [DEFINITIONS]

    internal static string Name(XElement element) => element.Attribute("name")?.Value ?? throw new InvalidDataException(element.Name.LocalName);
    internal static Option<XElement> Described(string identifier) => Optional(s_named.GetValueOrDefault(identifier)) || toSeq(s_categories[identifier.Split('_')[0]]).Head;

    internal static Option<XElement> Port(XElement node, string name)
        => toSeq(node.Elements("input")).Find(port => string.Equals(Name(port), name, StringComparison.Ordinal));

    internal static ImmutableArray<string> Operands(string category)
        => [.. s_categories[category].Where(static definition => (string?)definition.Attribute("nodegroup") is not "geometric")
            .SelectMany(static definition => definition.Elements("input")).Where(static input => (string?)input.Attribute("type") is not "string")
            .Select(Name).Distinct(StringComparer.Ordinal)];

    internal static Option<XElement> Definition(XElement node)
        => Optional((string?)node.Attribute("nodedef")).Bind(static name => Optional(s_named.GetValueOrDefault(name)))
            || Typed(toSeq(s_categories[node.Name.LocalName]), node);

    private static Option<XElement> Typed(Seq<XElement> definitions, XElement node)
        => definitions.Find(definition => definition.Elements("output").Any(output => string.Equals((string?)output.Attribute("type"), (string?)node.Attribute("type"), StringComparison.Ordinal))) || definitions.Head;

    internal static XDocument Expanded(XDocument document, Func<string, bool> known) {
        (Seq<XElement> definitions, Seq<XElement> graphs) = (toSeq(document.Descendants("nodedef")).Strict(), Implementations(document.Root));
        return new(Whole(document.Root!));

        XElement Whole(XElement node) => Defined(node).Match(
            Some: found => Whole(new XElement("nodegraph", node.Attributes(), Merged(node, found.Definition).Elements("input"), found.Graph.Elements())),
            None: () => new XElement(node.Name, node.Attributes(), node.Elements().Where(child => child.Name.LocalName is not "nodedef" && !graphs.Exists(graph => ReferenceEquals(graph, child))).Select(Whole)));

        Option<(XElement Definition, XElement Graph)> Defined(XElement node)
            => from category in Some(node.Name.LocalName).Filter(category => !known(category))
               from definition in definitions.Find(held => string.Equals(Name(held), (string?)node.Attribute("nodedef"), StringComparison.Ordinal))
                   || Typed(definitions.Filter(held => string.Equals((string?)held.Attribute("node"), category, StringComparison.Ordinal)), node) || Definition(node)
               from graph in (graphs + s_graphs).Find(held => string.Equals((string?)held.Attribute("nodedef"), Name(definition), StringComparison.Ordinal))
               select (definition, graph);
    }

    private static Seq<XElement> Implementations(XElement? library) => toSeq(library?.Elements("nodegraph") ?? []).Filter(static graph => graph.Attribute("nodedef") is not null).Strict();

    internal static double Scale(XElement input) => ((double?)input.Attribute(GainAttribute) ?? 1d) * Optional((string?)input.Attribute("unit")).Bind(static name => s_units.TryGetValue(name, out double scale) ? Some(scale) : None).IfNone(1d);

    internal static Option<Vector4> Parsed(string text)
        => text switch {
            "true" => Some(Vector4.One),
            "false" => Some(Vector4.Zero),
            _ => toSeq(text.Split(',', StringSplitOptions.TrimEntries)).Traverse(static lane =>
                float.TryParse(lane, NumberStyles.Float, CultureInfo.InvariantCulture, out float value) ? Some(value) : None).As().Bind(Components),
        };

    // --- [VALUES]

    private static Option<Vector4> Components(Seq<float> lanes) => lanes switch {
        [var single] => Some(new Vector4(single)),
        [var x, var y] => Some(new Vector4(x, y, 0f, 0f)),
        [var x, var y, var z] => Some(new Vector4(x, y, z, 1f)),
        [var x, var y, var z, var w] => Some(new Vector4(x, y, z, w)),
        _ => None,
    };

    internal static MaterialExpression Value(string text, Option<Vector4> constant = default) => new([new XAttribute("value", text)], []) { Constant = constant };
    internal static MaterialExpression Value(bool value) => value ? Value("true", Vector4.One) : Value("false", Vector4.Zero);
    internal static MaterialExpression Value(Vector3 value) => Value(value.X, value.Y, value.Z);

    internal static MaterialExpression Value(params ReadOnlySpan<float> lanes) {
        Seq<float> values = Seq(lanes);
        return Value(string.Join(", ", values.Map(static lane => lane.ToString("R", CultureInfo.InvariantCulture))), Components(values));
    }

    internal bool IsDefault(XElement definition, string port)
        => Nodes.IsEmpty && Attributes.Count is 1 && Constant.IsSome && Port(definition, port).Bind(static input => Optional((string?)input.Attribute("value"))).Bind(Parsed) == Constant;

    internal MaterialExpression Distance() => this with { Attributes = [.. Attributes, new XAttribute("unittype", "distance"), new XAttribute("unit", "meter")] };

    // --- [NODES]

    internal static MaterialExpression ImageNode(string name, string type, string file, bool color, (WrapMode Across, WrapMode Down) edges,
        Option<MaterialExpression> chart, Option<MaterialExpression> repeat = default) {
        MaterialExpression location = new([new XAttribute("value", file), .. color ? Seq(new XAttribute("colorspace", "srgb_texture")) : []], []);
        return repeat.Match(
            Some: size => Named($"ND_tiledimage_{type}", name, ("file", location), ("realworldimagesize", size), ("realworldtilesize", size)),
            None: () => Named($"ND_image_{type}", name, [
                ("file", location), ("uaddressmode", Wrapped(edges.Across)), ("vaddressmode", Wrapped(edges.Down)), .. chart.Map(static value => ("texcoord", value)).ToSeq(),
            ]));

        static MaterialExpression Wrapped(WrapMode wrap) => Value(wrap is WrapMode.TransparentBlack ? "constant" : MaterialExr.AddressMode(wrap));
    }

    internal static MaterialExpression Apply(string definition, string name, params Seq<MaterialExpression> arguments) {
        XElement node = s_named[definition];
        Seq<XElement> ports = toSeq(node.Elements("input"));
        return Bound(node, name, arguments.Map((value, index) => (ports[index], value)));
    }

    internal static MaterialExpression Named(string definition, string name, params Seq<(string Port, MaterialExpression Value)> arguments)
        => Named(s_named[definition], name, arguments);

    internal static MaterialExpression Named(XElement definition, string name, Seq<(string Port, MaterialExpression Value)> arguments) {
        HashMap<string, MaterialExpression> values = HashMap<string, MaterialExpression>().AddOrUpdateRange(arguments);
        return Bound(definition, name, toSeq(definition.Elements("input")).Choose(port => values.Find(Name(port)).Map(value => (port, value))));
    }

    private static MaterialExpression Bound(XElement definition, string name, Seq<(XElement Port, MaterialExpression Value)> inputs) {
        XElement node = new((string)definition.Attribute("node")!, new XAttribute("name", name), new XAttribute("nodedef", Name(definition)), definition.Elements("output").Single().Attribute("type"),
            inputs.Map(static row => new XElement("input", row.Port.Attribute("name"), row.Port.Attribute("type"),
                row.Value.Attributes, row.Port.Attributes().Where(attribute => attribute.Name.LocalName is "unittype" or "unit"
                    && !row.Value.Attributes.Exists(stated => stated.Name == attribute.Name)))));
        return new([new XAttribute("nodename", name)], inputs.Bind(static row => row.Value.Nodes).Add(node));
    }

    // --- [DOCUMENTS]

    internal XDocument Document(string name, Option<MaterialExpression> height, Option<MaterialExpression> visibility, string statement) {
        MaterialExpression surface = Named("ND_surfacematerial", name, [
            ("surfaceshader", this),
            .. height.Map(static value => ("displacementshader", Apply("ND_displacement_float", "relief", value.Distance()))).ToSeq(),
        ]);
        Seq<MaterialExpression> occlusion = visibility.Filter(static value => value.Number != Some(1f))
            .Map(static value => value.Nodes.IsEmpty ? Apply("ND_constant_float", "visibility", value) : value).ToSeq();
        XElement material = new(surface.Nodes[^1]);
        material.Add(new XAttribute(StatementAttribute, statement));
        return new(new XElement(s_surface.Name, s_surface.Attribute("version"), new XAttribute("colorspace", "lin_rec709"),
            new XElement("attributedef", new XAttribute("name", $"AD_{StatementAttribute}"), new XAttribute("attrname", StatementAttribute),
                new XAttribute("type", "string"), new XAttribute("value", ""), new XAttribute("elements", material.Name.LocalName)),
            (surface.Nodes.Take(surface.Nodes.Count - 1) + occlusion.Bind(static value => value.Nodes)).DistinctBy(Name, StringComparer.Ordinal),
            occlusion.Map(static value => new XElement("output", new XAttribute("name", "occlusion"), new XAttribute("type", "float"), value.Attributes)), material));
    }
}

internal sealed class MaterialGraph {
    private sealed record Signal(Func<int, Vector4> At, bool Varies) {
        internal static Signal Of(Vector4 value) => new(_ => value, Varies: false);

        internal static Signal From(Func<ReadOnlySpan<Vector4>, int, Vector4> operation, int lanes, ImmutableArray<Signal> inputs) {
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

    private sealed record Root(string Name, XElement Shader, Option<XElement> Displacement, Option<XElement> Material, Option<XElement> Occlusion, Seq<XElement> Reached = default) {
        internal IO<Root> Connected => GraphSearch.Reach(Shader.Cons(Displacement.ToSeq()) + Material.ToSeq() + Occlusion.Bind(Referenced).ToSeq(),
            static node => IO.pure(node), static (_, node) => toSeq(node.Elements()).Choose(Referenced)).Map(found => this with { Reached = found.Vertices });
    }

    private static readonly double s_micrometer = (double)UnitsNet.Length.FromMicrometers(1d).Meters;
    private static readonly FrozenSet<string> s_images = FrozenSet.Create(StringComparer.Ordinal, "image", "tiledimage");
    private static readonly FrozenSet<string> s_placed = FrozenSet.Create(StringComparer.Ordinal, "geompropvalue", "UsdPrimvarReader", "texcoord", "place2d", "UsdTransform2d", "displacement", "surfacematerial", "nodegraph", "input", "output");
    private static readonly FrozenSet<string> s_untransformed = FrozenSet.Create(StringComparer.Ordinal, "lin_rec709", "raw", "none", "data", "");

    private static readonly FrozenDictionary<string, ColorEncoding> s_spaces = new Dictionary<string, ColorEncoding>(StringComparer.Ordinal) {
        ["srgb_texture"] = ColorEncoding.Srgb, ["srgb_rec709_scene"] = ColorEncoding.Srgb, ["sRGB"] = ColorEncoding.Srgb,
        ["acescg"] = ColorEncoding.Linear(Gamut.Acescg), ["lin_ap1"] = ColorEncoding.Linear(Gamut.Acescg), ["lin_displayp3"] = ColorEncoding.Linear(Gamut.DisplayP3),
        ["srgb_displayp3"] = ColorEncoding.Srgb with { Gamut = Gamut.DisplayP3 }, ["srgb_p3d65_scene"] = ColorEncoding.Srgb with { Gamut = Gamut.DisplayP3 },
        ["g22_rec709"] = new(Gamut.StandardRgb, Transfer.Gamma.Of(2.2f).ThrowIfFail()), ["g22_rec709_scene"] = new(Gamut.StandardRgb, Transfer.Gamma.Of(2.2f).ThrowIfFail()),
        ["g18_rec709"] = new(Gamut.StandardRgb, Transfer.Gamma.Of(1.8f).ThrowIfFail()), ["g22_ap1"] = new(Gamut.Acescg, Transfer.Gamma.Of(2.2f).ThrowIfFail()), ["rec709_display"] = new(Gamut.StandardRgb, Transfer.Gamma.Rec709),
    }.ToFrozenDictionary(StringComparer.Ordinal);

    private static readonly FrozenDictionary<string, (ImmutableArray<string> Ports, Func<ReadOnlySpan<Vector4>, int, Vector4> Apply)> s_operations = new (string Node, Func<ReadOnlySpan<Vector4>, int, Vector4> Apply)[] {
        ("constant", static (v, _) => v[0]), ("dot", static (v, _) => v[0]), ("convert", static (v, _) => v[0]),
        ("add", static (v, _) => v[0] + v[1]), ("subtract", static (v, _) => v[0] - v[1]),
        ("multiply", static (v, _) => v[0] * v[1]), ("divide", static (v, _) => v[0] / v[1]),
        ("modulo", static (v, _) => v[0] - v[1] * Vector128.Floor((v[0] / v[1]).AsVector128()).AsVector4()), ("invert", static (v, _) => v[1] - v[0]),
        ("absval", static (v, _) => Vector4.Abs(v[0])), ("floor", static (v, _) => Vector128.Floor(v[0].AsVector128()).AsVector4()), ("ceil", static (v, _) => Vector128.Ceiling(v[0].AsVector128()).AsVector4()),
        ("round", static (v, _) => Vector4.Round(v[0])), ("sign", static (v, _) => Each(v[0], static lane => float.Sign(lane))),
        ("power", static (v, _) => Paired(v[0], v[1], float.Pow)), ("safepower", static (v, _) => Paired(v[0], v[1], SignedPower)),
        ("sqrt", static (v, _) => Vector4.SquareRoot(v[0])), ("ln", static (v, _) => Vector4.Log(v[0])), ("exp", static (v, _) => Vector4.Exp(v[0])),
        ("sin", static (v, _) => Vector4.Sin(v[0])), ("cos", static (v, _) => Vector4.Cos(v[0])), ("tan", static (v, _) => Each(v[0], float.Tan)),
        ("asin", static (v, _) => Each(v[0], float.Asin)), ("acos", static (v, _) => Each(v[0], float.Acos)), ("atan2", static (v, _) => Paired(v[0], v[1], float.Atan2)),
        ("min", static (v, _) => Vector4.Min(v[0], v[1])), ("max", static (v, _) => Vector4.Max(v[0], v[1])),
        ("clamp", static (v, _) => Vector4.Clamp(v[0], v[1], v[2])), ("mix", static (v, _) => Vector4.Lerp(v[1], v[0], v[2])),
        ("remap", static (v, _) => v[3] + (v[0] - v[1]) / (v[2] - v[1]) * (v[4] - v[3])),
        ("range", static (v, _) => {
            Vector4 share = Paired((v[0] - v[1]) / (v[2] - v[1]), Vector4.One / v[3], SignedPower);
            Vector4 placed = v[4] + share * (v[5] - v[4]);
            return v[6].X > 0f ? Vector4.Clamp(placed, Vector4.Min(v[4], v[5]), Vector4.Max(v[4], v[5])) : placed;
        }),
        ("smoothstep", static (v, _) => {
            Vector4 share = Vector4.Clamp((v[0] - v[1]) / (v[2] - v[1]), Vector4.Zero, Vector4.One);
            return share * share * (new Vector4(3f) - share * 2f);
        }),
        ("contrast", static (v, _) => (v[0] - v[2]) * v[1] + v[2]),
        ("saturate", static (v, _) => Vector4.Lerp(new Vector4(new Vector3(Vector3.Dot(v[0].AsVector3(), v[2].AsVector3())), v[0].W), v[0], v[1].X)),
        ("luminance", static (v, _) => new Vector4(new Vector3(Vector3.Dot(v[0].AsVector3(), v[1].AsVector3())), v[0].W)),
        ("dotproduct", static (v, lanes) => new Vector4(Vector4.Dot(Kept(v[0], lanes), Kept(v[1], lanes)))),
        ("magnitude", static (v, lanes) => new Vector4(Kept(v[0], lanes).Length())), ("normalize", static (v, lanes) => Unit(Kept(v[0], lanes))),
        ("maxcomponent", static (v, lanes) => new Vector4(TensorPrimitives.Max(MemoryMarshal.Cast<Vector4, float>(v)[..lanes]))),
        ("mincomponent", static (v, lanes) => new Vector4(TensorPrimitives.Min(MemoryMarshal.Cast<Vector4, float>(v)[..lanes]))),
        ("crossproduct", static (v, _) => new Vector4(Vector3.Cross(v[0].AsVector3(), v[1].AsVector3()), 0f)),
        ("combine2", static (v, _) => new Vector4(v[0].X, v[1].X, 0f, 0f)), ("combine3", static (v, _) => new Vector4(v[0].X, v[1].X, v[2].X, 1f)),
        ("combine4", static (v, _) => new Vector4(v[0].X, v[1].X, v[2].X, v[3].X)),
        ("separate2", static (v, _) => v[0]), ("separate3", static (v, _) => v[0]), ("separate4", static (v, _) => v[0]),
        ("extract", static (v, _) => new Vector4(v[0][int.Clamp((int)v[1].X, 0, 3)])),
        ("ifgreater", static (v, _) => v[0].X > v[1].X ? v[2] : v[3]), ("ifgreatereq", static (v, _) => v[0].X >= v[1].X ? v[2] : v[3]),
        ("ifequal", static (v, _) => v[0].X == v[1].X ? v[2] : v[3]),
        ("normalmap", static (v, _) => {
            Vector3 direction = v[0].AsVector3() == Vector3.Zero ? Vector3.UnitZ : v[0].AsVector3() * 2f - Vector3.One;
            return Unit(Kept(v[3] * (direction.X * v[1].X) + v[4] * (direction.Y * v[1].Y) + v[2] * direction.Z, 3));
        }),
        ("normal", static (_, _) => Vector4.UnitZ), ("tangent", static (_, _) => Vector4.UnitX), ("bitangent", static (_, _) => Vector4.UnitY),
        ("rotate3d", static (v, _) => new Vector4(Vector3.Transform(v[0].AsVector3(), Quaternion.CreateFromAxisAngle(Unit(Kept(v[2], 3)).AsVector3(), float.DegreesToRadians(v[1].X))), 0f)),
    }.ToFrozenDictionary(static row => row.Node, static row => (Operands(row.Node), row.Apply), StringComparer.Ordinal);

    private readonly FrozenDictionary<XElement, PixelFrame> _pictures;
    private readonly PixelExtent _size;
    private readonly Func<(XElement Node, string Output), Option<Signal>> _outputs;

    private MaterialGraph(FrozenDictionary<XElement, PixelFrame> pictures) {
        _pictures = pictures;
        _size = pictures.Values.MaxBy(static picture => picture.View.Length)?.Size ?? PixelExtent.Single;
        _outputs = memoUnsafe<(XElement Node, string Output), Option<Signal>>(row => Output(row.Node, row.Output));
    }

    internal static IO<Seq<MaterialImport>> Read(XDocument document, Func<string, IO<PixelFrame>> open)
        => from roots in IO.lift(() => Roots(Expanded(document, IsKnown))).Bind(static found => found.MapM(static root => root.Connected))
           from located in IO.lift(() => roots.Bind(static root => root.Reached).Distinct().Filter(static node => s_images.Contains(node.Name.LocalName))
               .Choose(node => Located(node).Map(file => (Node: node, File: file, Space: Transformed(node)))).Strict())
           from pictures in located.Map(static row => row.File).Distinct().ChooseM(file =>
               open(file).Map(frame => Some((File: file, Frame: frame))) | @catch(static error => !error.IsCancellation, static _ => IO.pure(Option<(string File, PixelFrame Frame)>.None)))
           let opened = pictures.ToFrozenDictionary(static row => row.File, static row => row.Frame, StringComparer.Ordinal)
           let decoded = memoUnsafe<(string File, Option<ColorEncoding> Space), PixelFrame>(row => row.Space.Match(
               Some: space => opened[row.File].Map(new PixelContent.Values(), space.Transform(ColorEncoding.LinearSrgb)), None: () => opened[row.File]))
           let graph = new MaterialGraph(located.Filter(row => opened.ContainsKey(row.File)).ToFrozenDictionary(static row => row.Node, row => decoded((row.File, row.Space))))
           from materials in IO.lift(() => roots.Traverse(graph.Formed).As())
           select materials;

    // --- [PICTURES]

    private static bool IsKnown(string category) => s_operations.ContainsKey(category) || SurfaceModel.Listed.ContainsKey(category) || s_images.Contains(category) || s_placed.Contains(category) || category is "swizzle";

    private static Option<string> Located(XElement node)
        => from file in Port(node, "file").Map(Written)
           from name in Optional((string?)file.Attribute("value")).Filter(static name => name.Length > 0)
           select string.Concat(file.AncestorsAndSelf().Reverse().Select(static ancestor => (string?)ancestor.Attribute("fileprefix"))) + name;

    private static Option<ColorEncoding> Transformed(XElement node) => Some(node).Filter(IsColor).Bind(static held => Port(held, "file")).Map(Written).Bind(Space);

    private static bool IsColor(XElement element) => (string?)element.Attribute("type") is "color3" or "color4";
    private static Option<string> Stated(XElement element) => Optional(element.AncestorsAndSelf().Select(static held => (string?)held.Attribute("colorspace")).FirstOrDefault(static space => space is not null));
    private static Option<ColorEncoding> Space(XElement element) => Stated(element).Bind(EncodingOf).Filter(static space => space != ColorEncoding.LinearSrgb);
    private static Option<ColorEncoding> EncodingOf(string name) => Optional(s_spaces.GetValueOrDefault(name)) || Gamut.OfInterop(name).Map(ColorEncoding.Linear);

    // --- [SIGNALS]

    private Option<Signal> Input(XElement node, string name)
        => Port(node, name).Bind(Source) || Definition(node).Bind(definition => Port(definition, name)).Bind(Literal);

    private Option<Signal> Source(XElement input) {
        Option<Signal> held = Interface(input).Bind(Source) || Referenced(input).Bind(found => _outputs((found, (string?)input.Attribute("output") ?? "out"))) || Literal(input);
        double scale = Scale(input) / (Name(input) is SurfaceModel.FilmThickness && input.Attribute("unit") is not null ? s_micrometer : 1d);
        return held.Map(signal => Swizzled(signal, (string?)input.Attribute("channels"))).Map(signal => scale is 1d ? signal : signal.Map(value => value * (float)scale));
    }

    private static Option<XElement> Referenced(XElement input)
        => Optional((string?)input.Attribute("nodename")).Bind(name => Child(Scope(input), name)) || Optional((string?)input.Attribute("nodegraph")).Bind(name => Child(input.Document?.Root, name))
            || Interface(input).Bind(Referenced);

    private static Option<XElement> Interface(XElement input)
        => from name in Optional((string?)input.Attribute("interfacename"))
           from graph in Optional(Scope(input)?.AncestorsAndSelf("nodegraph").FirstOrDefault())
           from port in Port(graph, name)
           select port;

    private static XElement Written(XElement input) => Interface(input).Map(Written).IfNone(input);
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

    private Option<Signal> Output(XElement node, string output) {
        string? component = output switch {
            "outx" or "outy" or "outz" or "outw" or "outr" or "outg" or "outb" or "outa" => output[^1..],
            "r" or "g" or "b" or "a" => output,
            _ => null,
        };
        return node.Name.LocalName switch {
            "nodegraph" => Outlet(node, output).Bind(Source),
            "swizzle" => (Input(node, "in"), Port(node, "channels").Map(Written).Bind(static input => Optional((string?)input.Attribute("value")))).Apply(Swizzled).As(),
            var category when s_images.Contains(category) => Optional(_pictures.GetValueOrDefault(node)).Map(picture => Swizzled(Pictured(node, picture), component)),
            var category when s_operations.TryGetValue(category, out (ImmutableArray<string> Ports, Func<ReadOnlySpan<Vector4>, int, Vector4> Apply) operation) => toSeq(operation.Ports).Traverse(port => Input(node, port)).As()
                .Map(inputs => Swizzled(Signal.From(operation.Apply, Lanes(node, operation.Ports), [.. inputs]), component)),
            var category when !IsKnown(category) => toSeq(node.Elements("input")).Filter(input => string.Equals((string?)input.Attribute("type"), (string?)node.Attribute("type"), StringComparison.Ordinal)).Choose(Source).Head,
            _ => None,
        };
    }

    private Signal Pictured(XElement node, PixelFrame picture) {
        Func<int, Vector4> sample = picture.Resampled(_size, Edges(node).IfNone((WrapMode.Periodic, WrapMode.Periodic)));
        return new((string?)node.Attribute("type") is "float" ? index => new Vector4(sample(index).X) : sample, Varies: true);
    }

    private static int Lanes(XElement node, ImmutableArray<string> ports)
        => toSeq(ports).Head.Bind(name => Port(node, name) || Definition(node).Bind(definition => Port(definition, name))).Map(static input => (string?)input.Attribute("type") switch {
            "vector2" => 2,
            "color3" or "vector3" => 3,
            "color4" or "vector4" => 4,
            _ => 1,
        }).IfNone(4);

    private static Signal Swizzled(Signal signal, string? channels) {
        if (string.IsNullOrEmpty(channels)) return signal;
        Vector128<int> lanes = channels.Length is 1 ? Vector128.Create(Lane(0)) : Vector128.Create(Lane(0), Lane(1), Lane(2), Lane(3));
        Vector128<float> ones = Vector128.Equals(lanes, Vector128.Create(-1)).AsSingle() & Vector128.Create(1f);
        return signal.Map(value => (Vector128.Shuffle(value.AsVector128(), lanes) | ones).AsVector4());

        int Lane(int index) => index >= channels.Length ? (index is 3 ? -1 : -2) : channels[index] switch {
            'r' or 'x' => 0,
            'g' or 'y' => 1,
            'b' or 'z' => 2,
            'a' or 'w' => 3,
            '1' => -1,
            _ => -2,
        };
    }

    private static Vector4 Each(Vector4 value, Func<float, float> change) => new(change(value.X), change(value.Y), change(value.Z), change(value.W));
    private static Vector4 Paired(Vector4 first, Vector4 second, Func<float, float, float> join) => new(join(first.X, second.X), join(first.Y, second.Y), join(first.Z, second.Z), join(first.W, second.W));
    private static Vector4 Kept(Vector4 value, int lanes) => new(value.X, lanes > 1 ? value.Y : 0f, lanes > 2 ? value.Z : 0f, lanes > 3 ? value.W : 0f);
    private static Vector4 Unit(Vector4 value) => value.Length() switch { > 0f and var length => value / length, _ => Vector4.Zero };
    private static float SignedPower(float value, float power) => value is 0f || power is 1f ? value : float.CopySign(float.Pow(float.Abs(value), power), value);

    // --- [PLACEMENT]

    private static Option<(WrapMode Across, WrapMode Down)> Edges(XElement node) {
        (Option<WrapMode> across, Option<WrapMode> down) = (Edge("uaddressmode"), Edge("vaddressmode"));
        return Some((across.IfNone(WrapMode.Periodic), down.IfNone(WrapMode.Periodic))).Filter(_ => across.IsSome || down.IsSome);

        Option<WrapMode> Edge(string port) => Port(node, port).Map(Written).Bind(static input => Optional((string?)input.Attribute("value"))).Bind(static text => MaterialExr.Address(text).ToOption());
    }

    private bool Moves(XElement node)
        => node.Name.LocalName is "place2d" or "UsdTransform2d" or "tiledimage" && Definition(node).ToSeq().Bind(static definition => toSeq(definition.Elements("input")))
            .Filter(static port => Name(port) is "scale" or "rotate" or "rotation" or "offset" or "translation" or "uvtiling" or "uvoffset")
            .Exists(port => Input(node, Name(port)).Map(static held => held.At(0).AsVector2()) != Literal(port).Map(static held => held.At(0).AsVector2()));

    private static MapPlacement Placed(Seq<XElement> images) {
        (WrapMode Across, WrapMode Down) edges = images.Choose(Edges).Head.IfNone((WrapMode.Periodic, WrapMode.Periodic));
        return images.Choose(static node => Port(node, "texcoord")).Choose(Chart).Head.Match<MapPlacement>(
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
        Option<XElement> occlusion = materials.Count is 1
            ? toSeq(document.Root?.Elements("output") ?? []).Find(static output => (string?)output.Attribute("name") is "occlusion") : None;
        FrozenSet<string> used = document.Descendants("input").Select(static input => (string?)input.Attribute("nodename")).OfType<string>().ToFrozenSet(StringComparer.Ordinal);
        return materials.IsEmpty
            ? toSeq(document.Descendants()).Filter(node => (string?)node.Attribute("type") is "surfaceshader" && node.Name.LocalName is not ("input" or "output" or "nodegraph") && !used.Contains(Name(node)))
                .Map(shader => new Root(Name(shader), shader, Optional(document.Descendants("displacement").FirstOrDefault()), None, None)).Strict()
            : materials.Choose(material => Port(material, "surfaceshader").Bind(Shown).Map(shader =>
                new Root(Name(material), shader, Port(material, "displacementshader").Bind(Shown), Some(material), occlusion))).Strict();
    }

    private static Option<XElement> Shown(XElement input)
        => Referenced(input).Bind(found => found.Name.LocalName is "nodegraph" ? Outlet(found, (string?)input.Attribute("output")).Bind(Shown) : Some(found));

    private Fin<MaterialImport> Formed(Root root)
        => from description in MaterialExr.Read(root.Material.Bind(static material => Optional((string?)material.Attribute(StatementAttribute)))
               .Bind(static text => Optional(JsonSerializer.Deserialize<ImmutableDictionary<string, string>>(text, JsonSerializerOptions.Strict)))
               .Map(static fields => toMap(fields.Select(static field => (field.Key, field.Value)))).IfNone(Map<string, string>()))
           from surface in Texel(root.Shader, SurfaceModel.Coated(description.Values)).ToFin(Fault.Of(ImagingReason.Unsupported, $"{root.Name}: {root.Shader.Name.LocalName}"))
           let height = root.Displacement.Bind(node => (Input(node, "displacement"), Input(node, "scale")).Apply(static (raised, scale) => Signal.From(static (v, _) => v[0] * v[1], 1, [raised, scale])).As())
           let shade = root.Material.Bind(material => Input(material, "occlusion")) || root.Occlusion.Bind(Source)
           let mixed = root.Reached.Exists(static node => node.Name.LocalName is "mix" && (string?)node.Attribute("type") is "surfaceshader")
           let written = (root.Reached.Bind(static node => SurfaceModel.Listed.TryGetValue(node.Name.LocalName, out SurfaceModel? model) ? model.Stated(name => Port(node, name).IsSome) : [])
               + height.Map(static _ => MaterialProperty.Height).ToSeq() + shade.Map(static _ => MaterialProperty.Visibility).ToSeq()
               + (mixed ? Seq(MaterialProperty.Haze, MaterialProperty.HazeRoughness, MaterialProperty.HazeAnisotropy) : [])).Distinct().Strict()
           from maps in MaterialMaps.Of(_size, new Rectangle(0, 0, _size.Width, _size.Height), written, index => Sampled(surface(description.Values.Texel, index), index, height, shade))
           from whole in description.Completed(maps, written)
           let images = root.Reached.Filter(static node => s_images.Contains(node.Name.LocalName)).Strict()
           select new MaterialImport(root.Name, whole.Placement is MapPlacement.Constant || description.Across.IsSome ? whole : whole with { Placement = Placed(images) },
               (root.Reached.Filter(node => !IsKnown(node.Name.LocalName) || Moves(node)).Map(static node => node.Name.LocalName)
                   + images.Filter(node => !_pictures.ContainsKey(node)).Choose(Located)
                   + images.Filter(IsColor).Choose(static node => Port(node, "file")).Map(Written).Choose(Stated).Filter(static space => !s_untransformed.Contains(space) && EncodingOf(space).IsNone)).Distinct().Strict());

    private static material_texel Sampled(material_texel texel, int index, Option<Signal> height, Option<Signal> shade) {
        float raised = height.Map(signal => signal.At(index).X).IfNone(texel.height);
        return texel with { height = raised, coat_height = raised, visibility = shade.Map(signal => signal.At(index).X).IfNone(texel.visibility) };
    }

    private Option<Func<material_texel, int, material_texel>> Texel(XElement shader, Option<shading_surface_properties> coated) => shader.Name.LocalName switch {
        "mix" => (Port(shader, "bg").Bind(Shown).Bind(under => Texel(under, coated)), Port(shader, "fg").Bind(Shown).Bind(over => Texel(over, coated)), Input(shader, "mix")).Apply(static (under, over, share) =>
            (Func<material_texel, int, material_texel>)((start, index) => SurfaceModel.Mixed(under(start, index), over(start, index), share.At(index).X))).As(),
        var category when SurfaceModel.Listed.TryGetValue(category, out SurfaceModel? model) => Some(Raised(shader, model, coated)),
        _ => None,
    };

    private Func<material_texel, int, material_texel> Raised(XElement shader, SurfaceModel model, Option<shading_surface_properties> coated) {
        FrozenDictionary<string, Signal> ports = (toSeq(shader.Elements("input")) + Definition(shader).ToSeq().Bind(static definition => toSeq(definition.Elements("input")))).Map(Name).Distinct()
            .Choose(name => Input(shader, name).Map(signal => (Name: name, Signal: signal))).ToFrozenDictionary(static row => row.Name, static row => row.Signal, StringComparer.Ordinal);
        return (start, index) => model.Raise(start, name => ports.TryGetValue(name, out Signal? signal) ? signal.At(index) : Vector4.Zero, coated);
    }
}
