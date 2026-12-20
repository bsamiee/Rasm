using System.Buffers.Binary;
using System.Drawing;
using System.Globalization;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text;
using System.Xml.Linq;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Microsoft.Win32.SafeHandles;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Settings;
using Rhino.Render;
using Rhino.Render.PostEffects;

namespace Rasm.RhinoCommon.Render.Frames;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record FrameFile(FilePath Path, Size Size, Seq<EffectEntry> Effects) : IRenderedFrame {

    // --- [CONSTANTS]

    private const string StartMark = "[RIMAGE-START]";
    private const string BodyMark = "[RIMAGE-BODY]";
    private const string PlaneMark = "[RIMAGE-CHAN]";

    private static readonly HashMap<string, PostEffectType> s_stages =
        HashMap(("early", PostEffectType.Early), ("tone-mapping", PostEffectType.ToneMapping), ("late", PostEffectType.Late));

    // --- [EFFECTS]

    public HashMap<Guid, HashMap<string, string>> Parameters { get; private init; }

    // --- [CHANNELS]

    private HashMap<Guid, long> Planes { get; init; }

    public Seq<RenderWindow.StandardChannels> Available
        => RenderChannel.Standards
            .Filter(channel => !channel.Wireframe && channel.Components.ForAll(component => Planes.ContainsKey(RenderWindow.ChannelId(component))))
            .Map(static channel => channel.Channel)
            .Strict();

    IO<Size> IRenderedFrame.Size => IO.pure(Size);

    IO<FrameChannels> IRenderedFrame.Channels
        => IO.lift(() => Available.Map(RenderWindow.ChannelId).Strict()).Map(static channels => new FrameChannels(channels, toHashSet(channels), None));

    IO<Memory2D<float>> IRenderedFrame.Read(RenderWindow.StandardChannels channel, Option<Rectangle> region)
        => Read(channel, region.IfNone(() => new Rectangle(System.Drawing.Point.Empty, Size)));

    public IO<Unit> Write(FrameSave save, FilePath path)
        => save switch {
            FrameSave.Frame => FilePublication.Write(path, target => use(() => File.OpenRead(Path))
                .Bind(source => IO.liftAsync(scope => source.CopyToAsync(target, scope.Token).ToUnit())).Bracket(), FileWriteMode.CreateNew),
            FrameSave.Encoded encoded => encoded.Written(this, path),
            FrameSave.Image => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (save, path))),
        };

    public IO<Memory2D<float>> Read(RenderWindow.StandardChannels channel) => Read(channel, new Rectangle(System.Drawing.Point.Empty, Size));

    public IO<Memory2D<float>> Read(RenderWindow.StandardChannels channel, Rectangle region)
        => OnFile(Path, file =>
            from inside in Fault.Unless(RenderRegion.Fits(region, Size), RhinoReason.OutOfRange, (region, Size))
            let row = new RenderChannel.Standard(channel)
            from supported in Fault.Unless(!row.Wireframe && !row.Components.IsEmpty, RhinoReason.Unsupported, channel)
            from planes in Calls.Each(row.Components.Map(RenderWindow.ChannelId), (id, _) =>
                Planes.Find(id).ToFin(Fault.Of(RhinoReason.Missing, id)).Map(at => (Id: id, At: at)))
            from pixels in Samples(file, planes, region)
            select pixels);

    private Fin<Memory2D<float>> Samples(SafeFileHandle file, Seq<(Guid Id, long At)> planes, Rectangle region) {
        int count = checked(region.Width * region.Height);
        using MemoryOwner<float> samples = MemoryOwner<float>.Allocate(checked(planes.Count * count));
        return Calls.Each(planes, (plane, index) => Plane(file, plane, region, samples.Memory.Slice(index * count, count)))
            .Bind(read => RenderChannel.Interleaved(region.Width, read));
    }

    private Fin<Memory2D<float>> Plane(SafeFileHandle file, (Guid Id, long At) plane, Rectangle region, Memory<float> samples) {
        byte[] lead = new byte[PlaneMark.Length + Unsafe.SizeOf<Guid>()];
        return from read in Filled(file, lead, plane.At)
               from marked in Fault.Unless(Ascii.Equals(lead.AsSpan(0, PlaneMark.Length), PlaneMark) && new Guid(lead.AsSpan(PlaneMark.Length)) == plane.Id,
                   RhinoReason.Mismatched, plane)
               from copied in Copy(file, checked(plane.At + lead.Length), region, samples)
               select copied;
    }

    private Fin<Memory2D<float>> Copy(SafeFileHandle file, long start, Rectangle region, Memory<float> samples) {
        (int rows, int run) = region.Width == Size.Width ? (1, samples.Length) : (region.Height, region.Width);
        return Calls.Each(toSeq(Enumerable.Range(0, rows)), (row, _) => Filled(file, MemoryMarshal.AsBytes(samples.Span.Slice(row * run, run)),
                checked(start + ((long)(region.Y + row) * Size.Width + region.X) * sizeof(float))))
            .Map(_ => samples.AsMemory2D(region.Height, region.Width));
    }

    private static Fin<Unit> Filled(SafeFileHandle file, Span<byte> buffer, long offset)
        => buffer.IsEmpty ? unit : RandomAccess.Read(file, buffer, offset) switch {
            0 => Fault.Of(RhinoReason.Unreadable, offset),
            var read => Filled(file, buffer[read..], offset + read),
        };

    // --- [FILES]

    public static IO<FrameFile> Open(FilePath path) => OnFile(path, file => Header(file).Bind(header => Decoded(path, header.Xml, header.Body)));

    private static IO<T> OnFile<T>(FilePath path, Func<SafeFileHandle, Fin<T>> read)
        => use(() => File.OpenHandle(path, options: FileOptions.RandomAccess))
            .Bind(file => IO.lift(() => read(file)))
            .MapFail(error => error.IsExceptional ? Fault.Of(RhinoReason.Unreadable, path, inner: error) : error)
            .Bracket();

    private static Fin<(XElement Xml, long Body)> Header(SafeFileHandle file) {
        byte[] lead = new byte[StartMark.Length + 2 * sizeof(int)];
        return from read in Filled(file, lead, 0L)
               let version = BinaryPrimitives.ReadInt32LittleEndian(lead.AsSpan(StartMark.Length))
               let length = BinaryPrimitives.ReadInt32LittleEndian(lead.AsSpan(lead.Length - sizeof(int)))
               from valid in Fault.Unless(Ascii.Equals(lead.AsSpan(0, StartMark.Length), StartMark) && version is 2 && length >= 0 && length % sizeof(char) is 0
                       && length <= Math.Min(RandomAccess.GetLength(file) - lead.Length, System.Array.MaxLength) - sizeof(char) - BodyMark.Length,
                   RhinoReason.Unqualified, (StartMark, version, length))
               from body in Body(file, lead.Length, length)
               select body;
    }

    private static Fin<(XElement Xml, long Body)> Body(SafeFileHandle file, long start, int length) {
        using MemoryOwner<byte> header = MemoryOwner<byte>.Allocate(length + sizeof(char) + BodyMark.Length);
        return from read in Filled(file, header.Span, start)
               from marked in Fault.Unless(Ascii.Equals(header.Span[(length + sizeof(char))..], BodyMark), RhinoReason.Missing, BodyMark)
               select (XElement.Parse(Encoding.Unicode.GetString(header.Span[..length])), start + header.Length);
    }

    // --- [XML]

    private static Fin<FrameFile> Decoded(FilePath path, XElement xml, long body)
        => from size in (Value<int>(xml, "width"), Value<int>(xml, "height")).Apply(static (width, height) => new Size(width, height)).As()
           from sized in Fault.Unless(size is { Width: > 0, Height: > 0 } && (long)size.Width * size.Height <= System.Array.MaxLength / 4, RhinoReason.OutOfRange, size)
           from effects in Optional(xml.Element("post-effects-new")).Traverse(Stages).As().Map(static found => found.IfNone([]))
           from planes in Calls.Each(
               toSeq(xml.Element("channels")?.Elements("channel")),
               (channel, index) => (Value<Guid>(channel, "uuid"), Value<long>(channel, "start"))
                   .Apply(static (id, start) => (Id: id, Start: start)).As()
                   .Bind(plane => Fault.Unless(plane.Start >= 0 && plane.Start <= long.MaxValue - body, RhinoReason.OutOfRange, plane, index)
                       .Map(_ => (plane.Id, At: body + plane.Start))))
           select new FrameFile(path, size, effects.Map(static row => row.Effect)) {
               Parameters = toHashMap(effects.Map(static row => (row.Effect.Id, row.Fields))),
               Planes = toHashMap(planes),
           };

    private static Fin<Seq<(EffectEntry Effect, HashMap<string, string> Fields)>> Stages(XElement listed)
        => toSeq(listed.Elements()).Choose(stage => s_stages.Find(stage.Name.LocalName).Map(type => (Stage: stage, Type: type)))
            .Traverse(row => Stage(listed, row.Stage, row.Type)).As().Map(static rows => rows.Flatten());

    private static Fin<Seq<(EffectEntry Effect, HashMap<string, string> Fields)>> Stage(XElement effects, XElement stage, PostEffectType type)
        => (type is PostEffectType.ToneMapping
                ? (Text(stage, "selection") | Text(effects, "tone-mapping-selection")).Traverse(Parsed<Guid>).As().Map(static chosen => Some(EffectList.ToneMapper(chosen)))
                : Option<Guid>.None)
            .Bind(mapper => Calls.Each(
                toSeq(stage.Elements("plug-in")).Choose(static entry => Text(entry, "name").Map(name => (Entry: entry, Name: name))).Strict(),
                (row, _) => Entry(type, mapper, row.Entry, row.Name)));

    private static Fin<(EffectEntry Effect, HashMap<string, string> Fields)> Entry(PostEffectType type, Option<Guid> mapper, XElement entry, string name)
        => from id in Value<Guid>(entry, "id")
           from flags in (Flag(entry, "on"), Flag(entry, "shown")).Apply(static (enabled, shown) => (On: enabled, Shown: shown)).As()
           select (new EffectEntry(id, name, type, flags.On, flags.Shown, mapper.Exists(chosen => chosen == id)),
               toHashMap(toSeq(entry.Element("state")?.Elements()).Map(static field => (field.Name.LocalName, field.Value))));

    private static Fin<bool> Flag(XElement parent, XName part) => Text(parent, part).Traverse(Parsed<bool>).As().Map(static found => found.IfNone(noneValue: false));

    private static Fin<T> Value<T>(XElement parent, XName part) where T : IParsable<T> => Text(parent, part).ToFin(Fault.Of(RhinoReason.Missing, part)).Bind(Parsed<T>);

    private static Option<string> Text(XElement parent, XName part) => Optional((string?)parent.Attribute(part) ?? (string?)parent.Element(part));

    private static Fin<T> Parsed<T>(string text) where T : IParsable<T> => T.TryParse(text, CultureInfo.InvariantCulture, out T? value) ? value : Fault.Of(RhinoReason.Unqualified, text);
}
