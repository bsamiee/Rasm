using System.Globalization;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using System.Text;
using System.Xml;
using System.Xml.Linq;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Imaging.Color;
using Rasm.Imaging.Quantization;
using TinyEXR;

namespace Rasm.Imaging.Files;

// --- [MODELS] --------------------------------------------------------------------------

public sealed partial class LutFormat {
    [SmartEnum<string>]
    private sealed partial class ClfLogStyle {
        public static readonly ClfLogStyle Log10 = new("log10", Some(10f), camera: false, inverted: false);
        public static readonly ClfLogStyle AntiLog10 = new("antiLog10", Some(10f), camera: false, inverted: true);
        public static readonly ClfLogStyle Log2 = new("log2", Some(2f), camera: false, inverted: false);
        public static readonly ClfLogStyle AntiLog2 = new("antiLog2", Some(2f), camera: false, inverted: true);
        public static readonly ClfLogStyle LinToLog = new("linToLog", None, camera: false, inverted: false);
        public static readonly ClfLogStyle LogToLin = new("logToLin", None, camera: false, inverted: true);
        public static readonly ClfLogStyle CameraLinToLog = new("cameraLinToLog", None, camera: true, inverted: false);
        public static readonly ClfLogStyle CameraLogToLin = new("cameraLogToLin", None, camera: true, inverted: true);

        public Option<float> Base { get; }
        public bool Camera { get; }
        public bool Inverted { get; }
    }

    [SmartEnum<string>]
    private sealed partial class FixedFunctionStyle {
        public static readonly FixedFunctionStyle GamutComp13Fwd = new("GamutComp13Fwd", inverted: false);
        public static readonly FixedFunctionStyle GamutComp13Rev = new("GamutComp13Rev", inverted: true);

        public bool Inverted { get; }
    }

    [SmartEnum<string>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
    [KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
    [KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
    private sealed partial class ClfNode {
        public static readonly ClfNode Matrix = new("Matrix", Some(ReadMatrix), ctf: false);
        public static readonly ClfNode Lut1D = new("LUT1D", Some<Func<XElement, Fin<ColorTransform>>>(static node => ReadCurve(node, inverted: false)), ctf: false);
        public static readonly ClfNode InverseLut1D = new("InverseLUT1D", Some<Func<XElement, Fin<ColorTransform>>>(static node => ReadCurve(node, inverted: true)), ctf: true);
        public static readonly ClfNode Lut3D = new("LUT3D", Some(ReadLattice), ctf: false);
        public static readonly ClfNode Range = new("Range", Some(ReadRange), ctf: false);
        public static readonly ClfNode Log = new("Log", Some(ReadLog), ctf: false);
        public static readonly ClfNode Exponent = new("Exponent", Some<Func<XElement, Fin<ColorTransform>>>(static node => ReadExponent(node, ExponentParams, ExponentValue)), ctf: false);
        public static readonly ClfNode Gamma = new("Gamma", Some<Func<XElement, Fin<ColorTransform>>>(static node => ReadExponent(node, "GammaParams", "gamma")), ctf: true);
        public static readonly ClfNode Cdl = new("ASC_CDL", Some(ReadCdl), ctf: false);
        public static readonly ClfNode FixedFunction = new("FixedFunction", Some(ReadFixed), ctf: true);
        public static readonly ClfNode Description = new("Description", None, ctf: false);
        public static readonly ClfNode InputDescriptor = new("InputDescriptor", None, ctf: false);
        public static readonly ClfNode OutputDescriptor = new("OutputDescriptor", None, ctf: false);
        public static readonly ClfNode Info = new("Info", None, ctf: false);
        public static readonly ClfNode Id = new("Id", None, ctf: false);

        public Option<Func<XElement, Fin<ColorTransform>>> Read { get; }
        public bool Ctf { get; }
    }

    [SmartEnum<string>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
    private sealed partial class ClfInterpolation {
        public static readonly ClfInterpolation Trilinear = new("trilinear", LutInterpolation.Trilinear);
        public static readonly ClfInterpolation Tetrahedral = new("tetrahedral", LutInterpolation.Tetrahedral);

        public LutInterpolation Interpolation { get; }

        public static ClfInterpolation Of(LutInterpolation interpolation) => interpolation is LutInterpolation.Trilinear ? Trilinear : Tetrahedral;
    }

    [SmartEnum<string>]
    private sealed partial class RangeStyle {
        public static readonly RangeStyle Clamp = new("Clamp", clamps: true);
        public static readonly RangeStyle NoClamp = new("noClamp", clamps: false);

        public bool Clamps { get; }
    }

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
    private static readonly FrozenDictionary<string, float> s_depths = OutputDepth.Items
        .Where(static depth => depth != OutputDepth.UInt14)
        .ToFrozenDictionary(Token, static depth => depth.Levels.Match(Some: static levels => levels.MaxCode, None: 1f), StringComparer.Ordinal);

    private static LutFormat ProcessList(string key, bool ctf)
        => Xml(key,
            document =>
                from root in document.Root is { Name.LocalName: ProcessListNode } held ? Fin.Succ(held) : Fault.Of(ImagingReason.Malformed, key, document.Root is { } other ? Line(other) : 1)
                from steps in toSeq(root.Elements())
                    .Filter(static node => !Attribute(node, "bypass").Bind(parseBool).Exists(identity))
                    .Traverse(node => ClfNode.TryGet(node.Name.LocalName, out ClfNode? kind) && (ctf || !kind.Ctf)
                        ? kind.Read.Traverse(read => read(node)).As()
                        : Fault.Of(ImagingReason.Unsupported, node.Name.LocalName, Line(node)))
                    .As()
                select ColorTransform.Of(steps.Somes()),
            (table, name) => table.Steps.TraverseM(step => Nodes(step, ctf)).As().Map(nodes =>
                new XElement(ProcessListNode, new XAttribute(Identifier, name), ctf ? new XAttribute("version", table.Steps.Exists(static step => step is ColorTransform.GamutCompression) ? "2.1" : "2") : new XAttribute("compCLFversion", "3"),
                    nodes.Flatten() switch { { IsEmpty: true } => Seq(Matrix(Matrix4x4.Identity)), var written => written })));

    private static LutFormat Correction(string key, Seq<string> ancestors)
        => Xml(key,
            static document => toSeq(document.Descendants()).Find(static element => element.Name.LocalName is CorrectionNode).ToFin(Fault.Of(ImagingReason.Missing, CorrectionNode))
                .Bind(CorrectionValues)
                .Map(static values => (ColorTransform)new ColorTransform.Cdl(CdlStyle.FwdNoClamp, values.Slope, values.Offset, values.Power, values.Saturation)),
            (table, name) => table.Steps is [ColorTransform.Cdl cdl] && (cdl.Style == CdlStyle.Fwd || cdl.Style == CdlStyle.FwdNoClamp)
                ? Some(ancestors.FoldBack(new XElement(s_asc + CorrectionNode, new XAttribute(Identifier, name), CorrectionNodes(s_asc, cdl)), static (inner, ancestor) => new XElement(s_asc + ancestor, inner)))
                : None);

    private static LutFormat Xml(string key, Func<XDocument, Fin<ColorTransform>> read, Func<ColorTransform, string, Option<XElement>> write)
        => new(key, $".{key}", bytes => Loaded(bytes).Bind(read), (table, name, _) => Written(write(table, name), key, static (root, stream) => IO.liftAsync(async env => {
            XmlWriter writer = XmlWriter.Create(stream, new XmlWriterSettings { Encoding = new UTF8Encoding(encoderShouldEmitUTF8Identifier: false), Indent = true, NewLineChars = "\n", Async = true });
            await using (writer.ConfigureAwait(false))
                await root.SaveAsync(writer, env.Token).ConfigureAwait(false);
            return unit;
        })));

    private static Fin<XDocument> Loaded(ReadOnlyMemory<byte> bytes)
        => Try.lift(() => XDocument.Load(bytes.AsStream(), LoadOptions.SetLineInfo)).Run()
            .MapFail(static error => error.Exception.Bind(static cause => cause is XmlException xml ? Some((xml.LineNumber, xml.LinePosition)) : None)
                .Match<Error>(Some: at => Fault.Of(ImagingReason.Malformed, at, inner: error), None: () => error));

    private static Fin<ColorTransform> ReadMatrix(XElement node)
        => from read in (Depths(node), Values(node)).Apply(static (scales, array) => (Scales: scales, Array: array)).As()
           from columns in (read.Array.Dimensions, read.Array.Values.Length) switch {
               ([3f, 3f] or [3f, 3f, 3f], 9) => Fin.Succ(3),
               ([3f, 4f] or [3f, 4f, 3f], 12) => 4,
               _ => Malformed(node),
           }
           select (ColorTransform)new ColorTransform.Affine(Matrix4x4.CreateScale(read.Scales.In) * Homogeneous(read.Array.Values, columns) * Matrix4x4.CreateScale(1f / read.Scales.Out));

    private static Fin<ColorTransform> ReadCurve(XElement node, bool inverted) {
        return
            from modes in (Enabled("rawHalfs"), Enabled(HalfDomain)).Apply(static (raw, half) => (Raw: raw, Half: half)).As()
            from scales in Depths(node)
            from array in Values(node)
            from entries in (modes.Raw ? Halves(array.Values) : Some(array.Values)).ToFin(Malformed(node))
            from width in (array.Dimensions is [var length, (1f or 3f) and var columns] && entries.Length == (double)length * columns ? Some((int)columns) : None).ToFin(Malformed(node))
            from _ in Fault.Unless(Attribute(node, HueAdjust).ForAll(static held => held is HueRestore), ImagingReason.Unsupported, node.Name.LocalName, Line(node))
            from linear in Fault.Unless(Attribute(node, Interpolation).ForAll(static held => held is "linear"), ImagingReason.Unsupported, node.Name.LocalName, Line(node))
            from curve in Curve(Divided(width is 3 ? entries : Interleaved(entries, entries, entries), inverted ? scales.In : scales.Out), s_unitDomain, modes.Half, Attribute(node, HueAdjust).IsSome)
            from table in inverted ? curve.Inverse() : curve
            from indexed in inverted ? table : Indexed(node, scales.In, entries.Length / width, table)
            select indexed;

        Fin<bool> Enabled(string name) => Attribute(node, name).Match(
            Some: value => parseBool(value).Filter(identity).ToFin(Fault.Of(ImagingReason.Malformed, (name, value), Line(node))),
            None: static () => false);
    }

    private static Fin<ColorTransform> ReadLattice(XElement node)
        => from read in (
                Depths(node),
                Values(node),
                Attribute(node, Interpolation).Match<Fin<LutInterpolation>>(
                    Some: token => ClfInterpolation.TryGet(token, out ClfInterpolation? held) ? held.Interpolation : Malformed(node),
                    None: static () => ClfInterpolation.Trilinear.Interpolation))
            .Apply(static (scales, array, interpolation) => (Scales: scales, Array: array, Interpolation: interpolation))
            .As()
           from size in (read.Array.Dimensions is [.. var edges, 3f] ? Sized(edges, 3) : None).Filter(edge => read.Array.Values.Length == 3 * Cubed(edge)).ToFin(Malformed(node))
           from cube in Lattice(size, Transposed(read.Array.Values, size, 1f / read.Scales.Out), s_unitDomain, read.Interpolation)
           from table in Indexed(node, read.Scales.In, size, cube)
           select table;

    private static Fin<ColorTransform> ReadRange(XElement node)
        => from scales in Depths(node)
           from stated in (
                   Bound(node, MinIn, MinOut, scales),
                   Bound(node, MaxIn, MaxOut, scales),
                   Attribute(node, Style).Match<Fin<RangeStyle>>(Some: token => RangeStyle.TryGet(token, out RangeStyle? held) ? held : Malformed(node), None: static () => RangeStyle.Clamp))
               .Apply(static (minimum, maximum, style) => new ColorTransform.Range(minimum, maximum, style.Clamps)).As()
           from _ in Fault.Unless(Bounded(stated), ImagingReason.Malformed, ClfNode.Range.Key, Line(node))
           select (ColorTransform)stated;

    private static bool Bounded(ColorTransform.Range range)
        => range.Minimum.Match(
            Some: low => range.Maximum.Match(Some: high => high.In > low.In && high.Out >= low.Out, None: () => range.Clamps && Close(low.In, low.Out)),
            None: () => range.Maximum.Match(Some: high => range.Clamps && Close(high.In, high.Out), None: static () => false));

    private static bool Close(float left, float right) => float.Abs(left - right) <= 1e-6f * float.Max(1f, float.Max(float.Abs(left), float.Abs(right)));

    private static Fin<ColorTransform> ReadLog(XElement node)
        => from style in Attribute(node, Style).Bind(static token => ClfLogStyle.TryGet(token, out ClfLogStyle? style) ? Some(style) : None).ToFin(Malformed(node))
           from curve in style.Base.Match(
               Some: static logBase => new LogCurve(logBase, Vector3.One, Vector3.Zero, Vector3.One, Vector3.Zero),
               None: () => Channels(node, LogParams).Bind(channels =>
                   !style.Camera && channels.Exists(static held => held.Exists(static element => s_cineon.Exists(name => Attribute(element, name).IsSome)))
                       ? Converted(node, channels)
                       : Parametric(node, channels, style.Camera)))
           select (ColorTransform)new ColorTransform.Log(curve, style.Inverted);

    private static Fin<ColorTransform> ReadExponent(XElement node, string parameters, string exponent)
        => from style in Attribute(node, Style).Bind(static token => ExponentStyle.TryGet(token, out ExponentStyle? style) ? Some(style) : None).ToFin(Malformed(node))
           let least = style.MonCurve ? (Power: 1f + 1e-6f, Offset: 1e-6f) : (Power: 1f, Offset: 0f)
           from channels in Channels(node, parameters)
           from stated in (Stated(channels, exponent), Stated(channels, OffsetValue)).Apply(static (powers, offsets) => (Powers: powers, Offsets: offsets)).As()
           from _ in Fault.Unless(
               stated.Powers.Zip(stated.Offsets).ForAll(channel => channel.First.Match(
                   Some: power => channel.Second.Match(
                       Some: offset => style.MonCurve && power is >= 1f and <= 10f && offset is >= 0f and <= 0.9f,
                       None: () => !style.MonCurve && power > 0f),
                   None: () => channel.Second.IsNone)),
               ImagingReason.Range, parameters, Line(node))
           select (ColorTransform)new ColorTransform.Exponent(
               style,
               Across(stated.Powers, power => style.MonCurve ? float.Max(power.IfNone(least.Power), least.Power) : power.IfNone(least.Power)),
               Across(stated.Offsets, offset => float.Max(offset.IfNone(least.Offset), least.Offset)));

    private static Fin<ColorTransform> ReadFixed(XElement node)
        => from token in Attribute(node, Style).ToFin(Malformed(node))
           from style in (FixedFunctionStyle.TryGet(token, out FixedFunctionStyle? found) ? Some(found) : None).ToFin(Fault.Of(ImagingReason.Unsupported, token, Line(node)))
           from compression in Attribute(node, FixedParams).Bind(static text => Numbers(text)).ToFin(Malformed(node)).Bind(Fin<GamutCompression> (values) =>
               values is [var limitCyan, var limitMagenta, var limitYellow, var thresholdCyan, var thresholdMagenta, var thresholdYellow, var power]
                   ? GamutCompression.TryCreate(
                       new Vector3(thresholdCyan, thresholdMagenta, thresholdYellow), new Vector3(limitCyan, limitMagenta, limitYellow), power, out GamutCompression? held, out Fault<ImagingReason>? fault)
                       ? held
                       : fault
                   : Malformed(node))
           select (ColorTransform)new ColorTransform.GamutCompression(compression, style.Inverted);

    private static Fin<ColorTransform> ReadCdl(XElement node)
        => from read in (
                Attribute(node, Style).Match(
                    Some: static token => CdlStyle.TryGet(token, out CdlStyle? style)
                        ? Some(style)
                        : toSeq(CdlStyle.Items).Find(item => string.Equals(item.Clf2Name, token, StringComparison.OrdinalIgnoreCase)),
                    None: static () => Some(CdlStyle.Fwd)).ToFin(Malformed(node)),
                CorrectionValues(node))
            .Apply(static (style, values) => (Style: style, Values: values))
            .As()
           select (ColorTransform)new ColorTransform.Cdl(read.Style, read.Values.Slope, read.Values.Offset, read.Values.Power, read.Values.Saturation);

    private static Fin<(Vector3 Slope, Vector3 Offset, Vector3 Power, float Saturation)> CorrectionValues(XElement correction)
        => from values in (
                Field(correction, SopNode, nameof(ColorTransform.Cdl.Slope), Triple, Vector3.One),
                Field(correction, SopNode, nameof(ColorTransform.Cdl.Offset), Triple, Vector3.Zero),
                Field(correction, SopNode, nameof(ColorTransform.Cdl.Power), Triple, Vector3.One),
                Field(correction, SatNode, nameof(ColorTransform.Cdl.Saturation), Single<float>, 1f))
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
                from entries in Numbers(map.Value.Replace('@', ' ')).Bind(static values => values is [var low, var lowAt, var high, var highAt] ? Some((Low: low, LowAt: lowAt, High: high, HighAt: highAt)) : None).ToFin(Malformed(map))
                select ColorTransform.Of([new ColorTransform.Range((entries.Low / scale, entries.LowAt / (length - 1)), (entries.High / scale, entries.HighAt / (length - 1))), table]),
            None: () => table);

    private static Fin<Option<(float In, float Out)>> Bound(XElement node, string input, string output, (float In, float Out) scales)
        => (Child(node, input), Child(node, output)) switch {
            var (inside, outside) when inside.IsNone && outside.IsNone => Option<(float In, float Out)>.None,
            var (inside, outside) => (from value in inside.Bind(static element => Single<float>(element.Value)) from mapped in outside.Bind(static element => Single<float>(element.Value))
                                      select Some((value / scales.In, mapped / scales.Out))).ToFin(Malformed(node)),
        };

    private static Fin<LogCurve> Converted(XElement node, Seq<Option<XElement>> channels)
        => from stated in channels.Traverse(held => held.Map(static element => s_cineon.Map(name => Attribute(element, name).Bind(Single<double>)).Somes()).Filter(static values => values.Count is 5).ToFin(Malformed(node))
                .Bind(values => values is [var gamma, var white, var black, var highlight, var shadow] && gamma > 0.01d && white > black && highlight > shadow
                    ? Fin.Succ((Gamma: gamma, White: white / 1023d, Black: black / 1023d, Highlight: highlight, Shadow: shadow))
                    : Fault.Of(ImagingReason.Range, LogParams, Line(node))))
            .As()
           let parameters = stated.Map(static held => (0.002d * 1023d / held.Gamma) switch {
               var factor => ((held.Highlight - held.Shadow) / (1d - double.Pow(10d, double.Min((held.Black - held.White) * factor, -0.0001d)))) switch {
                   var gain => (LogSlope: 1d / factor, LogOffset: held.White, LinSlope: 1d / gain, LinOffset: (gain - held.Highlight) / gain),
               },
           }).Strict()
           select new LogCurve(
               10f, Across(parameters, static held => (float)held.LogSlope), Across(parameters, static held => (float)held.LogOffset),
               Across(parameters, static held => (float)held.LinSlope), Across(parameters, static held => (float)held.LinOffset));

    private static Fin<LogCurve> Parametric(XElement node, Seq<Option<XElement>> channels, bool camera)
        => from stated in (Stated(channels, LogBase), Stated(channels, LogSideSlope), Stated(channels, LogSideOffset), Stated(channels, LinSideSlope), Stated(channels, LinSideOffset), Stated(channels, LinSideBreak), Stated(channels, LinearSlope))
               .Apply(static (bases, logSlopes, logOffsets, linSlopes, linOffsets, breaks, slopes) => (
                   Bases: bases.Somes().Distinct(), LogSlope: Filled(logSlopes, 1f), LogOffset: Filled(logOffsets, 0f), LinSlope: Filled(linSlopes, 1f), LinOffset: Filled(linOffsets, 0f), Breaks: breaks, Slopes: slopes))
               .As()
           from logBase in stated.Bases switch {
               [] => Fin.Succ(2f),
               [> 0f and not 1f and var held] => held,
               _ => Malformed(node),
           }
           from _ in Fault.Unless(
               !Vector3.AnyWhereAllBitsSet(Vector3.Equals(stated.LogSlope, Vector3.Zero) | Vector3.Equals(stated.LinSlope, Vector3.Zero)) && stated.Breaks.ForAll(held => held.IsSome == camera) && (camera || stated.Slopes.ForAll(static held => held.IsNone)),
               ImagingReason.Malformed, LogParams, Line(node))
           let curve = LogCurve.Of(logBase, stated.LogSlope, stated.LogOffset, stated.LinSlope, stated.LinOffset, Filled(stated.Breaks, 0f))
           select curve with {
               Camera = curve.Camera.Filter(_ => camera).Map(joint => (joint.LinSideBreak, new Vector3([.. stated.Slopes.Map((held, at) => held.IfNone(joint.LinearSlope[at]))]))),
           };

    private static Fin<Seq<Option<XElement>>> Channels(XElement node, string name)
        => Children(node, name) switch {
            var elements => Fault.Unless(
                elements.ForAll(static element => Attribute(element, Channel).ForAll(static letter => s_channels.Exists(known => string.Equals(known, letter, StringComparison.OrdinalIgnoreCase)))),
                ImagingReason.Malformed, name, Line(node))
                .Map(_ => s_channels.Map(letter => elements.Filter(element => Attribute(element, Channel).ForAll(held => string.Equals(held, letter, StringComparison.OrdinalIgnoreCase))).Last).Strict()),
        };

    private static Fin<Seq<Option<float>>> Stated(Seq<Option<XElement>> channels, string name)
        => channels.Traverse(held => held.Bind(element => Attribute(element, name).Map(text => Single<float>(text).ToFin(Malformed(element)))).Traverse(static value => value).As()).As();

    private static Vector3 Filled(Seq<Option<float>> channels, float absent) => Across(channels, held => held.IfNone(absent));

    private static Fin<(float In, float Out)> Depths(XElement node)
        => (Depth(node, InBitDepth), Depth(node, OutBitDepth)).Apply(static (input, output) => (In: input, Out: output)).As();

    private static Fin<float> Depth(XElement node, string name)
        => Attribute(node, name)
            .Bind(static token => s_depths.TryGetValue(token, out float scale) ? Some(scale) : None)
            .ToFin(Malformed(node));

    private static Fin<(float[] Dimensions, float[] Values)> Values(XElement node)
        => (from array in Child(node, ArrayNode)
            from dimensions in Attribute(array, Dimensions).Bind(static text => Numbers(text))
            let text = array.Value
            from values in Numbers(text, (int)double.Clamp(dimensions.Aggregate(1d, static (count, length) => count * length), 0d, (text.Length + 1) / 2))
            select (dimensions, values)).ToFin(Malformed(node));

    private static string Token(OutputDepth depth) => string.Create(CultureInfo.InvariantCulture, $"{depth.Bits}{(depth.Levels.IsSome ? 'i' : 'f')}");

    private static float[] Divided(float[] values, float divisor) {
        TensorPrimitives.Divide(values, divisor, values);
        return values;
    }

    private static Option<float[]> Halves(float[] codes) {
        using SpanOwner<ushort> bits = SpanOwner<ushort>.Allocate(codes.Length);
        float[] values = GC.AllocateUninitializedArray<float>(codes.Length);
        TensorPrimitives.ConvertSaturating(codes, bits.Span);
        TensorPrimitives.ConvertToSingle(MemoryMarshal.Cast<ushort, Half>(bits.Span), values);
        return TensorPrimitives.IsIntegerAll(codes) && !codes.ContainsAnyExceptInRange(0f, ushort.MaxValue) ? values : None;
    }

    private static Option<Seq<XElement>> Nodes(ColorTransform step, bool ctf)
        => step.SwitchPartially(
            ctf,
            @default: static (_, _) => Option<Seq<XElement>>.None,
            cube: static (_, cube) => Some(Normalized(cube.Lattice.DomainMinimum, cube.Lattice.DomainMaximum).Add(Node(
                ClfNode.Lut3D.Key,
                new XAttribute(Interpolation, ClfInterpolation.Of(cube.Interpolation).Key),
                Grid([cube.Lattice.Size, cube.Lattice.Size, cube.Lattice.Size, 3], Transposed(cube.Lattice.Data, cube.Lattice.Size, 1f))))),
            channelCurve: static (ctf, curve) => (curve.Inversion.IsSome, ctf) switch {
                (false, _) when curve.HueAdjust && !Uniform(curve.Table.DomainMinimum, curve.Table.DomainMaximum) => None,
                (false, _) => Some((curve.Table.HalfDomain ? [] : Normalized(curve.Table.DomainMinimum, curve.Table.DomainMaximum)).Add(Curved(ClfNode.Lut1D.Key, curve))),
                (true, true) => Some(Curved(ClfNode.InverseLut1D.Key, curve).Cons(curve.Table.HalfDomain || (curve.Table.DomainMinimum, curve.Table.DomainMaximum) == s_unitDomain
                    ? []
                    : Seq(Matrix(Matrix4x4.CreateScale(curve.Table.DomainMaximum - curve.Table.DomainMinimum) with { Translation = curve.Table.DomainMinimum })))),
                _ => None,
            },
            affine: static (_, affine) => Some(Seq(Matrix(affine.Matrix))),
            range: static (_, range) => !Bounded(range) ? None : Some(Seq(Node(
                ClfNode.Range.Key,
                new XAttribute(Style, (range.Clamps ? RangeStyle.Clamp : RangeStyle.NoClamp).Key),
                range.Minimum.ToSeq().Bind(static bound => Seq(new XElement(MinIn, Invariant(bound.In)), new XElement(MinOut, Invariant(bound.Out)))),
                range.Maximum.ToSeq().Bind(static bound => Seq(new XElement(MaxIn, Invariant(bound.In)), new XElement(MaxOut, Invariant(bound.Out))))))),
            log: static (_, log) => Some(Seq(Node(
                ClfNode.Log.Key,
                new XAttribute(Style, ((log.Curve.Camera.IsSome, log.Inverted) switch {
                    (true, true) => ClfLogStyle.CameraLogToLin,
                    (true, false) => ClfLogStyle.CameraLinToLog,
                    (false, true) => ClfLogStyle.LogToLin,
                    _ => ClfLogStyle.LinToLog,
                }).Key),
                Parameters(LogParams, channel =>
                    Seq((LogBase, log.Curve.Base), (LogSideSlope, log.Curve.LogSideSlope[channel]), (LogSideOffset, log.Curve.LogSideOffset[channel]), (LinSideSlope, log.Curve.LinSideSlope[channel]), (LinSideOffset, log.Curve.LinSideOffset[channel]))
                    + log.Curve.Camera.ToSeq().Bind(camera => Seq((LinSideBreak, camera.LinSideBreak[channel]), (LinearSlope, camera.LinearSlope[channel]))))))),
            exponent: static (_, exponent) => Some(Seq(Node(
                ClfNode.Exponent.Key,
                new XAttribute(Style, exponent.Style.Key),
                Parameters(ExponentParams, channel => exponent.Style.MonCurve
                    ? Seq((ExponentValue, exponent.Power[channel]), (OffsetValue, exponent.Offset[channel]))
                    : Seq((ExponentValue, exponent.Power[channel])))))),
            cdl: static (_, cdl) => Some(Seq(Node(ClfNode.Cdl.Key, new XAttribute(Style, cdl.Style.Key), CorrectionNodes(XNamespace.None, cdl)))),
            gamutCompression: static (ctf, compression) => (ctf, compression.Compression) switch {
                (true, var held) when held.Power >= 1f && held.Power <= (float)Half.MaxValue && Vector3.AllWhereAllBitsSet(
                    Vector3.GreaterThanOrEqual(held.Limit, new Vector3(1.001f)) & Vector3.LessThanOrEqual(held.Limit, new Vector3((float)Half.MaxValue)) & Vector3.LessThanOrEqual(held.Threshold, new Vector3(0.9995f))) => Some(Seq(Node(
                    ClfNode.FixedFunction.Key,
                    new XAttribute(Style, (compression.Inverted ? FixedFunctionStyle.GamutComp13Rev : FixedFunctionStyle.GamutComp13Fwd).Key),
                    new XAttribute(FixedParams, string.Join(' ', Seq(held.Limit.X, held.Limit.Y, held.Limit.Z, held.Threshold.X, held.Threshold.Y, held.Threshold.Z, held.Power).Map(Invariant)))))),
                _ => None,
            },
            sequence: static (ctf, sequence) => sequence.Steps.TraverseM(step => Nodes(step, ctf)).As().Map(static nodes => nodes.Flatten()));

    private static XElement[] CorrectionNodes(XNamespace space, ColorTransform.Cdl cdl) => [
        new(space + SopNode, new XElement(space + nameof(cdl.Slope), Spaced(cdl.Slope)), new XElement(space + nameof(cdl.Offset), Spaced(cdl.Offset)), new XElement(space + nameof(cdl.Power), Spaced(cdl.Power))),
        new(space + SatNode, new XElement(space + nameof(cdl.Saturation), Invariant(cdl.Saturation))),
    ];

    private static XElement Node(string name, params object?[] content)
        => new(name, new XAttribute(InBitDepth, s_float), new XAttribute(OutBitDepth, s_float), content);

    private static XElement Curved(string name, ColorTransform.ChannelCurve curve)
        => Node(
            name,
            curve.Table.HalfDomain ? new XAttribute(HalfDomain, XmlConvert.ToString(value: true)) : null,
            curve.HueAdjust ? new XAttribute(HueAdjust, HueRestore) : null,
            Grid([curve.Table.Length, 3], curve.Table.Rows));

    private static XElement Matrix(Matrix4x4 matrix)
        => (matrix.Translation == Vector3.Zero ? 3 : 4) switch {
            var columns => Node(ClfNode.Matrix.Key, Grid([3, columns], Cells(matrix, columns))),
        };

    private static Seq<XElement> Normalized(Vector3 minimum, Vector3 maximum)
        => (minimum, maximum) == s_unitDomain ? [] : [Matrix(Matrix4x4.CreateScale(Vector3.One / (maximum - minimum)) with { Translation = -minimum / (maximum - minimum) })];

    private static XElement Grid(int[] dimensions, ReadOnlyMemory<float> values)
        => new(ArrayNode, new XAttribute(Dimensions, string.Join(' ', dimensions)), new TableText(Section.Of("\n", () => values.Span, dimensions[^1])));

    private static Seq<XElement> Parameters(string element, Func<int, Seq<(string Name, float Value)>> channel)
        => Seq(0, 1, 2).Map(channel).Strict() switch {
            var channels when channels.Distinct().Count is 1 => channels.Take(1).Map(held => new XElement(element, Attributes(held))),
            var channels => channels.Map((held, at) => new XElement(element, new XAttribute(Channel, s_channels[at]), Attributes(held))),
        };

    private static Seq<XAttribute> Attributes(Seq<(string Name, float Value)> held) => held.Map(static attribute => new XAttribute(attribute.Name, Invariant(attribute.Value)));

    private static string Invariant(float value) => value.ToString(CultureInfo.InvariantCulture);

    private static Option<XElement> Child(XElement node, string name) => Children(node, name).Head;

    private static Seq<XElement> Children(XElement node, string name) => toSeq(node.Elements()).Filter(element => string.Equals(element.Name.LocalName, name, StringComparison.OrdinalIgnoreCase));

    private static Option<string> Attribute(XElement node, string name) => Optional(node.Attribute(name)?.Value);

    private static int Line(XElement node) => ((IXmlLineInfo)node).LineNumber;

    private static Fault<ImagingReason> Malformed(XElement node) => Fault.Of(ImagingReason.Malformed, node.Name.LocalName, Line(node));

    private sealed class TableText(Section table) : XText("") {
        public override async Task WriteToAsync(XmlWriter writer, CancellationToken cancellationToken)
            => _ = await Section.Written(Seq(table), (text, _) => new ValueTask(writer.WriteStringAsync(Encoding.UTF8.GetString(text.Span)))).RunAsync(cancellationToken).ConfigureAwait(false);
    }
}
