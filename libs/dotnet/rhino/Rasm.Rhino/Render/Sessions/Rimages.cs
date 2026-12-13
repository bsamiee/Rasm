using System.Buffers.Binary;
using System.Drawing;
using System.Globalization;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text;
using System.Xml.Linq;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Rhino.Render.Effects;
using Rhino.Render;

namespace Rasm.Rhino.Render.Sessions;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Rimage(string FileName, Size Size, Seq<EffectEntry> Effects, HashMap<Guid, HashMap<string, string>> State) {

    // --- [EFFECTS]

    public Seq<Guid> Running => Effects.Filter(static effect => effect.Runs).Map(static effect => effect.Id);

    // --- [CHANNELS]

    private const string PlaneMark = "[RIMAGE-CHAN]";

    private HashMap<Guid, long> Planes { get; init; }

    public Seq<RenderWindow.StandardChannels> Available
        => toSeq(Enum.GetValues<RenderWindow.StandardChannels>())
            .Filter(channel => Channels.Components(channel) is { IsEmpty: false } components && components.ForAll(component => Planes.ContainsKey(RenderWindow.ChannelId(component))))
            .Strict();

    public IO<Memory2D<float>> Channel(RenderWindow.StandardChannels channel)
        => OnFile(FileName, file =>
            from planes in Channels.Components(channel).Map(RenderWindow.ChannelId).Traverse(id => Planes.Find(id).Map(at => (Id: id, At: at)).ToFin(Fault.Of(RhinoReason.Missing, id))).As()
            from pixels in planes.IsEmpty ? Fault.Of(RhinoReason.Unsupported, channel) : Pixels(file, planes)
            select pixels);

    private Fin<Memory2D<float>> Pixels(FileStream file, Seq<(Guid Id, long At)> planes) {
        int count = Size.Width * Size.Height;
        float[] rgba = GC.AllocateUninitializedArray<float>(4 * count);
        Span2D<float> pixels = new(rgba, count, 4);
        using SpanOwner<float> plane = SpanOwner<float>.Allocate(count);
        Span<byte> lead = stackalloc byte[PlaneMark.Length + Unsafe.SizeOf<Guid>()];
        for (int channel = 0; channel < planes.Count; channel++) {
            file.Position = planes[channel].At;
            file.ReadExactly(lead);
            if (!Ascii.Equals(lead[..PlaneMark.Length], PlaneMark) || new Guid(lead[PlaneMark.Length..]) != planes[channel].Id)
                return Fault.Of(RhinoReason.Mismatched, planes[channel]);
            file.ReadExactly(MemoryMarshal.AsBytes(plane.Span));
            if (!BitConverter.IsLittleEndian)
                BinaryPrimitives.ReverseEndianness(MemoryMarshal.Cast<float, int>(plane.Span), MemoryMarshal.Cast<float, int>(plane.Span));
            plane.Span.AsSpan2D(count, 1).CopyTo(pixels[.., channel..(channel + 1)]);
        }

        Channels.Widen(pixels, planes.Count);
        return new Memory2D<float>(rgba, Size.Height, 4 * Size.Width);
    }

    // --- [FILES]

    private const int Version = 2;
    private const string StartMark = "[RIMAGE-START]";
    private const string BodyMark = "[RIMAGE-BODY]";

    public static IO<Rimage> Open(string fileName)
        => OnFile(fileName, file => Header(file).Bind(header => Decoded(fileName, header.Xml, header.Body)));

    private static IO<T> OnFile<T>(string fileName, Func<FileStream, Fin<T>> read)
        => use(() => new FileStream(fileName, new FileStreamOptions { Mode = FileMode.Open, Access = FileAccess.Read, Share = FileShare.Read, Options = FileOptions.RandomAccess }))
            .Bind(file => IO.lift(() => read(file)).MapFail(error => Fault.Of(RhinoReason.Unreadable, fileName, inner: error)))
            .Bracket();

    private static Fin<(XElement Xml, long Body)> Header(FileStream file) {
        Span<byte> lead = stackalloc byte[StartMark.Length + (2 * sizeof(int))];
        file.ReadExactly(lead);
        (int version, int length) = (BinaryPrimitives.ReadInt32LittleEndian(lead[StartMark.Length..]), BinaryPrimitives.ReadInt32LittleEndian(lead[^sizeof(int)..]));
        if (!Ascii.Equals(lead[..StartMark.Length], StartMark) || version != Version || length < 0 || length % sizeof(char) is not 0
            || length > Math.Min(file.Length - file.Position, System.Array.MaxLength) - sizeof(char) - BodyMark.Length)
            return Fault.Of(RhinoReason.Unqualified, (StartMark, version, length));
        byte[] header = new byte[length + sizeof(char) + BodyMark.Length];
        file.ReadExactly(header);
        return Ascii.Equals(header.AsSpan(length + sizeof(char)), BodyMark)
            ? (XElement.Parse(Encoding.Unicode.GetString(header, 0, length)), file.Position)
            : Fault.Of(RhinoReason.Missing, BodyMark);
    }

    // --- [XML]

    private static Fin<Rimage> Decoded(string fileName, XElement xml, long body)
        => from size in (Value<int>(xml, "width"), Value<int>(xml, "height")).Apply(static (width, height) => new Size(width, height)).As()
        from sized in Fault.Unless(size is { Width: > 0, Height: > 0 } && (long)size.Width * size.Height <= System.Array.MaxLength / 4, RhinoReason.OutOfRange, size)
        from listed in Conversions.Required(xml.Element("post-effects-new"), subject: "post-effects-new")
        from effects in Products.Each(toSeq(listed.Elements()), (stage, _) => Stage(listed, stage)).Map(static stages => stages.Flatten())
        from planes in Products.Each(
            toSeq(xml.Element("channels")?.Elements("channel")),
            (channel, _) => (Value<Guid>(channel, "uuid"), Value<long>(channel, "start")).Apply((id, start) => (Id: id, At: body + start)).As())
        select new Rimage(fileName, size, effects.Map(static row => row.Effect), toHashMap(effects.Map(static row => (row.Effect.Id, row.Fields)))) { Planes = toHashMap(planes) };

    private static Fin<Seq<(EffectEntry Effect, HashMap<string, string> Fields)>> Stage(XElement effects, XElement stage)
        => from mapper in stage.Name == "tone-mapping"
            ? (Text(stage, "selection") | Text(effects, "tone-mapping-selection")).Traverse(Parsed<Guid>).As().Map(static chosen => Some(EffectList.ToneMapper(chosen)))
            : Option<Guid>.None
        from entries in Products.Each(toSeq(stage.Elements("plug-in")).Filter(static entry => entry.Attribute("name") is not null), (entry, _) => Entry(mapper, entry))
        select entries;

    private static Fin<(EffectEntry Effect, HashMap<string, string> Fields)> Entry(Option<Guid> mapper, XElement entry)
        => from id in Value<Guid>(entry, "id")
        from effect in mapper.Match(
            Some: Fin<EffectEntry> (chosen) => new EffectEntry.Selectable(id, chosen == id),
            None: () => (Text(entry, "on").Traverse(Parsed<bool>).As(), Text(entry, "shown").Traverse(Parsed<bool>).As())
                .Apply((enabled, shown) => (EffectEntry)new EffectEntry.Listed(id, enabled.IfNone(noneValue: false), shown.IfNone(noneValue: false))).As())
        select (effect, toHashMap(toSeq(entry.Element("state")?.Elements()).Map(static field => (field.Name.LocalName, field.Value))));

    private static Fin<T> Value<T>(XElement parent, XName part) where T : IParsable<T>
        => Text(parent, part).ToFin(Fault.Of(RhinoReason.Missing, part)).Bind(Parsed<T>);

    private static Option<string> Text(XElement parent, XName part) => Optional((string?)parent.Attribute(part) ?? (string?)parent.Element(part));

    private static Fin<T> Parsed<T>(string text) where T : IParsable<T>
        => T.TryParse(text, CultureInfo.InvariantCulture, out T? value) ? value : Fault.Of(RhinoReason.Unqualified, text);
}
