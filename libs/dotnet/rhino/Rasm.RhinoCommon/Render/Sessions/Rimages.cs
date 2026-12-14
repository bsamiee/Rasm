using System.Buffers.Binary;
using System.Drawing;
using System.Globalization;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text;
using System.Xml.Linq;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.RhinoCommon.Render.Effects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Sessions;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Rimage(string FileName, Size Size, Seq<EffectEntry> Effects, HashMap<Guid, HashMap<string, string>> State) {

    // --- [EFFECTS]

    public Seq<Guid> Running => Effects.Filter(static effect => effect.Runs).Map(static effect => effect.Id);

    // --- [CHANNELS]

    private const string PlaneMark = "[RIMAGE-CHAN]";

    private HashMap<Guid, long> Planes { get; init; }

    public Seq<RenderWindow.StandardChannels> Available
        => Channels.Standard
            .Map(static row => row.Channel)
            .Filter(channel => Channels.Components(channel).ForAll(component => Planes.ContainsKey(RenderWindow.ChannelId(component))))
            .Strict();

    public IO<Memory2D<float>> Channel(RenderWindow.StandardChannels channel)
        => OnFile(FileName, file =>
            from planes in Products.Each(Channels.Components(channel).Map(RenderWindow.ChannelId), (id, _) => Planes.Find(id).ToFin(Fault.Of(RhinoReason.Missing, id)).Map(at => (Id: id, At: at)))
            from held in Fault.Unless(!planes.IsEmpty, RhinoReason.Unsupported, channel)
            from pixels in Samples(file, planes)
            select pixels);

    private Fin<Memory2D<float>> Samples(FileStream file, Seq<(Guid Id, long At)> planes) {
        using MemoryOwner<float> samples = MemoryOwner<float>.Allocate(checked(planes.Count * Size.Height * Size.Width));
        return Products.Each(planes, (plane, index) => Plane(file, plane, samples.Memory.Slice(index * Size.Height * Size.Width, Size.Height * Size.Width)))
            .Bind(PixelLanes.Interleaved);
    }

    private Fin<(Memory2D<float> Native, int Width)> Plane(FileStream file, (Guid Id, long At) plane, Memory<float> samples) {
        Span<byte> lead = stackalloc byte[PlaneMark.Length + Unsafe.SizeOf<Guid>()];
        file.Position = plane.At;
        file.ReadExactly(lead);
        return Fault.Unless(Ascii.Equals(lead[..PlaneMark.Length], PlaneMark) && new Guid(lead[PlaneMark.Length..]) == plane.Id, RhinoReason.Mismatched, plane).Map(_ => {
            file.ReadExactly(MemoryMarshal.AsBytes(samples.Span));
            return (samples.AsMemory2D(Size.Height, Size.Width), Size.Width);
        });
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
        Span<byte> lead = stackalloc byte[StartMark.Length + 2 * sizeof(int)];
        file.ReadExactly(lead);
        (int version, int length) = (BinaryPrimitives.ReadInt32LittleEndian(lead[StartMark.Length..]), BinaryPrimitives.ReadInt32LittleEndian(lead[^sizeof(int)..]));
        return Ascii.Equals(lead[..StartMark.Length], StartMark) && version == Version && length >= 0 && length % sizeof(char) is 0
                && length <= Math.Min(file.Length - file.Position, System.Array.MaxLength) - sizeof(char) - BodyMark.Length
            ? Body(file, length)
            : Fault.Of(RhinoReason.Unqualified, (StartMark, version, length));
    }

    private static Fin<(XElement Xml, long Body)> Body(FileStream file, int length) {
        using SpanOwner<byte> header = SpanOwner<byte>.Allocate(length + sizeof(char) + BodyMark.Length);
        file.ReadExactly(header.Span);
        return Ascii.Equals(header.Span[(length + sizeof(char))..], BodyMark)
            ? (XElement.Parse(new string(MemoryMarshal.Cast<byte, char>(header.Span[..length]))), file.Position)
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
        => (stage.Name == "tone-mapping"
            ? (Text(stage, "selection") | Text(effects, "tone-mapping-selection")).Traverse(Parsed<Guid>).As().Map(static chosen => Some(EffectList.ToneMapper(chosen)))
            : Option<Guid>.None).Bind(mapper => Products.Each(toSeq(stage.Elements("plug-in")).Filter(static entry => entry.Attribute("name") is not null), (entry, _) => Entry(mapper, entry)));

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
