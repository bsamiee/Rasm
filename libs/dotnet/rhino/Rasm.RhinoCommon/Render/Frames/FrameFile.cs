using System.Buffers.Binary;
using System.ComponentModel;
using System.Drawing;
using System.Globalization;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text;
using System.Xml.Linq;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Microsoft.VisualStudio.Threading;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.Storage.Files;
using Rhino.Render;
using Rhino.Render.PostEffects;

namespace Rasm.RhinoCommon.Render.Frames;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A render Rhino saved with its channels and effects, read a part at a time")]
public sealed class FrameFile(FilePath path, Size size, Seq<EffectEntry> effects) : IRenderedFrame, IDisposable {
    private readonly AsyncSemaphore _gate = new(1);
    private FileStream? Source { get; init; }
    private Option<FileStamp> Stamp { get; init; }
    public static FileExtension Extension { get; } = FileExtension.Create(".rimage");
    public FilePath Path { get; } = path;
    public Size Size { get; } = size;
    public Seq<EffectEntry> Effects { get; } = effects;

    private const string StartMark = "[RIMAGE-START]";
    private const string BodyMark = "[RIMAGE-BODY]";
    private const string PlaneMark = "[RIMAGE-CHAN]";

    private static readonly HashMap<string, PostEffectType> s_stages =
        HashMap(("early", PostEffectType.Early), ("tone-mapping", PostEffectType.ToneMapping), ("late", PostEffectType.Late));

    public HashMap<Guid, HashMap<string, string>> Parameters { get; private init; }

    private HashMap<Guid, (long At, int PixelBytes)> Planes { get; init; }

    // --- [CHANNELS]

    public Seq<RenderWindow.StandardChannels> Available
        => RenderChannel.Standards
            .Filter(channel => Located(channel).IsSucc)
            .Map(static channel => channel.Channel)
            .Strict();

    IO<Size> IRenderedFrame.Size => IO.pure(Size);

    IO<FrameChannels> IRenderedFrame.Channels => IO.lift(() => FrameChannels.Of(Available.Map(RenderWindow.ChannelId).Strict()));

    public IO<Memory2D<float>> Read(RenderWindow.StandardChannels channel, Option<Rectangle> region = default)
        => OnFile(file => IO.lift(() => {
            RenderChannel.Standard row = new(channel);
            return from area in RenderRegion.Within(Size, region)
                   from planes in Located(row)
                   from pixels in row.Wireframe
                       ? Plane(file, planes[0], area, 4, GC.AllocateUninitializedArray<float>(checked(4 * area.Width * area.Height)))
                       : Samples(file, planes, area)
                   select pixels;
        }));

    private Fin<Seq<(Guid Id, long At)>> Located(RenderChannel.Standard channel)
        => Fault.Unless(!channel.Components.IsEmpty, RhinoReason.Unsupported, channel).Bind(_ => channel.ComponentIds.Traverse(id =>
            Planes.Find(id).Filter(plane => plane.PixelBytes == channel.PixelBytes / channel.Components.Count).ToFin(Fault.Of(RhinoReason.Missing, id)).Map(plane => (Id: id, plane.At))).As());

    private Fin<Memory2D<float>> Samples(FileStream file, Seq<(Guid Id, long At)> planes, Rectangle region) {
        int count = checked(region.Width * region.Height);
        using MemoryOwner<float> samples = MemoryOwner<float>.Allocate(checked(planes.Count * count));
        return Calls.Each(planes, (plane, index) => Plane(file, plane, region, 1, samples.Memory.Slice(index * count, count)))
            .Bind(read => RenderChannel.Interleaved(region.Width, read));
    }

    private Fin<Memory2D<float>> Plane(FileStream file, (Guid Id, long At) plane, Rectangle region, int lanes, Memory<float> samples) {
        Span<byte> lead = stackalloc byte[PlaneMark.Length + Unsafe.SizeOf<Guid>()];
        file.Position = plane.At;
        file.ReadExactly(lead);
        long start = file.Position;
        (int rows, int run) = region.Width == Size.Width ? (1, samples.Length) : (region.Height, region.Width * lanes);
        return Fault.Unless(Ascii.Equals(lead[..PlaneMark.Length], PlaneMark) && new Guid(lead[PlaneMark.Length..]) == plane.Id, RhinoReason.Mismatched, plane)
            .Map(_ => {
                toSeq(Range(0, rows)).Iter(row => {
                    file.Position = checked(start + ((long)(region.Y + row) * Size.Width + region.X) * lanes * sizeof(float));
                    file.ReadExactly(MemoryMarshal.AsBytes(samples.Span.Slice(row * run, run)));
                });
                return samples.AsMemory2D(region.Height, region.Width * lanes);
            });
    }

    // --- [FILES]

    public static IO<FrameFile> Open(FilePath path)
        => Scopes.Transfer(() => new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 0, FileOptions.RandomAccess), file => IO.lift(() => {
            Fin<FileStamp> stamp = FileStamp.Of(file.SafeFileHandle, path);
            Span<byte> lead = stackalloc byte[StartMark.Length + 2 * sizeof(int)];
            file.ReadExactly(lead);
            int version = BinaryPrimitives.ReadInt32LittleEndian(lead[StartMark.Length..]);
            int length = BinaryPrimitives.ReadInt32LittleEndian(lead[^sizeof(int)..]);
            int trailer = sizeof(char) + BodyMark.Length;
            return Fault.Unless(Ascii.Equals(lead[..StartMark.Length], StartMark) && version is 2 && length >= 0 && length % sizeof(char) is 0
                    && length <= Math.Min(file.Length - file.Position, System.Array.MaxLength) - trailer, RhinoReason.Unqualified, (StartMark, version, length))
                .Bind(_ => {
                    using MemoryOwner<byte> header = MemoryOwner<byte>.Allocate(length + trailer);
                    file.ReadExactly(header.Span);
                    return Fault.Unless(Ascii.Equals(header.Span[^BodyMark.Length..], BodyMark), RhinoReason.Missing, BodyMark)
                        .Bind(Fin<FrameFile> (Unit _) => Decoded(path, XElement.Parse(Encoding.Unicode.GetString(header.Span[..length])), file, stamp));
                });
        })).MapFail(error => error.IsExceptional ? Fault.Of(RhinoReason.Unreadable, path, inner: error) : error);

    public IO<Unit> Write(FilePath path)
        => FilePublication.Write(path, target => OnFile(source => IO.liftAsync(scope => {
            source.Position = 0;
            return source.CopyToAsync(target, scope.Token).ToUnit();
        })), FileWriteMode.CreateNew);

    private IO<T> OnFile<T>(Func<FileStream, IO<T>> read)
        => (from entered in use(IO.liftAsync(scope => _gate.EnterAsync(scope.Token)))
            from file in Source is { } held ? IO.pure(held) : use(() => File.OpenRead(Path))
            from result in read(file)
            from current in IO.lift(() => Stamp.Traverse(held => FileStamp.Of(file.SafeFileHandle, Path).Bind(now => Fault.Unless(now == held, RhinoReason.Unreadable, Path))).As())
            select result).Bracket().MapFail(error => error.IsExceptional ? Fault.Of(RhinoReason.Unreadable, Path, inner: error) : error);

    public void Dispose() {
        _gate.Dispose();
        Source?.Dispose();
    }

    // --- [XML]

    private static Fin<FrameFile> Decoded(FilePath path, XElement xml, FileStream file, Fin<FileStamp> stamp)
        => from stated in stamp
           from size in (Value<int>(xml, "width"), Value<int>(xml, "height")).Apply(static (width, height) => new Size(width, height)).As()
           from sized in Fault.Unless(size is { Width: > 0, Height: > 0 } && (long)size.Width * size.Height <= System.Array.MaxLength / 4, RhinoReason.OutOfRange, size)
           from effects in Optional(xml.Element("post-effects-new")).Traverse(Stages).As().Map(static found => found.IfNone([]))
           let body = file.Position
           from planes in Calls.Each(
               toSeq(xml.Element("channels")?.Elements("channel")),
               (channel, index) => (Value<Guid>(channel, "uuid"), Value<long>(channel, "start"), Value<int>(channel, "pixel-size"))
                   .Apply(static (id, start, bytes) => (Id: id, Start: start, Bytes: bytes)).As()
                   .Bind(plane => Fault.Unless(plane.Start >= 0 && plane.Start <= long.MaxValue - body, RhinoReason.OutOfRange, plane, index)
                       .Map(_ => (plane.Id, (At: body + plane.Start, PixelBytes: plane.Bytes)))))
           select new FrameFile(path, size, effects.Map(static row => row.Effect)) {
               Source = file, Stamp = stated,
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
