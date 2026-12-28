using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;
using System.Numerics;
using System.Resources;
using System.Xml.Linq;
using Rasm.Imaging.Shading;

namespace Rasm.Materials.Interchange;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record MaterialExpression(Seq<XAttribute> Attributes, Seq<XElement> Nodes) {
    internal const string StatementAttribute = "statement";
    internal const string GainAttribute = "gain";
    internal const string Version = "1.39";
    private static readonly XElement s_surface = Library("open_pbr_surface.mtlx");
    private static readonly XElement s_standard = Library("stdlib_defs.mtlx");
    private static readonly ImmutableArray<XElement> s_definitions = [
        .. new[] { s_surface, s_standard, Library("pbrlib_defs.mtlx"), Library("standard_surface.mtlx"), Library("gltf_pbr.mtlx"), Library("usd_preview_surface.mtlx") }
            .SelectMany(static library => library.Elements("nodedef").Select(node => Inherited(library, node))).OrderByDescending(static node => (bool?)node.Attribute("isdefaultversion") ?? true),
    ];
    private static readonly FrozenDictionary<string, XElement> s_named = s_definitions.ToFrozenDictionary(Name, StringComparer.Ordinal);
    private static readonly ILookup<string, XElement> s_categories = s_definitions.ToLookup(static node => (string?)node.Attribute("node") ?? "", StringComparer.Ordinal);
    private static readonly FrozenDictionary<string, double> s_units = s_standard.Elements("unitdef").SelectMany(static node => node.Elements("unit"))
        .ToFrozenDictionary(Name, static node => (double?)node.Attribute("scale") ?? 1d, StringComparer.Ordinal);

    internal static XElement Surface { get; } = s_surface.Elements("nodedef").Single(static node => (bool?)node.Attribute("isdefaultversion") is true);

    internal Option<Vector4> Constant { get; private init; }
    internal Option<float> Number => Constant.Map(static value => value.X);

    private static XElement Library(string name) {
        using Stream source = typeof(MaterialExpression).Assembly.GetManifestResourceStream(name) ?? throw new MissingManifestResourceException(name);
        return XElement.Load(source);
    }

    private static XElement Inherited(XElement library, XElement definition)
        => Optional((string?)definition.Attribute("inherit")).Bind(name => toSeq(library.Elements("nodedef")).Find(node => string.Equals(Name(node), name, StringComparison.Ordinal))).Match(
            Some: parent => new XElement(definition.Name, definition.Attributes(), definition.Elements(),
                Inherited(library, parent).Elements().Where(held => !definition.Elements(held.Name).Any(own => string.Equals(Name(own), Name(held), StringComparison.Ordinal)))),
            None: () => definition);

    // --- [DEFINITIONS]

    internal static string Name(XElement element) => element.Attribute("name")?.Value ?? throw new InvalidDataException(element.Name.LocalName);

    [Description("Definition of a node as USD names it, by its own name or by that of a definition here")]
    internal static Option<XElement> Described(string identifier) => Optional(s_named.GetValueOrDefault(identifier)) || toSeq(s_categories[identifier.Split('_')[0]]).Head;

    internal static Option<string> Category(string definition) => Optional(s_named.GetValueOrDefault(definition)).Bind(static node => Optional((string?)node.Attribute("node")));

    internal static Option<XElement> Port(XElement node, string name)
        => toSeq(node.Elements("input")).Find(port => string.Equals(Name(port), name, StringComparison.Ordinal));

    internal static Option<XElement> Definition(XElement node)
        => Optional((string?)node.Attribute("nodedef")).Bind(static name => Optional(s_named.GetValueOrDefault(name)))
            || toSeq(s_categories[node.Name.LocalName]).Find(definition => definition.Elements("output").Any(output =>
                string.Equals((string?)output.Attribute("type"), (string?)node.Attribute("type"), StringComparison.Ordinal)))
            || toSeq(s_categories[node.Name.LocalName]).Head;

    internal static double Scale(XElement input) => ((double?)input.Attribute(GainAttribute) ?? 1d) * Optional((string?)input.Attribute("unit")).Bind(static name => s_units.TryGetValue(name, out double scale) ? Some(scale) : None).IfNone(1d);

    internal static Option<Vector4> Parsed(string text)
        => text switch {
            "true" => Some(Vector4.One),
            "false" => Some(Vector4.Zero),
            _ => toSeq(text.Split(',', StringSplitOptions.TrimEntries)).Traverse(static lane =>
                float.TryParse(lane, NumberStyles.Float, CultureInfo.InvariantCulture, out float value) ? Some(value) : None).As().Bind(static lanes => lanes switch {
                    [var single] => Some(new Vector4(single)),
                    [var x, var y] => Some(new Vector4(x, y, 0f, 0f)),
                    [var x, var y, var z] => Some(new Vector4(x, y, z, 1f)),
                    [var x, var y, var z, var w] => Some(new Vector4(x, y, z, w)),
                    _ => Option<Vector4>.None,
                }),
        };

    // --- [VALUES]

    private static MaterialExpression Literal(string text) => new([new XAttribute("value", text)], []) { Constant = Parsed(text) };

    internal static MaterialExpression Value(string text) => new([new XAttribute("value", text)], []);

    internal static MaterialExpression Value(bool value) => Literal(value ? "true" : "false");

    internal static MaterialExpression Value(params ReadOnlySpan<float> lanes)
        => Literal(string.Join(", ", lanes.ToArray().Select(static lane => lane.ToString("R", CultureInfo.InvariantCulture))));

    internal static MaterialExpression Value(Vector3 value) => Value(value.X, value.Y, value.Z);

    internal bool IsDefault(XElement definition, string port)
        => Nodes.IsEmpty && Attributes.Count is 1 && Constant.IsSome && Port(definition, port).Bind(static input => Optional((string?)input.Attribute("value"))).Bind(Parsed) == Constant;

    internal MaterialExpression Distance() => this with { Attributes = [.. Attributes, new XAttribute("unittype", "distance"), new XAttribute("unit", "meter")] };

    internal MaterialExpression Encoded(string space) => this with { Attributes = Attributes.Add(new XAttribute("colorspace", space)) };

    // --- [NODES]

    internal static MaterialExpression Apply(string definition, string name, params Seq<MaterialExpression> arguments) {
        XElement node = s_named[definition];
        Seq<XElement> ports = toSeq(node.Elements("input"));
        return Bound(node, name, arguments.Map((value, index) => (ports[index], value)));
    }

    internal static MaterialExpression Named(string definition, string name, params Seq<(string Port, MaterialExpression Value)> arguments)
        => Named(s_named[definition], name, arguments);

    internal static MaterialExpression Named(XElement definition, string name, Seq<(string Port, MaterialExpression Value)> arguments) {
        HashMap<string, MaterialExpression> values = arguments.Fold(HashMap<string, MaterialExpression>(), static (held, row) => held.AddOrUpdate(row.Port, row.Value));
        return Bound(definition, name, toSeq(definition.Elements("input")).Choose(port => values.Find(Name(port)).Map(value => (port, value))));
    }

    private static MaterialExpression Bound(XElement definition, string name, Seq<(XElement Port, MaterialExpression Value)> inputs) {
        XElement node = new(Category(Name(definition)).IfNone(""), new XAttribute("name", name), new XAttribute("nodedef", Name(definition)), definition.Elements("output").Single().Attribute("type"),
            inputs.Map(static row => new XElement("input", row.Port.Attribute("name"), row.Port.Attribute("type"),
                row.Value.Attributes, row.Port.Attributes().Where(attribute => attribute.Name.LocalName is "unittype" or "unit"
                    && !row.Value.Attributes.Exists(stated => stated.Name == attribute.Name)))));
        return new([new XAttribute("nodename", name)], inputs.Bind(static row => row.Value.Nodes).Add(node));
    }

    // --- [DOCUMENTS]

    internal XDocument Document(Seq<MaterialExpression> images, string statement) {
        XElement material = new(Nodes[^1]);
        material.Add(new XAttribute(StatementAttribute, statement));
        return new(new XElement(s_surface.Name, s_surface.Attribute("version"), new XAttribute("colorspace", "lin_rec709"),
            new XElement("attributedef", new XAttribute("name", $"AD_{StatementAttribute}"), new XAttribute("attrname", StatementAttribute),
                new XAttribute("type", "string"), new XAttribute("value", ""), new XAttribute("elements", material.Name.LocalName)),
            (images.Bind(static image => image.Nodes) + Nodes.Take(Nodes.Count - 1)).DistinctBy(Name, StringComparer.Ordinal), material));
    }

    internal static Option<string> Statement(XElement material) => Optional((string?)material.Attribute(StatementAttribute));
}
