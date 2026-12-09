using System.Globalization;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using System.Text;
using System.Xml;
using System.Xml.Linq;
using CommunityToolkit.HighPerformance;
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
    }

    private const string ProcessListNode = "ProcessList";
    private const string ArrayNode = "Array";
    private const string Dimensions = "dim";
    private const string Identifier = "id";
    private const string InBitDepth = "inBitDepth";
    private const string OutBitDepth = "outBitDepth";
    private const string Style = "style";
    private const string FixedParams = "params";
    private const float LeastLimit = 1.001f;
    private const float MostThreshold = 0.9995f;
    private const string Interpolation = "interpolation";
    private const string HalfDomain = "halfDomain";
    private const string HueAdjust = "hueAdjust";
    private const string HueRestore = "dw3";
    private const string MinIn = "minInValue";
    private const string MinOut = "minOutValue";
    private const string MaxIn = "maxInValue";
    private const string MaxOut = "maxOutValue";
    private const string Clamp = "Clamp";
    private const string NoClamp = "noClamp";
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
    private const string ChannelLetters = "RGB";
    private const string CorrectionNode = "ColorCorrection";
    private const string SopNode = "SOPNode";
    private const string SatNode = "SatNode";
    private static readonly XNamespace s_asc = "urn:ASC:CDL:v1.01";
    private static readonly string s_float = Token(OutputDepth.Float32);

    private static Fin<Seq<(Option<string> Id, ColorTransform.Cdl Correction)>> Corrections(XDocument document) =>
        from corrections in toSeq(document.Descendants()).Filter(static element => element.Name.LocalName is CorrectionNode)
            .Traverse(static correction => CorrectionValues(correction).Map(values =>
                (Optional(correction.Attribute(Identifier)?.Value), new ColorTransform.Cdl(CdlStyle.FwdNoClamp, values.Slope, values.Offset, values.Power, values.Saturation))))
            .As()
        from _ in Fault.Unless(!corrections.IsEmpty, ImagingReason.Missing, CorrectionNode)
        select corrections;

    private static LutFormat ProcessList(string key, bool ctf) =>
        Xml(key,
            document =>
                from root in document.Root is { Name.LocalName: ProcessListNode } held ? Fin.Succ(held) : Fault.Of(ImagingReason.Malformed, key, document.Root is { } other ? Line(other) : 1)
                from steps in toSeq(root.Elements())
                    .Filter(static node => !Flag(node, "bypass"))
                    .Traverse(node => ClfNode.TryGet(node.Name.LocalName, out ClfNode? kind) && (ctf || !kind.Ctf)
                        ? kind.Read.Traverse(read => read(node)).As()
                        : Fault.Of(ImagingReason.Unsupported, node.Name.LocalName, Line(node)))
                    .As()
                select ColorTransform.Of(steps.Somes()),
            (table, name) => table.Steps.TraverseM(step => Nodes(step, ctf)).As().Map(nodes =>
                new XElement(ProcessListNode, new XAttribute(Identifier, name), ctf ? new XAttribute("version", table.Steps.Exists(static step => step is ColorTransform.GamutCompression) ? "2.1" : "2") : new XAttribute("compCLFversion", "3"),
                    nodes.Flatten() switch { { IsEmpty: true } => Seq(Matrix(Matrix4x4.Identity)), var written => written })));

    private static LutFormat Correction(string key, Seq<string> ancestors) =>
        Xml(key,
            static document => Corrections(document).Map(static corrections => (ColorTransform)corrections[0].Correction),
            (table, name) => table.Steps is [ColorTransform.Cdl cdl] && (cdl.Style == CdlStyle.Fwd || cdl.Style == CdlStyle.FwdNoClamp)
                ? Some(ancestors.FoldBack(new XElement(s_asc + CorrectionNode, new XAttribute(Identifier, name), CorrectionNodes(s_asc, cdl)), static (inner, ancestor) => new XElement(s_asc + ancestor, inner)))
                : None);

    private static LutFormat Xml(string key, Func<XDocument, Fin<ColorTransform>> read, Func<ColorTransform, string, Option<XElement>> write) =>
        new(key, $".{key}", bytes => Loaded(bytes).Bind(read), (table, name, _) => Written(write(table, name), key, static (root, stream) => IO.liftAsync(async env => {
            XmlWriter writer = XmlWriter.Create(stream, new XmlWriterSettings { Encoding = new UTF8Encoding(encoderShouldEmitUTF8Identifier: false), Indent = true, NewLineChars = "\n", Async = true });
            await using (writer.ConfigureAwait(false))
                await root.SaveAsync(writer, env.Token).ConfigureAwait(false);
            return unit;
        })));

    private static Fin<XDocument> Loaded(ReadOnlyMemory<byte> bytes) =>
        Try.lift(() => XDocument.Load(bytes.AsStream(), LoadOptions.SetLineInfo)).Run()
            .MapFail(static error => error.Exception.Case is XmlException xml ? Fault.Of(ImagingReason.Malformed, (xml.LineNumber, xml.LinePosition), inner: error) : error);

    private static Fin<ColorTransform> ReadMatrix(XElement node) =>
        from read in (Depths(node), Values<float>(node)).Apply(static (scales, array) => (Scales: scales, Array: array)).As()
        from columns in (read.Array.Dimensions, read.Array.Values.Length) switch {
            ([3, 3] or [3, 3, 3], 9) => Fin.Succ(3),
            ([3, 4] or [3, 4, 3], 12) => 4,
            _ => Malformed(node),
        }
        select (ColorTransform)new ColorTransform.Affine(Matrix4x4.CreateScale(read.Scales.In) * Homogeneous(read.Array.Values, columns) * Matrix4x4.CreateScale(1f / read.Scales.Out));

    private static Fin<ColorTransform> ReadCurve(XElement node, bool inverted) {
        return
            from modes in (Enabled("rawHalfs"), Enabled(HalfDomain)).Apply(static (raw, half) => (Raw: raw, Half: half)).As()
            from scales in Depths(node)
            from array in modes.Raw ? Values<ushort>(node).Map(static array => (array.Dimensions, Values: Halves(array.Values))) : Values<float>(node)
            from width in (array.Dimensions is [var entries, 1 or 3] && array.Values.Length == entries * array.Dimensions[1] ? Some(array.Dimensions[1]) : None).ToFin(Malformed(node))
            from _ in Fault.Unless(Attribute(node, HueAdjust).ForAll(static held => held is HueRestore), ImagingReason.Unsupported, node.Name.LocalName, Line(node))
            from linear in Fault.Unless(Attribute(node, Interpolation).ForAll(static held => held is "linear"), ImagingReason.Unsupported, node.Name.LocalName, Line(node))
            from curve in Curve(Divided(width is 3 ? array.Values : Interleaved(array.Values, array.Values, array.Values), inverted ? scales.In : scales.Out), s_unitDomain, modes.Half, Attribute(node, HueAdjust).IsSome)
            from table in inverted ? curve.Inverse() : curve
            from indexed in inverted ? table : Indexed(node, scales.In, array.Values.Length / width, table)
            select indexed;

        Fin<bool> Enabled(string name) => Attribute(node, name).Match(
            Some: value => parseBool(value).Filter(identity).ToFin(Fault.Of(ImagingReason.Malformed, (name, value), Line(node))),
            None: static () => false);
    }

    private static Fin<ColorTransform> ReadLattice(XElement node) =>
        from read in (
                Depths(node),
                Values<float>(node),
                Attribute(node, Interpolation).Match<Fin<LutInterpolation>>(
                    Some: token => ClfInterpolation.TryGet(token, out ClfInterpolation? held) ? held.Interpolation : Malformed(node),
                    None: static () => ClfInterpolation.Trilinear.Interpolation))
            .Apply(static (scales, array, interpolation) => (Scales: scales, Array: array, Interpolation: interpolation))
            .As()
        from size in (read.Array.Dimensions is [var red, var green, var blue, 3] && red == green && green == blue && read.Array.Values.Length == 3 * Cubed(red) ? Some(red) : None).ToFin(Malformed(node))
        from cube in Lattice(size, Transposed(read.Array.Values, size, 1f / read.Scales.Out), s_unitDomain, read.Interpolation)
        from table in Indexed(node, read.Scales.In, size, cube)
        select table;

    private static Fin<ColorTransform> ReadRange(XElement node) =>
        from scales in Depths(node)
        from stated in (Bound(node, MinIn, MinOut, scales), Bound(node, MaxIn, MaxOut, scales)).Apply(static (minimum, maximum) => (Minimum: minimum, Maximum: maximum)).As()
        let style = Attribute(node, Style)
        let range = new ColorTransform.Range(stated.Minimum, stated.Maximum, !style.Exists(static held => held is NoClamp))
        from _ in Fault.Unless(style.ForAll(static held => held is Clamp or NoClamp) && Bounded(range), ImagingReason.Malformed, ClfNode.Range.Key, Line(node))
        select (ColorTransform)range;

    private static bool Bounded(ColorTransform.Range range) =>
        range.Minimum.Match(
            Some: low => range.Maximum.Match(Some: high => high.In > low.In && high.Out >= low.Out, None: () => range.Clamps && Close(low.In, low.Out)),
            None: () => range.Maximum.Match(Some: high => range.Clamps && Close(high.In, high.Out), None: static () => false));

    private static bool Close(float left, float right) => float.Abs(left - right) <= 1e-6f * float.Max(1f, float.Max(float.Abs(left), float.Abs(right)));

    private static Fin<ColorTransform> ReadLog(XElement node) =>
        from style in Attribute(node, Style).Bind(static token => ClfLogStyle.TryGet(token, out ClfLogStyle? style) ? Some(style) : None).ToFin(Malformed(node))
        from curve in style.Base.Match(Some: static logBase => new LogCurve(logBase, Vector3.One, Vector3.Zero, Vector3.One, Vector3.Zero), None: () => Logarithm(node, style.Camera))
        select (ColorTransform)new ColorTransform.Log(curve, style.Inverted);

    private static Fin<ColorTransform> ReadExponent(XElement node, string parameters, string exponent) =>
        from style in Attribute(node, Style).Bind(static token => ExponentStyle.TryGet(token, out ExponentStyle? style) ? Some(style) : None).ToFin(Malformed(node))
        let monCurve = style.MonCurve
        from channels in ChannelParameters(node, parameters)
        from _ in Fault.Unless(
            channels.ForAll(held => held.IsEmpty || (held.Find(exponent).Case, held.Find(OffsetValue).Case) switch {
                (float power, float offset) => monCurve && power is >= 1f and <= 10f && offset is >= 0f and <= 0.9f,
                (float power, null) => !monCurve && power > 0f,
                _ => false,
            }),
            ImagingReason.Range, parameters, Line(node))
        select (ColorTransform)new ColorTransform.Exponent(
            style,
            Across(channels, held => held.Find(exponent).Map(power => monCurve ? float.Max(power, 1f + 1e-6f) : power).IfNone(monCurve ? 1f + 1e-6f : 1f)),
            Across(channels, held => held.Find(OffsetValue).Map(offset => monCurve ? float.Max(offset, 1e-6f) : offset).IfNone(monCurve ? 1e-6f : 0f)));

    private static Fin<ColorTransform> ReadFixed(XElement node) =>
        from token in Attribute(node, Style).ToFin(Malformed(node))
        from style in (FixedFunctionStyle.TryGet(token, out FixedFunctionStyle? found) ? Some(found) : None).ToFin(Fault.Of(ImagingReason.Unsupported, token, Line(node)))
        from compression in Attribute(node, FixedParams).Bind(static text => Numbers<float>(text)).ToFin(Malformed(node)).Bind(Fin<GamutCompression> (values) =>
            values is [var limitCyan, var limitMagenta, var limitYellow, var thresholdCyan, var thresholdMagenta, var thresholdYellow, var power]
                ? GamutCompression.TryCreate(
                    new Vector3(thresholdCyan, thresholdMagenta, thresholdYellow), new Vector3(limitCyan, limitMagenta, limitYellow), power, out GamutCompression? held, out Fault<ImagingReason>? fault)
                    ? held
                    : fault
                : Malformed(node))
        select (ColorTransform)new ColorTransform.GamutCompression(compression, style.Inverted);

    private static Fin<ColorTransform> ReadCdl(XElement node) =>
        from read in (
                Attribute(node, Style).Match(
                    Some: static token => (CdlStyle.TryGet(token, out CdlStyle? style) ? Some(style) : None) | toSeq(CdlStyle.Items).Find(item => string.Equals(item.Clf2Name, token, StringComparison.OrdinalIgnoreCase)),
                    None: static () => Some(CdlStyle.Fwd)).ToFin(Malformed(node)),
                CorrectionValues(node))
            .Apply(static (style, values) => (Style: style, Values: values))
            .As()
        select (ColorTransform)new ColorTransform.Cdl(read.Style, read.Values.Slope, read.Values.Offset, read.Values.Power, read.Values.Saturation);

    private static Fin<(Vector3 Slope, Vector3 Offset, Vector3 Power, float Saturation)> CorrectionValues(XElement correction) =>
        from values in (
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

    private static Fin<T> Field<T>(XElement correction, string parent, string name, Func<string, Option<T>> parse, T absent) =>
        Child(correction, parent).Match(
            Some: held => Child(held, name).Match(Some: element => parse(element.Value).ToFin(Malformed(element)), None: () => Malformed(held)),
            None: () => absent);

    private static Fin<ColorTransform> Indexed(XElement node, float scale, int length, ColorTransform table) =>
        Child(node, "IndexMap").Match(
            Some: map =>
                from entries in Numbers<float>(map.Value.Replace('@', ' ')).Bind(static values => values is [var low, var lowAt, var high, var highAt] ? Some((Low: low, LowAt: lowAt, High: high, HighAt: highAt)) : None).ToFin(Malformed(map))
                select ColorTransform.Of([new ColorTransform.Range((entries.Low / scale, entries.LowAt / (length - 1)), (entries.High / scale, entries.HighAt / (length - 1))), table]),
            None: () => table);

    private static Fin<Option<(float In, float Out)>> Bound(XElement node, string input, string output, (float In, float Out) scales) =>
        (Child(node, input), Child(node, output)) switch {
            var (inside, outside) when inside.IsNone && outside.IsNone => Option<(float In, float Out)>.None,
            var (inside, outside) => (from value in inside.Bind(static element => Single<float>(element.Value)) from mapped in outside.Bind(static element => Single<float>(element.Value))
                                      select Some((value / scales.In, mapped / scales.Out))).ToFin(Malformed(node)),
        };

    private static Fin<LogCurve> Logarithm(XElement node, bool camera) =>
        ChannelParameters(node, LogParams).Bind(channels => !camera && channels.Exists(static held => s_cineon.Exists(held.ContainsKey)) ? Converted(node, channels) : Parametric(node, channels, camera));

    private static Fin<LogCurve> Converted(XElement node, Seq<HashMap<string, float>> channels) =>
        from stated in channels.Traverse(held => s_cineon.Traverse(key => held.Find(key).ToFin(Malformed(node))).As()
                .Bind(values => values is [var gamma, var white, var black, var highlight, var shadow] && gamma > 0.01f && white > black && highlight > shadow
                    ? Fin.Succ((Gamma: (double)gamma, White: white / 1023d, Black: black / 1023d, Highlight: (double)highlight, Shadow: (double)shadow))
                    : Fault.Of(ImagingReason.Range, LogParams, Line(node))))
            .As()
        let parameters = stated.Map(static held => (0.002d * 1023d / held.Gamma) switch {
            var factor => ((held.Highlight - held.Shadow) / (1d - double.Pow(10d, double.Min((held.Black - held.White) * factor, -0.0001d)))) switch {
                var gain => (LogSlope: 1d / factor, LogOffset: held.White, LinSlope: 1d / gain, LinOffset: (gain - (held.Highlight - held.Shadow) - held.Shadow) / gain),
            },
        })
        select new LogCurve(
            10f, Across(parameters, static held => (float)held.LogSlope), Across(parameters, static held => (float)held.LogOffset),
            Across(parameters, static held => (float)held.LinSlope), Across(parameters, static held => (float)held.LinOffset));

    private static Fin<LogCurve> Parametric(XElement node, Seq<HashMap<string, float>> channels, bool camera) =>
        from logBase in channels.Map(static held => held.Find(LogBase)).Somes().Distinct() switch {
            [] => Fin.Succ(2f),
            [> 0f and not 1f and var stated] => stated,
            _ => Malformed(node),
        }
        let curve = new LogCurve(logBase, Across(channels, static held => held.Find(LogSideSlope).IfNone(1f)), Across(channels, static held => held.Find(LogSideOffset).IfNone(0f)),
            Across(channels, static held => held.Find(LinSideSlope).IfNone(1f)), Across(channels, static held => held.Find(LinSideOffset).IfNone(0f)))
        from _ in Fault.Unless(
            !Vector3.AnyWhereAllBitsSet(Vector3.Equals(curve.LogSideSlope, Vector3.Zero) | Vector3.Equals(curve.LinSideSlope, Vector3.Zero)) && channels.ForAll(held => held.ContainsKey(LinSideBreak) == camera && (camera || !held.ContainsKey(LinearSlope))),
            ImagingReason.Malformed, LogParams, Line(node))
        select camera
            ? LogCurve.Of(curve.Base, curve.LogSideSlope, curve.LogSideOffset, curve.LinSideSlope, curve.LinSideOffset, Across(channels, static held => held.Find(LinSideBreak).IfNone(0f))) switch {
                var defaulted => defaulted with { Camera = defaulted.Camera.Map(joint => (joint.LinSideBreak, new Vector3([.. channels.Map((held, at) => held.Find(LinearSlope).IfNone(joint.LinearSlope[at]))]))) },
            }
            : curve;

    private static Fin<Seq<HashMap<string, float>>> ChannelParameters(XElement node, string name) =>
        Children(node, name)
            .Traverse(static element =>
                from channels in Attribute(element, Channel).Match(
                    Some: static letter => letter.Length is 1 && ChannelLetters.IndexOf(letter, StringComparison.OrdinalIgnoreCase) is var channel and >= 0 ? Some(Seq(channel)) : None,
                    None: static () => Some(Seq(0, 1, 2))).ToFin(Malformed(element))
                from values in toSeq(element.Attributes()).Filter(static attribute => attribute.Name.LocalName is not Channel)
                    .Traverse(attribute => Single<float>(attribute.Value).Map(value => (attribute.Name.LocalName, value)).ToFin(Malformed(element))).As()
                select (Channels: channels, Values: toHashMap(values)))
            .As()
            .Map(static entries => Seq(0, 1, 2).Map(channel => entries.Filter(entry => entry.Channels.Exists(held => held == channel)).Last.Map(static entry => entry.Values).IfNone(HashMap<string, float>())).Strict());

    private static Vector3 Across<T>(Seq<T> channels, Func<T, float> channel) => new([.. channels.Map(channel)]);

    private static Fin<(float In, float Out)> Depths(XElement node) =>
        (Depth(node, InBitDepth), Depth(node, OutBitDepth)).Apply(static (input, output) => (In: input, Out: output)).As();

    private static Fin<float> Depth(XElement node, string name) =>
        Attribute(node, name)
            .Bind(static token => toSeq(OutputDepth.Items).Filter(static depth => depth.Bits is not 14).Find(depth => string.Equals(Token(depth), token, StringComparison.Ordinal)))
            .ToFin(Malformed(node))
            .Map(static depth => depth.Levels.Match(Some: static levels => levels.MaxCode, None: 1f));

    private static Fin<(int[] Dimensions, T[] Values)> Values<T>(XElement node) where T : struct, INumberBase<T> =>
        (from array in Child(node, ArrayNode)
         from dimensions in Attribute(array, Dimensions).Bind(static text => Numbers<int>(text))
         from values in Numbers<T>(array.Value)
         select (dimensions, values)).ToFin(Malformed(node));

    private static string Token(OutputDepth depth) => string.Create(CultureInfo.InvariantCulture, $"{depth.Bits}{(depth.Levels.IsSome ? 'i' : 'f')}");

    private static float[] Divided(float[] values, float divisor) {
        TensorPrimitives.Divide(values, divisor, values);
        return values;
    }

    private static float[] Halves(ushort[] bits) {
        float[] values = GC.AllocateUninitializedArray<float>(bits.Length);
        TensorPrimitives.ConvertToSingle(MemoryMarshal.Cast<ushort, Half>(bits.AsSpan()), values);
        return values;
    }

    private static Option<Seq<XElement>> Nodes(ColorTransform step, bool ctf) =>
        step.Switch(
            ctf,
            cube: static (_, cube) => Some(Normalized(cube.Lattice.DomainMinimum, cube.Lattice.DomainMaximum).Add(Node(
                ClfNode.Lut3D.Key,
                new XAttribute(Interpolation, ClfInterpolation.Items.First(item => item.Interpolation == cube.Interpolation).Key),
                Grid([cube.Lattice.Size, cube.Lattice.Size, cube.Lattice.Size, 3], Transposed(cube.Lattice.Data, cube.Lattice.Size, 1f))))),
            channelCurve: static (ctf, curve) => (curve.Inversion.IsSome, ctf) switch {
                (false, _) when curve.HueAdjust && !Uniform(curve.Table.DomainMinimum, curve.Table.DomainMaximum) => None,
                (false, _) => Some((curve.Table.HalfDomain ? [] : Normalized(curve.Table.DomainMinimum, curve.Table.DomainMaximum)).Add(Curved(ClfNode.Lut1D.Key, curve))),
                (true, true) => Some(Seq(Curved(ClfNode.InverseLut1D.Key, curve)) + (curve.Table.HalfDomain ? [] : Restored(curve.Table.DomainMinimum, curve.Table.DomainMaximum))),
                _ => None,
            },
            affine: static (_, affine) => Some(Seq(Matrix(affine.Matrix))),
            range: static (_, range) => !Bounded(range) ? None : Some(Seq(Node(
                ClfNode.Range.Key,
                new XAttribute(Style, range.Clamps ? Clamp : NoClamp),
                range.Minimum.ToSeq().Bind(static bound => Seq(new XElement(MinIn, Invariant(bound.In)), new XElement(MinOut, Invariant(bound.Out)))),
                range.Maximum.ToSeq().Bind(static bound => Seq(new XElement(MaxIn, Invariant(bound.In)), new XElement(MaxOut, Invariant(bound.Out))))))),
            log: static (_, log) => Some(Seq(Node(
                ClfNode.Log.Key,
                new XAttribute(Style, ClfLogStyle.Items.First(style => style.Base.IsNone && style.Camera == log.Curve.Camera.IsSome && style.Inverted == log.Inverted).Key),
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
            transfer: static (_, _) => Option<Seq<XElement>>.None,
            gamutCompression: static (ctf, compression) => (ctf, compression.Compression) switch {
                (true, var held) when Interchanged(held) => Some(Seq(Node(
                    ClfNode.FixedFunction.Key,
                    new XAttribute(Style, FixedFunctionStyle.Items.First(style => style.Inverted == compression.Inverted).Key),
                    new XAttribute(FixedParams, string.Join(' ', Seq(held.Limit.X, held.Limit.Y, held.Limit.Z, held.Threshold.X, held.Threshold.Y, held.Threshold.Z, held.Power).Map(Invariant)))))),
                _ => None,
            },
            primary: static (_, _) => Option<Seq<XElement>>.None,
            tone: static (_, _) => Option<Seq<XElement>>.None,
            rgbCurve: static (_, _) => Option<Seq<XElement>>.None,
            hueCurve: static (_, _) => Option<Seq<XElement>>.None,
            hueRange: static (_, _) => Option<Seq<XElement>>.None,
            wheels: static (_, _) => Option<Seq<XElement>>.None,
            ramp: static (_, _) => Option<Seq<XElement>>.None,
            toneCurve: static (_, _) => Option<Seq<XElement>>.None,
            aces: static (_, _) => Option<Seq<XElement>>.None,
            eetf: static (_, _) => Option<Seq<XElement>>.None,
            negativeDesaturation: static (_, _) => Option<Seq<XElement>>.None,
            pbrNeutral: static (_, _) => Option<Seq<XElement>>.None,
            photoreceptor: static (_, _) => Option<Seq<XElement>>.None,
            film: static (_, _) => Option<Seq<XElement>>.None,
            sequence: static (ctf, sequence) => sequence.Steps.TraverseM(step => Nodes(step, ctf)).As().Map(static nodes => nodes.Flatten()));

    private static bool Interchanged(GamutCompression compression) =>
        Vector3.AllWhereAllBitsSet(
            Vector3.GreaterThanOrEqual(compression.Limit, new Vector3(LeastLimit)) & Vector3.LessThanOrEqual(compression.Limit, new Vector3((float)Half.MaxValue))
            & Vector3.LessThanOrEqual(compression.Threshold, new Vector3(MostThreshold)))
        && compression.Power >= 1f && compression.Power <= (float)Half.MaxValue;

    private static XElement[] CorrectionNodes(XNamespace space, ColorTransform.Cdl cdl) => [
        new(space + SopNode, new XElement(space + nameof(cdl.Slope), Spaced(cdl.Slope)), new XElement(space + nameof(cdl.Offset), Spaced(cdl.Offset)), new XElement(space + nameof(cdl.Power), Spaced(cdl.Power))),
        new(space + SatNode, new XElement(space + nameof(cdl.Saturation), Invariant(cdl.Saturation))),
    ];

    private static XElement Node(string name, params ReadOnlySpan<object?> content) =>
        new(name, new XAttribute(InBitDepth, s_float), new XAttribute(OutBitDepth, s_float), content.ToArray());

    private static XElement Curved(string name, ColorTransform.ChannelCurve curve) =>
        Node(
            name,
            curve.Table.HalfDomain ? new XAttribute(HalfDomain, XmlConvert.ToString(value: true)) : null,
            curve.HueAdjust ? new XAttribute(HueAdjust, HueRestore) : null,
            Grid([curve.Table.Length, 3], Interleaved(curve.Table.Channel(0), curve.Table.Channel(1), curve.Table.Channel(2))));

    private static XElement Matrix(Matrix4x4 matrix) =>
        (matrix.Translation == Vector3.Zero ? 3 : 4) switch {
            var columns => Node(ClfNode.Matrix.Key, Grid([3, columns], Cells(matrix, columns))),
        };

    private static Seq<XElement> Normalized(Vector3 minimum, Vector3 maximum) =>
        (minimum, maximum) == s_unitDomain ? [] : [Matrix(Matrix4x4.CreateScale(Vector3.One / (maximum - minimum)) with { Translation = -minimum / (maximum - minimum) })];

    private static Seq<XElement> Restored(Vector3 minimum, Vector3 maximum) =>
        (minimum, maximum) == s_unitDomain ? [] : [Matrix(Matrix4x4.CreateScale(maximum - minimum) with { Translation = minimum })];

    private static XElement Grid<T>(ReadOnlySpan<int> dimensions, ReadOnlySpan<T> values) where T : INumberBase<T> =>
        new(ArrayNode, new XAttribute(Dimensions, string.Join(' ', dimensions.ToArray())), Rows(new StringBuilder().Append('\n'), values, dimensions[^1]).ToString());

    private static Seq<XElement> Parameters(string element, Func<int, Seq<(string Name, float Value)>> channel) =>
        Seq(0, 1, 2).Map(channel).Strict() switch {
            var channels when channels.Distinct().Count is 1 => channels.Take(1).Map(held => new XElement(element, Attributes(held))),
            var channels => channels.Map((held, at) => new XElement(element, new XAttribute(Channel, ChannelLetters[at].ToString()), Attributes(held))),
        };

    private static Seq<XAttribute> Attributes(Seq<(string Name, float Value)> held) => held.Map(static attribute => new XAttribute(attribute.Name, Invariant(attribute.Value)));

    private static string Invariant(float value) => value.ToString(CultureInfo.InvariantCulture);

    private static Option<XElement> Child(XElement node, string name) => Children(node, name).Head;

    private static Seq<XElement> Children(XElement node, string name) => toSeq(node.Elements()).Filter(element => string.Equals(element.Name.LocalName, name, StringComparison.OrdinalIgnoreCase));

    private static Option<string> Attribute(XElement node, string name) => Optional(node.Attribute(name)?.Value);

    private static bool Flag(XElement node, string name) => Attribute(node, name).Bind(parseBool).IfNone(noneValue: false);

    private static int Line(XElement node) => ((IXmlLineInfo)node).LineNumber;

    private static Fault<ImagingReason> Malformed(XElement node) => Fault.Of(ImagingReason.Malformed, node.Name.LocalName, Line(node));
}
