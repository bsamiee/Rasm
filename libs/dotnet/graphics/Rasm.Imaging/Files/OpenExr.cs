using Rasm.Imaging.Pixels;
using Rasm.Traversals;
using TinyEXR;
using TinyEXR.IO;

namespace Rasm.Imaging.Files;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class ExrSource {
    private readonly ExrReader _reader;
    private readonly FileStream _file;
    private readonly Seq<(ExrPlane Plane, Seq<Channel> Channels, Option<ExrLayout> Layout)> _groups;

    private ExrSource(ExrReader reader, FileStream file) {
        (_reader, _file) = (reader, file);
        FileGeneration generation = FileGeneration.Of(file.SafeFileHandle);
        Parts = toSeq(Enumerable.Range(0, reader.NumParts)).Map(reader.GetHeader).Strict();
        _groups = Parts.Map((header, index) => (Header: header, Index: index)).Bind(part => Groups(part.Header, part.Index, generation)).Strict();
    }

    public Seq<Header> Parts { get; }
    public Seq<ExrPlane> Planes => _groups.Map(static group => group.Plane);
    public Seq<string> Layers => Planes.Bind(static plane => plane.PartName.ToSeq() + plane.Layer.ToSeq()).Distinct().Strict();
    public FileMetadata Metadata => ExrHeader.Metadata(Parts[0]);

    internal static IO<T> Open<T>(FileStream stream, Func<ExrSource, IO<T>> read)
        => IO.lift(() => new StreamDataSource(stream, leaveOpen: true)).Using(source =>
            IO.lift(() => ExrReader.OpenAsyncSource(source)).Using(reader =>
                from parsed in IO.liftVAsync(environment => reader.ParseHeaderAsync(environment.Token))
                from opened in IO.lift(Opened(parsed))
                from file in IO.lift(() => new ExrSource(reader, stream))
                from held in read(file)
                select held));

    public IO<Part> ReadPart(int part)
        => IO.liftVAsync(environment => _reader.ReadPartAsync(part, environment.Token)).Bind(result => IO.lift(Opened(result)));

    public IO<PixelFrame> Read(Option<string> name = default)
        => IO.lift(toSeq(_groups.Where(group => name.ForAll(layer => group.Plane.Name == Some(layer) || group.Plane.PartName == Some(layer)))
                .OrderBy(static group => group.Plane.Deep)
                .ThenBy(group => name.Exists(layer => group.Plane.Layer != Some(layer)))
                .ThenByDescending(static group => group.Layout.IsSome))
            .Head.ToFin(Fault.Of(ImagingReason.NoSamples, name))
            .Bind(group => Flat(group.Plane, group.Layout | group.Channels.Head.Map(ExrLayout.Scalar))))
            .Bind(Decoded);

    public IO<PixelFrame> Read(ExrPlane plane, Option<string> channel = default)
        => IO.lift(Resolve(plane).Bind(resolved => Flat(resolved.Plane, channel.Match(
            Some: name => resolved.Channels.Find(held => string.Equals(held.Name, name, StringComparison.Ordinal)).Map(ExrLayout.Scalar),
            None: () => resolved.Layout | resolved.Channels.Head.Map(ExrLayout.Scalar))))).Bind(Decoded);

    public IO<Seq<PixelFrame>> Read(Seq<(ExrPlane Plane, ExrChannels Layout)> selection)
        => IO.lift(selection.Traverse(request =>
            from resolved in Resolve(request.Plane)
            from layout in ExrLayout.Exact(request.Layout, resolved.Channels)
            from view in Flat(resolved.Plane, layout)
            select view).As()).Bind(Decoded);

    private IO<PixelFrame> Decoded((int Part, ExrLayout Layout) view)
        => Decoded([view]).Map(static frames => frames[0]);

    private IO<Seq<PixelFrame>> Decoded(Seq<(int Part, ExrLayout Layout)> views)
        => IO.liftVAsync<Seq<PixelFrame>>(async environment => {
            Seq<(int Order, PixelFrame Frame)>[] decoded = await views.AsEnumerable()
                .Select(static (view, order) => (view.Part, view.Layout, Order: order)).GroupBy(static view => view.Part)
                .ToAsyncEnumerable()
                .Select((IGrouping<int, (int Part, ExrLayout Layout, int Order)> group, CancellationToken _) => ExrPixels.Read(_reader, _file.SafeFileHandle, group.Key, Parts[group.Key],
                    toSeq(group.Select(static view => (view.Order, view.Layout)))).RunAsync(environment))
                .ToArrayAsync(environment.Token).ConfigureAwait(false);
            return toSeq(decoded.SelectMany(static group => group.AsEnumerable()).OrderBy(static view => view.Order).Select(static view => view.Frame)).Strict();
        });

    private static Fin<(int Part, ExrLayout Layout)> Flat(ExrPlane plane, Option<ExrLayout> layout)
        => plane.Deep ? Fault.Of(ImagingReason.Unsupported, plane.Name)
            : layout.ToFin(Fault.Of(ImagingReason.NoSamples, plane)).Map(held => (plane.Part, held));

    private Fin<(ExrPlane Plane, Seq<Channel> Channels, Option<ExrLayout> Layout)> Resolve(ExrPlane plane)
        => _groups.Find(group => group.Plane.Part == plane.Part && group.Plane.Layer == plane.Layer)
            .ToFin(Fault.Of(ImagingReason.NoSamples, plane))
            .Bind(group => Fault.Unless(group.Plane.PartName == plane.PartName && group.Plane.Channels == plane.Channels
                && plane.DisplayExtent.ForAll(extent => group.Plane.DisplayExtent == Some(extent))
                && plane.Generation.ForAll(generation => group.Plane.Generation == Some(generation) && group.Plane.Content == plane.Content),
                ImagingReason.Mismatch, plane).Map(_ => group));

    private static Seq<(ExrPlane Plane, Seq<Channel> Channels, Option<ExrLayout> Layout)> Groups(Header header, int part, FileGeneration generation)
        => toSeq(header.Channels.GroupBy(static channel => Prefix(channel.Name)).OrderBy(static group => group.Key.IsSome)).Map(group => {
            Seq<Channel> channels = toSeq(group).Strict();
            Option<ExrLayout> layout = ExrLayout.Of(channels);
            ExrPlane plane = new(part, Optional(header.Name).Filter(static name => name.Length > 0), group.Key,
                channels.Map(static channel => channel.Name).Strict(), header.IsDeep, ExrHeader.Content(header, layout.Bind(static held => held.Alpha))) {
                DisplayExtent = ExrHeader.Extent(header.DisplayWindow).ToOption(),
                Generation = Some((generation, header.DataWindow, header.DisplayWindow, header.Compression,
                    channels.Map(static channel => (channel.PixelType, channel.XSampling, channel.YSampling, channel.PerceptuallyLinear)).Strict())),
            };
            return (plane, channels, layout);
        });

    private static Option<string> Prefix(string name) => name.LastIndexOf('.') is > 0 and var dot ? Some(name[..dot]) : None;

    internal static Fin<Unit> Opened(ReaderResult result)
        => result.IsSuccess ? unit : Fault.Of(ImagingReason.Refused, result.Status, inner: Optional(result.Error).Map(Error.New));

    internal static Fin<T> Opened<T>(ReaderResult<T> result) where T : class
        => Opened(result.Operation).Bind(_ => Optional(result.Value).ToFin(Fault.Of(ImagingReason.Refused, result.Status)));
}
