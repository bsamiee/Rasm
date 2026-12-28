using System.Globalization;
using System.Numerics;
using System.Numerics.Tensors;
using System.Text;
using System.Xml;
using System.Xml.Linq;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using TinyEXR;

namespace Rasm.Imaging.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class ProcessLists {
    [SmartEnum<string>]
    internal sealed partial class Dialect {
        public static readonly Dialect Clf = new("clf");
        public static readonly Dialect Ctf = new("ctf");
    }

    [SmartEnum<string>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
    [KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
    [KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
    private sealed partial class ClfNode {
        public static readonly ClfNode Matrix = new("Matrix", static (node, scales) =>
            from array in Values(node)
            from columns in (array.Dimensions, array.Values.Length) switch {
                ([3f, 3f] or [3f, 3f, 3f], 9) => Fin.Succ(3),
                ([3f, 4f] or [3f, 4f, 3f], 12) => 4,
                _ => Malformed(node),
            }
            select (ColorTransform)new ColorTransform.Affine(Matrix4x4.CreateScale(scales.In) * Gamut.Homogeneous(array.Values, columns)
                * Matrix4x4.CreateScale(1f / scales.Out)));
        public static readonly ClfNode Lut1D = new("LUT1D", static (node, scales) => ReadCurve(node, scales, static curve => curve));
        public static readonly ClfNode InverseLut1D = new("InverseLUT1D", static (node, scales) => ReadCurve(node, (scales.Out, scales.In), static curve
            => curve.Inverse()), Dialect.Ctf);
        public static readonly ClfNode Lut3D = new("LUT3D", static (node, scales) =>
            from array in Values(node)
            from interpolation in Attribute(node, Interpolation).Match(Some: s_interpolations.Read, None: static () => LutInterpolation.Trilinear).ToFin(Malformed(node))
            from size in (array.Dimensions is [.. var edges, 3f] ? LutFormat.Sized(edges, 3) : None).Filter(edge => array.Values.Length == 3 * LutFormat.Cubed(edge))
                .ToFin(Malformed(node))
            from cube in LutFormat.Lattice(size, LutFormat.Transposed(array.Values, size, 1f / scales.Out), LutFormat.s_unitDomain, interpolation)
            from table in Indexed(node, scales.In, size, cube)
            select table);
        public static readonly ClfNode Range = new("Range", static (node, scales) =>
            from stated in (
                    Bound(node, MinIn, MinOut, scales),
                    Bound(node, MaxIn, MaxOut, scales),
                    Attribute(node, Style).Match(Some: s_clamps.Read, None: static () => true).ToFin(Malformed(node)))
                .Apply(static (minimum, maximum, clamps) => new ColorTransform.Range(minimum, maximum, clamps)).As()
            from _ in Fault.Unless(Bounded(stated), ImagingReason.Malformed, node.Name.LocalName, Line(node))
            select (ColorTransform)stated);
        public static readonly ClfNode Log = new("Log", static (node, _) =>
            from style in Attribute(node, Style).Bind(s_logs.Read).ToFin(Malformed(node))
            from curve in style.Base.Match(
                Some: static logBase => new LogCurve(logBase, Vector3.One, Vector3.Zero, Vector3.One, Vector3.Zero),
                None: () => Channels(node, LogParams).Bind(channels =>
                    !style.Camera && channels.Exists(static held => held.Exists(static element => s_cineon.Exists(name => Attribute(element, name).IsSome)))
                        ? Converted(node, channels)
                        : Parametric(node, channels, style.Camera)))
            select (ColorTransform)new ColorTransform.Log(curve, style.Inverted));
        public static readonly ClfNode Exponent = new("Exponent", static (node, _) => ReadExponent(node, ExponentParams, ExponentValue));
        public static readonly ClfNode Gamma = new("Gamma", static (node, _) => ReadExponent(node, "GammaParams", "gamma"), Dialect.Ctf);
        public static readonly ClfNode Cdl = new("ASC_CDL", static (node, _) =>
            from read in (
                    Attribute(node, Style).Match(Some: s_corrections.Read, None: static () => (Clamps: true, Inverted: false)).ToFin(Malformed(node)),
                    CorrectionValues(node))
                .Apply(static (style, values) => (Style: style, Values: values))
                .As()
            select (ColorTransform)new ColorTransform.Cdl(
                read.Values.Slope, read.Values.Offset, read.Values.Power, read.Values.Saturation, read.Style.Clamps, read.Style.Inverted));
        public static readonly ClfNode FixedFunction = new("FixedFunction", static (node, _) =>
            from token in Attribute(node, Style).ToFin(Malformed(node))
            from inverted in s_compressions.Read(token).ToFin(Fault.Of(ImagingReason.Unsupported, token, Line(node)))
            from compression in Attribute(node, FixedParams).Bind(static text => LutFormat.Numbers(text)).ToFin(Malformed(node)).Bind(Fin<GamutCompression> (values) =>
                values is [var limitCyan, var limitMagenta, var limitYellow, var thresholdCyan, var thresholdMagenta, var thresholdYellow, var power]
                    ? GamutCompression.TryCreate(
                        new Vector3(thresholdCyan, thresholdMagenta, thresholdYellow), new Vector3(limitCyan, limitMagenta, limitYellow), power,
                            out GamutCompression? held, out Fault<ImagingReason>? fault)
                        ? held
                        : fault
                    : Malformed(node))
            select (ColorTransform)new ColorTransform.GamutCompression(compression, inverted), Dialect.Ctf);

        public Func<XElement, (float In, float Out), Fin<ColorTransform>> Read { get; }
        public Option<Dialect> Exclusive { get; }

        private ClfNode(string key, Func<XElement, (float In, float Out), Fin<ColorTransform>> read) : this(key, read, None) { }
    }

    private sealed record Tokens<T>(Seq<(string Token, T Value)> Rows) where T : notnull {
        public Option<XAttribute> Of(string name, T value) => Rows.Find(row => row.Value.Equals(value)).Map(row => new XAttribute(name, row.Token));

        public Option<T> Read(string token) => Rows.Find(row => string.Equals(row.Token, token, StringComparison.OrdinalIgnoreCase)).Map(static row => row.Value);
    }

    private sealed class TableText(LutFormat.Section table) : XText("") {
        public override async Task WriteToAsync(XmlWriter writer, CancellationToken cancellationToken)
            => _ = await LutFormat.Section.Written(Seq(table), (text, _) => new ValueTask(writer.WriteStringAsync(Encoding.UTF8.GetString(text.Span))))
                .RunAsync(cancellationToken).ConfigureAwait(false);
    }

    private static readonly Tokens<(Option<float> Base, bool Camera, bool Inverted)> s_logs = new([
        ("log10", (10f, false, false)), ("antiLog10", (10f, false, true)), ("log2", (2f, false, false)), ("antiLog2", (2f, false, true)),
        ("linToLog", (None, false, false)), ("logToLin", (None, false, true)), ("cameraLinToLog", (None, true, false)), ("cameraLogToLin", (None, true, true)),
    ]);
    private static readonly Tokens<(ExponentStyle Style, bool Inverted)> s_exponents = new(
        toSeq(ExponentStyle.Items).Bind(static style => Seq(($"{style.Key}Fwd", (style, false)), ($"{style.Key}Rev", (style, true)))).Strict());
    private static readonly Tokens<(bool Clamps, bool Inverted)> s_corrections = new([
        ("Fwd", (true, false)), ("FwdNoClamp", (false, false)), ("Rev", (true, true)), ("RevNoClamp", (false, true)),
        ("v1.2_Fwd", (true, false)), ("noClampFwd", (false, false)), ("v1.2_Rev", (true, true)), ("noClampRev", (false, true)),
    ]);
    private static readonly Tokens<bool> s_compressions = new([("GamutComp13Fwd", false), ("GamutComp13Rev", true)]);
    private static readonly Tokens<bool> s_clamps = new([("Clamp", true), ("noClamp", false)]);
    private static readonly Tokens<LutInterpolation> s_interpolations = new([("trilinear", LutInterpolation.Trilinear), ("tetrahedral", LutInterpolation.Tetrahedral)]);
    private const string ProcessListNode = "ProcessList";
    private const string ArrayNode = "Array";
    private const string Dimensions = "dim";
    private const string Identifier = "id";
    private const string InBitDepth = "inBitDepth";
    private const string OutBitDepth = "outBitDepth";
    private const string Style = "style";
    private const string FixedParams = "params";
    private const string Interpolation = "interpolation";
    private const string HalfDomain = "halfDomain";
    private const string HueAdjust = "hueAdjust";
    private const string HueRestore = "dw3";
    private const string MinIn = "minInValue";
    private const string MinOut = "minOutValue";
    private const string MaxIn = "maxInValue";
    private const string MaxOut = "maxOutValue";
    private const string LogParams = "LogParams";
    private const string LogBase = "base";
    private const string LogSideSlope = "logSideSlope";
    private const string LogSideOffset = "logSideOffset";
    private const string LinSideSlope = "linSideSlope";
    private const string LinSideOffset = "linSideOffset";
    private const string LinSideBreak = "linSideBreak";
    private const string LinearSlope = "linearSlope";
    private static readonly Seq<string> s_cineon = ["gamma", "refWhite", "refBlack", "highlight", "shadow"];
    private const string ExponentParams = "ExponentParams";
    private const string ExponentValue = "exponent";
    private const string OffsetValue = "offset";
    private const string Channel = "channel";
    private static readonly Seq<string> s_channels = ["R", "G", "B"];
    private const string CorrectionNode = "ColorCorrection";
    private const string SopNode = "SOPNode";
    private const string SatNode = "SatNode";
    private static readonly XNamespace s_asc = "urn:ASC:CDL:v1.01";
    private static readonly string s_float = Token(OutputDepth.Float32);
    private static readonly FrozenDictionary<string, OutputDepth> s_depths = OutputDepth.Items
        .Where(static depth => depth != OutputDepth.UInt14 && depth != OutputDepth.Bit)
        .ToFrozenDictionary(Token, StringComparer.Ordinal);

    private const string Compatible = "compCLFversion";
    private const string Version = "version";

    // --- [READING]

    internal static Fin<XDocument> Loaded(ReadOnlyMemory<byte> bytes)
        => Try.lift(() => XDocument.Load(bytes.AsStream(), LoadOptions.SetLineInfo)).Run()
            .MapFail(static error => error.Exception.Bind(static cause => cause is XmlException xml ? Some((xml.LineNumber, xml.LinePosition)) : None)
                .Match(Some: at => Fault.Of(ImagingReason.Malformed, at, inner: error), None: () => error));

    internal static Fin<ColorTransform> Read(XDocument document, Dialect dialect)
        => from root in document.Root is { Name.LocalName: ProcessListNode } held ? Fin.Succ(held) : Fault.Of(ImagingReason.Malformed, dialect, document.Root is { } other
            ? Line(other) : 1)
           from identified in Fault.Unless(dialect == Dialect.Ctf || (Attribute(root, Identifier).Exists(static id => !string.IsNullOrWhiteSpace(id))
               && Attribute(root, Compatible).Bind(LutFormat.Single<float>).Exists(static version => version is > 0f and < float.PositiveInfinity)),
               ImagingReason.Malformed, dialect, Line(root))
           let nodes = toSeq(root.Elements()).Filter(static node => node.Name.LocalName is not ("Description" or "InputDescriptor" or "OutputDescriptor" or "Info" or "Id"))
           from present in Fault.Unless(!nodes.IsEmpty, ImagingReason.Malformed, dialect, Line(root))
           from parsed in nodes.FoldM((Previous: Option<OutputDepth>.None, Steps: Seq<ColorTransform>()), (chain, node) =>
               Attribute(node, "bypass").Traverse(value => parseBool(value).ToFin(Malformed(node))).As()
                   .Bind(bypass => bypass.IfNone(noneValue: false) ? chain : Appended(chain, node, dialect))).As()
           select ColorTransform.Of(parsed.Steps);

    private static Fin<(Option<OutputDepth> Previous, Seq<ColorTransform> Steps)> Appended((Option<OutputDepth> Previous, Seq<ColorTransform> Steps) chain, XElement node,
        Dialect dialect)
        => from kind in ClfNode.TryGet(node.Name.LocalName, out ClfNode? known) && known.Exclusive.ForAll(only => only == dialect)
               ? Fin.Succ(known) : Fault.Of(ImagingReason.Unsupported, node.Name.LocalName, Line(node))
           from input in Depth(node, InBitDepth)
           from output in Depth(node, OutBitDepth)
           from aligned in Fault.Unless(chain.Previous.ForAll(previous => previous == input), ImagingReason.Malformed, (chain.Previous, input), Line(node))
           from step in kind.Read(node, (Scale(input), Scale(output)))
           select (Previous: Some(output), Steps: chain.Steps.Add(step));

    private static float Scale(OutputDepth depth) => depth.Levels.Map(static levels => levels.MaxCode).IfNone(1f);

    internal static Fin<ColorTransform> Corrected(XDocument document)
        => toSeq(document.Descendants()).Find(static element => element.Name.LocalName is CorrectionNode).ToFin(Fault.Of(ImagingReason.Missing, CorrectionNode))
            .Bind(CorrectionValues)
            .Map(static values => (ColorTransform)new ColorTransform.Cdl(values.Slope, values.Offset, values.Power, values.Saturation));

    private static Fin<ColorTransform> ReadCurve(XElement node, (float In, float Out) scales, Func<ColorTransform, Fin<ColorTransform>> direction) {
        return
            from modes in (Enabled("rawHalfs"), Enabled(HalfDomain)).Apply(static (raw, half) => (Raw: raw, Half: half)).As()
            from array in Values(node)
            from entries in (modes.Raw
                ? Some(array.Values).Filter(static codes => System.Array.TrueForAll(codes, static code => code is >= 0f and <= ushort.MaxValue && float.IsInteger(code)))
                    .Map(static codes => System.Array.ConvertAll(codes, static code => (float)BitConverter.UInt16BitsToHalf((ushort)code)))
                : Some(array.Values)).ToFin(Malformed(node))
            from width in (array.Dimensions is [var length, (1f or 3f) and var columns] && length >= 2f && float.IsInteger(length) && entries.Length == (double)length
                * columns ? Some((int)columns) : None).ToFin(Malformed(node))
            from _ in Fault.Unless(Attribute(node, HueAdjust).ForAll(static held => held is HueRestore), ImagingReason.Unsupported, node.Name.LocalName, Line(node))
            from linear in Fault.Unless(Attribute(node, Interpolation).ForAll(static held => held is "linear"), ImagingReason.Unsupported, node.Name.LocalName, Line(node))
            let samples = (width, scales.Out) is (3, 1f) ? entries : LutFormat.Rows(entries.Length / width, (row, channel) => entries[row * width + channel % width] / scales.Out)
            from curve in LutFormat.Curve(samples, LutFormat.s_unitDomain, modes.Half, Attribute(node, HueAdjust).IsSome)
            from indexed in Indexed(node, scales.In, entries.Length / width, curve)
            from table in direction(indexed)
            select table;

        Fin<bool> Enabled(string name)
            => Attribute(node, name).Match(
            Some: value => parseBool(value).Filter(identity).ToFin(Fault.Of(ImagingReason.Malformed, (name, value), Line(node))),
            None: static () => false);
    }

    private static bool Bounded(ColorTransform.Range range)
        => range.Minimum.Match(
            Some: low => range.Maximum.Match(Some: high => high.In > low.In && high.Out >= low.Out, None: () => range.Clamps && Close(low.In, low.Out)),
            None: () => range.Maximum.Match(Some: high => range.Clamps && Close(high.In, high.Out), None: static () => false));

    private static bool Close(float left, float right) => float.Abs(left - right) <= 1e-6f * float.Max(1f, float.Abs(float.MaxMagnitude(left, right)));

    private static Fin<ColorTransform> ReadExponent(XElement node, string parameters, string exponent)
        => from read in Attribute(node, Style).Bind(s_exponents.Read).ToFin(Malformed(node))
           let least = read.Style.HasToe ? (Power: 1f + 1e-6f, Offset: 1e-6f) : (Power: 1f, Offset: 0f)
           from channels in Channels(node, parameters)
           from required in Fault.Unless(channels.Somes().ForAll(element => Attribute(element, exponent).IsSome), ImagingReason.Malformed, parameters, Line(node))
           from stated in (Stated(channels, exponent), Stated(channels, OffsetValue)).Apply(static (powers, offsets) => (Powers: powers, Offsets: offsets)).As()
           from _ in Fault.Unless(
               stated.Powers.Zip(stated.Offsets).ForAll(channel => channel.First.Match(
                   Some: power => channel.Second.Match(
                       Some: offset => read.Style.HasToe && power is >= 1f and <= 10f && offset is >= 0f and <= 0.9f,
                       None: () => !read.Style.HasToe && power > 0f),
                   None: () => channel.Second.IsNone)),
               ImagingReason.Range, parameters, Line(node))
           select (ColorTransform)new ColorTransform.Exponent(
               read.Style,
               LutFormat.Across(stated.Powers, power => read.Style.HasToe ? float.Max(power.IfNone(least.Power), least.Power) : power.IfNone(least.Power)),
               LutFormat.Across(stated.Offsets, offset => float.Max(offset.IfNone(least.Offset), least.Offset)),
               read.Inverted);

    private static Fin<(Vector3 Slope, Vector3 Offset, Vector3 Power, float Saturation)> CorrectionValues(XElement correction)
        => from values in (
                Field(correction, SopNode, nameof(ColorTransform.Cdl.Slope), LutFormat.Triple, Vector3.One),
                Field(correction, SopNode, nameof(ColorTransform.Cdl.Offset), LutFormat.Triple, Vector3.Zero),
                Field(correction, SopNode, nameof(ColorTransform.Cdl.Power), LutFormat.Triple, Vector3.One),
                Field(correction, SatNode, nameof(ColorTransform.Cdl.Saturation), LutFormat.Single<float>, 1f))
            .Apply(static (slope, offset, power, saturation) => (Slope: slope, Offset: offset, Power: power, Saturation: saturation))
            .As()
           from _ in Fault.Unless(
               Vector3.AllWhereAllBitsSet(Vector3.GreaterThanOrEqual(values.Slope, Vector3.Zero) & Vector3.GreaterThan(values.Power, Vector3.Zero)) && values.Saturation >= 0f,
               ImagingReason.Range, values, Line(correction))
           select values;

    private static Fin<T> Field<T>(XElement correction, string parent, string name, Func<string, Option<T>> parse, T absent)
        => Child(correction, parent).Match(
            Some: held => Child(held, name).Match(Some: element => parse(element.Value).ToFin(Malformed(element)), None: () => Malformed(held)),
            None: () => absent);

    private static Fin<ColorTransform> Indexed(XElement node, float scale, int length, ColorTransform table)
        => Child(node, "IndexMap").Match(
            Some: map =>
                from entries in LutFormat.Numbers(map.Value.Replace('@', ' ')).Bind(static values => values is [var low, var lowAt, var high, var highAt]
                    ? Some((Low: low, LowAt: lowAt, High: high, HighAt: highAt)) : None).ToFin(Malformed(map))
                let range = new ColorTransform.Range((entries.Low / scale, entries.LowAt / (length - 1)), (entries.High / scale, entries.HighAt / (length - 1)))
                from bounded in Bounded(range) ? Fin.Succ(unit) : Malformed(map)
                select ColorTransform.Of([range, table]),
            None: () => table);

    private static Fin<Option<(float In, float Out)>> Bound(XElement node, string input, string output, (float In, float Out) scales)
        => (Child(node, input), Child(node, output)) switch {
            var (inside, outside) when inside.IsNone && outside.IsNone => Option<(float In, float Out)>.None,
            var (inside, outside) => (from value in inside.Bind(static element => LutFormat.Single<float>(element.Value)) from mapped in outside.Bind(static element
                => LutFormat.Single<float>(element.Value))
                                      select Some((value / scales.In, mapped / scales.Out))).ToFin(Malformed(node)),
        };

    private static Fin<LogCurve> Converted(XElement node, Seq<Option<XElement>> channels)
        => from stated in channels.Traverse(held => held.Map(static element => s_cineon.Map(name => Attribute(element, name).Bind(LutFormat.Single<double>)).Somes())
            .Filter(static values => values.Count is 5).ToFin(Malformed(node))
                .Bind(values => values is [var gamma, var white, var black, var highlight, var shadow] && gamma > 0.01d && white > black && highlight > shadow
                    ? Fin.Succ((Gamma: gamma, White: white / 1023d, Black: black / 1023d, Highlight: highlight, Shadow: shadow))
                    : Fault.Of(ImagingReason.Range, LogParams, Line(node))))
            .As()
           let parameters = stated.Map(static held => {
               double factor = 0.002d * 1023d / held.Gamma;
               double gain = (held.Highlight - held.Shadow) / (1d - double.Pow(10d, double.Min((held.Black - held.White) * factor, -0.0001d)));
               return (LogSlope: 1d / factor, LogOffset: held.White, LinSlope: 1d / gain, LinOffset: (gain - held.Highlight) / gain);
           }).Strict()
           select new LogCurve(
               10f, LutFormat.Across(parameters, static held => (float)held.LogSlope), LutFormat.Across(parameters, static held => (float)held.LogOffset),
               LutFormat.Across(parameters, static held => (float)held.LinSlope), LutFormat.Across(parameters, static held => (float)held.LinOffset));

    private static Fin<LogCurve> Parametric(XElement node, Seq<Option<XElement>> channels, bool camera)
        => from stated in (Stated(channels, LogBase), Stated(channels, LogSideSlope), Stated(channels, LogSideOffset), Stated(channels, LinSideSlope), Stated(channels,
            LinSideOffset), Stated(channels, LinSideBreak), Stated(channels, LinearSlope))
               .Apply(static (bases, logSlopes, logOffsets, linSlopes, linOffsets, breaks, slopes) => (
                   Bases: bases.Somes().Distinct(), LogSlope: Filled(logSlopes, 1f), LogOffset: Filled(logOffsets, 0f), LinSlope: Filled(linSlopes, 1f),
                       LinOffset: Filled(linOffsets, 0f), Breaks: breaks, Slopes: slopes))
               .As()
           from logBase in stated.Bases switch {
               [] => Fin.Succ(2f),
               [> 0f and not 1f and var held] => held,
               _ => Malformed(node),
           }
           from _ in Fault.Unless(
               !Vector3.AnyWhereAllBitsSet(Vector3.Equals(stated.LogSlope, Vector3.Zero) | Vector3.Equals(stated.LinSlope, Vector3.Zero)) && stated.Breaks.ForAll(held
                   => held.IsSome == camera) && (camera || stated.Slopes.ForAll(static held => held.IsNone)),
               ImagingReason.Malformed, LogParams, Line(node))
           let curve = LogCurve.Of(logBase, stated.LogSlope, stated.LogOffset, stated.LinSlope, stated.LinOffset, Filled(stated.Breaks, 0f))
           select curve with {
               Camera = curve.Camera.Filter(_ => camera).Map(joint => (joint.LinSideBreak, new Vector3([.. stated.Slopes.Map((held, at) => held.IfNone(joint.LinearSlope[at]))]))),
           };

    private static Fin<Seq<Option<XElement>>> Channels(XElement node, string name) {
        Seq<XElement> elements = Children(node, name);
        return Fault.Unless(
            !elements.IsEmpty && elements.ForAll(static element => Attribute(element, Channel).ForAll(static letter => s_channels.Exists(known => string.Equals(known,
                letter, StringComparison.OrdinalIgnoreCase)))),
            ImagingReason.Malformed, name, Line(node))
            .Map(_ => s_channels.Map(letter => elements.Filter(element => Attribute(element, Channel).ForAll(held => string.Equals(held, letter,
                StringComparison.OrdinalIgnoreCase))).Last).Strict());
    }

    private static Fin<Seq<Option<float>>> Stated(Seq<Option<XElement>> channels, string name)
        => channels.Traverse(held => held.Bind(element => Attribute(element, name).Map(text => LutFormat.Single<float>(text).ToFin(Malformed(element))))
            .Traverse(static value => value).As()).As();

    private static Vector3 Filled(Seq<Option<float>> channels, float absent) => LutFormat.Across(channels, held => held.IfNone(absent));

    private static Fin<OutputDepth> Depth(XElement node, string name)
        => Attribute(node, name)
            .Bind(static token => s_depths.TryGetValue(token, out OutputDepth? depth) ? Some(depth) : None)
            .ToFin(Malformed(node));

    private static Fin<(float[] Dimensions, float[] Values)> Values(XElement node)
        => (from array in Children(node, ArrayNode) is [var only] ? Some(only) : None
            from dimensions in Attribute(array, Dimensions).Bind(static text => LutFormat.Numbers(text))
            from values in LutFormat.Numbers(array.Value)
            select (dimensions, values)).ToFin(Malformed(node));

    private static Option<XElement> Child(XElement node, string name) => Children(node, name).Head;

    private static Seq<XElement> Children(XElement node, string name) => toSeq(node.Elements()).Filter(element => string.Equals(element.Name.LocalName, name, StringComparison.OrdinalIgnoreCase));

    private static Option<string> Attribute(XElement node, string name) => Optional(node.Attribute(name)?.Value);

    private static int Line(XElement node) => ((IXmlLineInfo)node).LineNumber;

    private static Fault<ImagingReason> Malformed(XElement node) => Fault.Of(ImagingReason.Malformed, node.Name.LocalName, Line(node));

    private static string Token(OutputDepth depth) => string.Create(CultureInfo.InvariantCulture, $"{depth.Bits}{(depth.Levels.IsSome ? 'i' : 'f')}");

    // --- [WRITING]

    internal static Option<XElement> Written(ColorTransform table, string name, Dialect dialect)
        => Nodes(table.Steps, dialect).Filter(_ => dialect == Dialect.Ctf || !string.IsNullOrWhiteSpace(name)).Map(nodes =>
            new XElement(ProcessListNode, new XAttribute(Identifier, name),
                dialect == Dialect.Ctf ? new XAttribute(Version, table.Steps.Exists(static step => step is ColorTransform.GamutCompression)
                    ? "2.1" : "2") : new XAttribute(Compatible, "3.0"),
                nodes.IsEmpty ? Seq(Matrix(Matrix4x4.Identity)) : nodes));

    internal static Option<XElement> Correction(ColorTransform table, string name, Seq<string> ancestors)
        => table.Steps is [ColorTransform.Cdl { Clamps: false, Inverted: false } cdl]
            ? Some(ancestors.FoldBack(new XElement(s_asc + CorrectionNode, new XAttribute(Identifier, name), CorrectionNodes(s_asc, cdl)), static (inner, ancestor)
                => new XElement(s_asc + ancestor, inner)))
            : None;

    internal static IO<Unit> Saved(XElement root, Stream stream)
        => IO.liftAsync(async env => {
            XmlWriter writer = XmlWriter.Create(stream, new XmlWriterSettings {
                Encoding = new UTF8Encoding(encoderShouldEmitUTF8Identifier: false), Indent = true,
                NewLineChars = "\n", Async = true,
            });
            await using (writer.ConfigureAwait(false))
                await root.SaveAsync(writer, env.Token).ConfigureAwait(false);
            return unit;
        });

    private static Option<Seq<XElement>> Nodes(ColorTransform step, Dialect dialect)
        => step switch {
            ColorTransform.Cube { KeptTone: 0f, KeptColor: 0f } cube =>
                from interpolation in s_interpolations.Of(Interpolation, cube.Interpolation)
                let edge = cube.Lattice.Size
                let samples = LutFormat.Transposed(cube.Lattice.Data.ToArray(), edge, 1f)
                select Normalized(cube.Lattice.DomainMinimum, cube.Lattice.DomainMaximum).Add(Node(ClfNode.Lut3D.Key, interpolation,
                    Grid([edge, edge, edge, 3], at => samples[at]))),
            ColorTransform.ChannelCurve curve => (curve.Inversion.IsSome, dialect == Dialect.Ctf) switch {
                _ when !TensorPrimitives.IsFiniteAll(curve.Table.Data) => None,
                (false, _) when curve.HueAdjust && !LutFormat.Uniform(curve.Table.DomainMinimum, curve.Table.DomainMaximum) => None,
                (false, _) => Some((curve.Table.HalfDomain ? [] : Normalized(curve.Table.DomainMinimum, curve.Table.DomainMaximum)).Add(Curved(ClfNode.Lut1D.Key, curve))),
                (true, true) => Some(Curved(ClfNode.InverseLut1D.Key, curve).Cons((curve.Table.DomainMinimum, curve.Table.DomainMaximum) == LutFormat.s_unitDomain
                    ? []
                    : Seq(Matrix(Matrix4x4.CreateScale(curve.Table.DomainMaximum - curve.Table.DomainMinimum) with { Translation = curve.Table.DomainMinimum })))),
                _ => None,
            },
            ColorTransform.Affine affine => Some(Seq(Matrix(affine.Matrix))),
            ColorTransform.Range range => s_clamps.Of(Style, range.Clamps).Filter(_ => Bounded(range)).Map(style => Seq(Node(
                ClfNode.Range.Key,
                style,
                range.Minimum.ToSeq().Bind(static bound => Seq(new XElement(MinIn, Invariant(bound.In)), new XElement(MinOut, Invariant(bound.Out)))),
                range.Maximum.ToSeq().Bind(static bound => Seq(new XElement(MaxIn, Invariant(bound.In)), new XElement(MaxOut, Invariant(bound.Out))))))),
            ColorTransform.Log log => s_logs.Of(Style, (None, log.Curve.Camera.IsSome, log.Inverted)).Map(style => Seq(Node(
                ClfNode.Log.Key,
                style,
                Parameters(LogParams, channel =>
                    Seq((LogBase, log.Curve.Base), (LogSideSlope, log.Curve.LogSideSlope[channel]), (LogSideOffset, log.Curve.LogSideOffset[channel]), (LinSideSlope,
                        log.Curve.LinSideSlope[channel]), (LinSideOffset, log.Curve.LinSideOffset[channel]))
                    + log.Curve.Camera.ToSeq().Bind(camera => Seq((LinSideBreak, camera.LinSideBreak[channel]), (LinearSlope, camera.LinearSlope[channel]))))))),
            ColorTransform.Exponent exponent => s_exponents.Of(Style, (exponent.Style, exponent.Inverted)).Map(style => Seq(Node(
                ClfNode.Exponent.Key,
                style,
                Parameters(ExponentParams, channel => exponent.Style.HasToe
                    ? Seq((ExponentValue, exponent.Power[channel]), (OffsetValue, exponent.Offset[channel]))
                    : Seq((ExponentValue, exponent.Power[channel])))))),
            ColorTransform.Cdl cdl => s_corrections.Of(Style, (cdl.Clamps, cdl.Inverted)).Map(style => Seq(Node(ClfNode.Cdl.Key, style, CorrectionNodes(XNamespace.None, cdl)))),
            ColorTransform.GamutCompression compression => (dialect == Dialect.Ctf, compression.Compression) switch {
                (true, var held) when held.Power >= 1f && held.Power <= (float)Half.MaxValue && Vector3.AllWhereAllBitsSet(
                    Vector3.GreaterThanOrEqual(held.Limit, new Vector3(1.001f)) & Vector3.LessThanOrEqual(held.Limit,
                        new Vector3((float)Half.MaxValue)) & Vector3.LessThanOrEqual(held.Threshold, new Vector3(0.9995f))) => s_compressions.Of(Style,
                        compression.Inverted).Map(style => Seq(Node(
                    ClfNode.FixedFunction.Key,
                    style,
                    new XAttribute(FixedParams, string.Join(' ', Seq(held.Limit.X, held.Limit.Y, held.Limit.Z, held.Threshold.X, held.Threshold.Y, held.Threshold.Z,
                        held.Power).Map(Invariant)))))),
                _ => None,
            },
            ColorTransform.Sequence sequence => Nodes(sequence.Steps, dialect),
            ColorTransform.Cube or ColorTransform.FixedFunction or ColorTransform.Transfer or ColorTransform.Primary or ColorTransform.Tone or ColorTransform.RgbCurve
                or ColorTransform.HueCurve or ColorTransform.HueRange or ColorTransform.HueWeight or ColorTransform.Moves or ColorTransform.GamutFit or ColorTransform.SelectiveColor or ColorTransform.Wheels or ColorTransform.Ramp
                or ColorTransform.ToneCurve or ColorTransform.Aces or ColorTransform.Eetf or ColorTransform.Photoreceptor or ColorTransform.Film => None,
        };

    private static Option<Seq<XElement>> Nodes(Seq<ColorTransform> steps, Dialect dialect) => steps.TraverseM(step => Nodes(step, dialect)).As().Map(static nodes => nodes.Flatten());

    private static XElement[] CorrectionNodes(XNamespace space, ColorTransform.Cdl cdl)
        => [
        new(space + SopNode, new XElement(space + nameof(cdl.Slope), LutFormat.Spaced(cdl.Slope)), new XElement(space + nameof(cdl.Offset), LutFormat.Spaced(cdl.Offset)),
            new XElement(space + nameof(cdl.Power), LutFormat.Spaced(cdl.Power))),
        new(space + SatNode, new XElement(space + nameof(cdl.Saturation), Invariant(cdl.Saturation))),
    ];

    private static XElement Node(string name, params object?[] content) => new(name, new XAttribute(InBitDepth, s_float), new XAttribute(OutBitDepth, s_float), content);

    private static XElement Curved(string name, ColorTransform.ChannelCurve curve)
        => Node(
            name,
            curve.Table.HalfDomain ? new XAttribute(HalfDomain, XmlConvert.ToString(value: true)) : null,
            curve.HueAdjust ? new XAttribute(HueAdjust, HueRestore) : null,
            Grid([curve.Table.Length, 3], at => curve.Table.Data[at]));

    private static XElement Matrix(Matrix4x4 matrix) {
        int columns = matrix.Translation == Vector3.Zero ? 3 : 4;
        return Node(ClfNode.Matrix.Key, Grid([3, columns], at => matrix[at % columns, at / columns]));
    }

    private static Seq<XElement> Normalized(Vector3 minimum, Vector3 maximum)
        => (minimum, maximum) == LutFormat.s_unitDomain
            ? [] : [Matrix(Matrix4x4.CreateScale(Vector3.One / (maximum - minimum)) with { Translation = -minimum / (maximum - minimum) })];

    private static XElement Grid(int[] dimensions, Func<int, float> value)
        => new(ArrayNode, new XAttribute(Dimensions, string.Join(' ', dimensions)), new TableText(new LutFormat.Section("\n", dimensions.Aggregate(1, static (count,
            length) => count * length), dimensions[^1], value)));

    private static Seq<XElement> Parameters(string element, Func<int, Seq<(string Name, float Value)>> channel)
        => Seq(0, 1, 2).Map(channel).Strict() switch {
            var channels when channels.Distinct().Count is 1 => channels.Take(1).Map(held => new XElement(element, Attributes(held))),
            var channels => channels.Map((held, at) => new XElement(element, new XAttribute(Channel, s_channels[at]), Attributes(held))),
        };

    private static Seq<XAttribute> Attributes(Seq<(string Name, float Value)> held) => held.Map(static attribute => new XAttribute(attribute.Name, Invariant(attribute.Value)));

    private static string Invariant(float value) => value.ToString(CultureInfo.InvariantCulture);
}
