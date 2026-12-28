using System.Collections.Generic;
using System.ComponentModel;
using System.Drawing;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.CompilerServices;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Depth;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Painting;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Print;
using Rasm.Imaging.Reconstruction;
using Rasm.Imaging.Video;
using Rasm.Metal.Commands;
using Rasm.Metal.Passes;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Reconstruction;
using Rasm.Metal.Textures;
using Rasm.Storage.Digests;
using TinyEXR;

namespace Rasm.Metal.Pictures;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum TargetKind { Written, Drawn }

internal closed record Work {
    internal TargetKind Target => this is FusedChain or Layers ? TargetKind.Drawn : TargetKind.Written;

    public sealed record Supplied(Option<PlaneRole> Role = default) : Work;
    public sealed record Data(ImageSource Source) : Work;
    public sealed record Cached(IMTLTexture Texture) : Work;
    public sealed record FusedChain(Picture Source, Seq<KernelRecord> Steps, Option<(PixelExtent Extent, Point Origin)> Window = default) : Work;
    public sealed record Layers(Picture Backdrop, Seq<LaidPicture<Picture>> Laid) : Work;
    public sealed record Kernel(KernelRecord Record, Seq<KernelSource> Reads, Option<PixelExtent> Extent = default) : Work;
    public sealed record Run(KernelRun Stated, KernelRecord Record) : Work;
    public sealed record Planned(KernelRun Stated, KernelPlan Plan) : Work;
    public sealed record Output(UInt128 Run, int Index, bool Textured) : Work;

    public sealed record Render(
        Func<PictureDigest, Fin<(XxHash128 Digest, Seq<UInt128> Edges)>> Digest,
        Func<CommandScope, Node, IO<Made>> Encode,
        bool Stable = true, bool CacheOutput = true, bool Retain = false) : Work;

    internal static Work Draw<T>(
        T state, PixelExtent extent, Func<CommandScope, T, MPSImage, IO<Unit>> encode, int channels = 4, bool stable = true)
        => new Render(hash => hash.Appended((new XxHash128(), []), (state, extent, channels)),
            (scope, node) => scope.Produced(node, extent, destination => encode(scope, state, destination), channels).Map(static image => new Made(image)), stable, CacheOutput: stable);

    internal static Work Transform<T>(
        Picture input, T state, Func<CommandScope, T, MPSImage, MPSImage, IO<Unit>> encode,
        Func<T, PixelExtent, Fin<PixelExtent>>? size = null, bool stable = true, bool cacheOutput = true, bool retain = false)
        => new Render(hash => hash.Appended((new XxHash128(), []), (input, state)),
            (scope, node) => scope.Transform(node, input, extent => size is null ? extent : size(state, extent),
                (source, destination) => encode(scope, state, source, destination)).Map(static image => new Made(image)),
            stable, cacheOutput, retain);
}

internal sealed record Node(
    UInt128 Digest, Work Work, Seq<UInt128> Inputs, int Readers, Option<Seq<UInt128>> Bound, Option<TextureKey> Key,
    Seq<TextureKey> Ancestors = default, HashMap<UInt128, UInt128> Stamps = default) {
    internal bool Constant => Bound.Exists(static bound => bound.IsEmpty);
}

internal readonly union GraphItem(KernelResource, KernelRun) {
    internal object Identity => this switch { KernelResource resource => resource, KernelRun run => run };
}

internal sealed class PictureGraph {
    private readonly Func<ImageSource, Fin<UInt128>> _content;
    private readonly Func<PixelKernel, Fin<bool>> _stitched;
    private readonly GpuSupport _support;
    private readonly Option<FramePixels> _supplied;
    private LanguageExt.HashSet<UInt128> _outputs;

    private readonly Dictionary<object, UInt128> _digests = [with(ReferenceEqualityComparer.Instance)];
    private readonly OrderedDictionary<UInt128, Node> _lowered = [];
    private ImmutableHashSet<UInt128> _retained = [];
    private Seq<(ImageSource Source, UInt128 Digest)> _sources;

    [Description("Pictures of streams that need earlier ones, which can be drawn again. Each comes after those it reads")]
    internal Seq<(Picture.Generated Picture, StreamFrame Frame, UInt128 Digest)> Replays { get; private set; }

    [Description("Pictures drawn in commands of their own, which the commands of a host take only where they are kept already")]
    internal ImmutableHashSet<UInt128> Apart { get; private set; } = [];

    private PictureGraph(Func<ImageSource, Fin<UInt128>> content, Func<PixelKernel, Fin<bool>> stitched, GpuSupport support, Option<FramePixels> supplied)
        => (_content, _stitched, _support, _supplied) = (content, stitched, support, supplied);

    // --- [DIGESTS]

    internal static Fin<PictureGraph> Lowered(
        GraphItem root, Seq<KernelResource> readings, Func<ImageSource, Fin<UInt128>> content, Func<PixelKernel, Fin<bool>> stitched, GpuSupport support,
        Option<FramePixels> supplied = default) {
        PictureGraph graph = new(content, stitched, support, supplied);
        return root.Cons(readings.Map(static reading => new GraphItem(reading))).Traverse(graph.Walked).As().Map(outputs => {
            graph._outputs = toHashSet(outputs);
            return graph;
        });
    }

    [Description("Whether every file and held texture still has the content this graph was lowered from")]
    internal bool Current(Func<ImageSource, Fin<UInt128>> content) => _sources.ForAll(read => content(read.Source).Exists(digest => digest == read.Digest));

    private Fin<UInt128> Content(ImageSource source)
        => _content(source).Map(digest => {
            _sources = _sources.Add((source, digest));
            return digest;
        });

    private UInt128 Retain(UInt128 digest) {
        _retained = _retained.Add(digest);
        return digest;
    }

    private UInt128 Separate(UInt128 digest) {
        Apart = Apart.Add(digest);
        return digest;
    }

    private UInt128 Replayed(Picture.Generated picture, StreamFrame frame, UInt128 digest) {
        Replays = Replays.Add((picture, frame, digest));
        return Separate(digest);
    }

    [Description("Key of an item this graph was lowered from. Asking changes nothing, so several frames can read one graph at once")]
    internal Fin<UInt128> Digest(GraphItem item) => _digests.TryGetValue(item.Identity, out UInt128 known) ? known : Fault.Of(MetalReason.Missing, item.Identity.GetType());

    private Fin<UInt128> Walked(GraphItem root) {
        return _digests.TryGetValue(root.Identity, out UInt128 known)
            ? known
            : Monad.recur<Fin, Walk, UInt128>(
                new([(root, false)], ImmutableHashSet.Create<object>(ReferenceEqualityComparer.Instance)), Advance).As();

        Fin<Next<Walk, UInt128>> Advance(Walk walk)
            => walk.Stack switch {
                [] => Next.Done<Walk, UInt128>(_digests[root.Identity]),
                [(var item, var expanded), ..] when _digests.ContainsKey(item.Identity) || (!expanded && walk.Seen.Contains(item.Identity))
                    => Next.Loop<Walk, UInt128>(walk with { Stack = walk.Stack.Tail }),
                [(var item, true), ..] => Lowering(item).Map(digest => {
                    _digests[item.Identity] = digest;
                    return Next.Loop<Walk, UInt128>(walk with { Stack = walk.Stack.Tail });
                }),
                [(var item, false), ..] => (item is Picture pass ? _support.Accepts(pass) : unit).Map(_ => Next.Loop<Walk, UInt128>(walk with {
                    Stack = Inputs(item).Map(static input => (Item: input, Expanded: false)) + (Item: item, Expanded: true).Cons(walk.Stack.Tail),
                    Seen = walk.Seen.Add(item.Identity),
                })),
            };
    }

    private sealed record Walk(Seq<(GraphItem Item, bool Expanded)> Stack, ImmutableHashSet<object> Seen);

    private static Seq<GraphItem> Inputs(GraphItem item)
        => item switch {
            KernelRun run => (Read(run) + run.Outputs.Bind(static output => output switch {
                KernelOutput.Updated updated => Seq(updated.Prior),
                KernelOutput.Picture picture => picture.Like.Map(static like => (KernelResource)like).ToSeq(),
                KernelOutput.Volume or KernelOutput.Rows => [],
            })).Filter(static read => read is Picture or KernelRows.Written or KernelVolume.Written).Map(static read => new GraphItem(read)),
            Picture.Kernel kernel => [kernel.Run],
            Picture.Generated { Field: VectorView } => [],
            Picture.Pattern pattern => pattern.Field.Pictures.Map(static read => new GraphItem(read)),
            KernelRows.Written rows => [rows.Run],
            KernelVolume.Written volume => [volume.Run],
            Picture pass => PictureDigest.Inputs(pass).Map(static read => new GraphItem(read)),
            KernelResource => [],
        };

    private static Seq<KernelResource> Read(KernelRun run)
        => run.Reads + run.Reads.Bind(static read => Rowed(read)) + (run.Work is PixelKernel { Record: var record } ? Handled(record) : []);

    private static Seq<KernelResource> Handled(BoundRecord<KernelResource> record) => record.Handles.Map(static handle => handle.Source);

    private static Seq<KernelResource> Rowed(KernelResource read) => read is KernelRows.Stated rows ? Handled(rows.Record) : [];

    private Fin<UInt128> Lower(GraphItem item, Work work)
        => HashWork(item, work).Map(hashed => {
            UInt128 key = hashed.Digest.GetCurrentHashAsUInt128();
            Seq<UInt128> inputs = hashed.Edges.Distinct().Strict();
            Option<Seq<UInt128>> bound = work switch {
                Work.Supplied => Some(Seq(key)),
                Work.Render { Stable: false } or Work.Data { Source: ImageSource.Held { Resource.Version.IsNone: true } } => None,
                Work.Run { Stated: var run } when Held(run).Exists(static held => held.Version.IsNone) || run.Outputs.Exists(static output => output is KernelOutput.Updated { Prior: var prior } && Held(prior).IsSome) => None,
                Work.Planned { Stated: var run, Plan.Version: var version } when version.IsNone || Held(run).Exists(static held => held.Version.IsNone) => None,
                Work.Data or Work.Cached or Work.FusedChain or Work.Layers or Work.Kernel or Work.Run or Work.Planned or Work.Output or Work.Render =>
                    inputs.Traverse(input => _lowered[input].Bound).As().Map(static dependencies => dependencies.Flatten().Distinct().Strict()),
            };
            _lowered.TryAdd(key, new Node(key, work, inputs, Readers: 0, bound, Key: None));
            return work is Work.Render { Retain: true } ? Retain(key) : key;
        });

    private static Seq<IGpuResource> Held(KernelRun run)
        => Read(run).Choose(static read => Held(read));

    private static Option<IGpuResource> Held(KernelResource read)
        => read switch {
            KernelRows.Held rows => Some(rows.Resource),
            KernelVolume.Held volume => Some(volume.Resource),
            Picture.Image { Source: ImageSource.Held image } => Some(image.Resource),
            _ => None,
        };

    private Fin<(XxHash128 Digest, Seq<UInt128> Edges)> HashWork(GraphItem self, Work work)
        => work switch {
            Work.FusedChain chain => Walked(chain.Source).Bind(source =>
                chain.Steps.FoldM((Digest: new XxHash128().Integer(1).Integer(source).Integer(chain.Steps.Count).Optional(chain.Window, static (written, window) =>
                    written.Integer(window.Extent.Width).Integer(window.Extent.Height).Integer(window.Origin.X).Integer(window.Origin.Y)), Edges: Seq(source)), HashRecord).As()),
            Work.Layers layers => Walked(layers.Backdrop).Bind(backdrop =>
                new PictureDigest(self.Identity, HashRead, Content).Appended((new XxHash128().Integer(3).Integer(backdrop), Seq(backdrop)), layers.Laid)),
            Work.Kernel kernel => HashRecord((new XxHash128().Integer(2).Integer(kernel.Reads.Count).Optional(kernel.Extent, static (written, extent) => written.Integer(extent.Width).Integer(extent.Height)), []), kernel.Record)
                .Bind(record => kernel.Reads.FoldM(record, HashSource).As()),
            Work.Run run => HashRecord((new XxHash128().Integer(4).Integer(run.Stated.Reads.Count).Integer(run.Stated.Outputs.Count), []), run.Record)
                .Bind(record => run.Stated.Reads.FoldM(record, HashRead).As())
                .Bind(read => run.Stated.Outputs.FoldM(read, HashOutput).As()),
            Work.Planned { Plan: var plan, Stated: var run } => plan.Reads.FoldM(
                    (Digest: new XxHash128().Integer(8).Integer(PictureDigest.s_library(plan.Library)).Integer((long)plan.Planner).Integer(plan.Size.Width).Integer(plan.Size.Height)
                        .Integer(plan.Version.IfNone(() => (UInt128)(uint)RuntimeHelpers.GetHashCode(plan))).Rows(plan.Writes, static (written, role) => written.Integer(role)), Edges: Seq<UInt128>()),
                    (read, given) => HashRead((read.Digest.Integer(given.Role), read.Edges), given.Resource)).As()
                .Bind(read => run.Outputs.FoldM(read, HashOutput).As()),
            Work.Output output => (new XxHash128().Integer(5).Integer(output.Run).Integer(output.Index), Seq(output.Run)),
            Work.Render render => render.Digest(new PictureDigest(self.Identity, HashRead, Content)),
            Work.Supplied or Work.Data or Work.Cached => new PictureDigest(self.Identity, HashRead, Content).Appended((new XxHash128(), []), work),
        };

    private Fin<(XxHash128 Digest, Seq<UInt128> Edges)> HashRecord((XxHash128 Digest, Seq<UInt128> Edges) held, KernelRecord record)
        => record.Stated(record.Buffers).FoldM(
            (held.Digest.Integer(PictureDigest.s_library(record.Library)).Text(record.Function).Integer(record.GroupBytes)
                .Rows(record.Constants, static (written, constant) => written.Integer(constant.Index).Integer(constant.Value))
                .Optional(record.Grid, static (written, grid) => written.Integer(grid.Width).Integer(grid.Height).Integer(grid.Depth).Flag(grid.Grouped).Flag(grid.Tiled)), held.Edges),
            (written, buffer) => buffer switch {
                BoundRecord<KernelSource> rows => rows.Handles.FoldM((written.Digest.Bytes(rows.Bytes.Span).Integer(rows.Handles.Count), written.Edges),
                    (read, handle) => HashSource((read.Digest.Integer(handle.Offset), read.Edges), handle.Source)).As(),
                BufferRange => Fault.Of(ImagingReason.Unsupported, (record.Name, nameof(BufferRange))),
            }).As();

    private Fin<(XxHash128 Digest, Seq<UInt128> Edges)> HashSource((XxHash128 Digest, Seq<UInt128> Edges) held, KernelSource source)
        => source switch {
            Picture pass => HashRead(held, pass),
            KernelVolume volume => HashRead(held, volume),
            PixelFrame table => (held.Digest.Integer(1).Integer(table.Digest), held.Edges),
            Fin<PixelFrame> table => table.Bind(value => HashSource(held, value)),
            Lut3D lattice => (held.Digest.Integer(2).Integer(TextureCache.Digest(lattice)), held.Edges),
            Lut1D curve => (held.Digest.Integer(3).Integer(TextureCache.Digest(curve)), held.Edges),
            MPSImage => Fault.Of(ImagingReason.Unsupported, nameof(MPSImage)),
        };

    private Fin<(XxHash128 Digest, Seq<UInt128> Edges)> HashRead((XxHash128 Digest, Seq<UInt128> Edges) held, KernelResource read)
        => read switch {
            Picture or KernelRows.Written or KernelVolume.Written => Walked(read).Map(edge => (held.Digest.Integer(0).Integer(edge), held.Edges.Add(edge))),
            KernelRows.Stated rows => rows.Record.Handles.FoldM((held.Digest.Integer(4).Integer(rows.Stride).Bytes(rows.Record.Bytes.Span), held.Edges),
                (written, handle) => HashRead((written.Digest.Integer(handle.Offset), written.Edges), handle.Source)).As(),
            KernelRows.Held rows => (held.Digest.Integer(5).Integer(rows.Resource.Identity).Integer(rows.Offset).Integer(rows.Count).Integer(rows.Stride), held.Edges),
            KernelVolume.Held volume => (held.Digest.Integer(6).Integer(volume.Resource.Identity), held.Edges),
            _ => (held.Digest.Integer(7), held.Edges),
        };

    private Fin<(XxHash128 Digest, Seq<UInt128> Edges)> HashOutput((XxHash128 Digest, Seq<UInt128> Edges) held, KernelOutput output)
        => output switch {
            KernelOutput.Picture picture => picture.Like.Fold(
                Fin.Succ((Digest: held.Digest.Integer(0).Integer(picture.Channels).Optional(picture.Extent, static (written, extent) => written.Integer(extent.Width).Integer(extent.Height)), held.Edges)),
                (written, like) => written.Bind(read => HashRead(read, like))),
            KernelOutput.Volume volume => (held.Digest.Integer(1).Integer(volume.Extent.Width).Integer(volume.Extent.Height).Integer(volume.Depth).Integer(volume.Channels), held.Edges),
            KernelOutput.Rows rows => (held.Digest.Integer(2).Integer(rows.Count).Integer(rows.Stride), held.Edges),
            KernelOutput.Updated updated => HashRead((held.Digest.Integer(3), held.Edges), updated.Prior),
        };

    [Description("The picture, rows, volume or run of a node")]
    internal Option<object> Item(UInt128 digest) => toSeq(_digests).Find(entry => entry.Value == digest).Map(static entry => entry.Key);

    // --- [CONTENT]

    internal Seq<(Node Node, bool Required)> Identified() {
        LanguageExt.HashSet<UInt128> required = toHashSet(_retained.SelectMany(digest => _lowered[digest].Bound.ToSeq().Flatten()));
        return toSeq(_lowered.Values).Filter(static node => node.Work is Work.Supplied).Map(node => (node, required.Contains(node.Digest))).Strict();
    }

    private static Option<TextureKey> Key(Node node, Option<Seq<(UInt128 Digest, UInt128 Value)>> stamps)
        => node.Work switch {
            Work.Supplied or Work.Render { CacheOutput: false } or Work.Data { Source: ImageSource.Held } or Work.Run { Stated.Outputs: not [KernelOutput.Picture] } or Work.Planned { Stated.Outputs: not [KernelOutput.Picture] }
                or Work.Output { Textured: false } => None,
            _ => stamps.Map(held => TextureKey.Pass(node.Digest) with {
                Content = held.IsEmpty ? default : held.Fold(new XxHash128(), static (digest, stamp) => digest.Integer(stamp.Value)).GetCurrentHashAsUInt128(),
            }),
        };

    private Option<Seq<(UInt128 Digest, UInt128 Value)>> Stamps(Node node, HashMap<UInt128, UInt128> contents)
        => node.Bound.Filter(bound => bound.IsEmpty || _retained.Contains(node.Digest))
            .Bind(bound => bound.Traverse(digest => contents.Find(digest).Map(value => (digest, value))).As());

    // --- [SCHEDULE]

    internal Seq<Node> Compiled(HashMap<UInt128, UInt128> contents, Func<TextureKey, Option<IMTLTexture>> cached) {
        Seq<Node> lowered = toSeq(_lowered.Values);
        HashMap<UInt128, Node> lineage = lowered.Fold(HashMap<UInt128, Node>(), (held, node) => {
            Option<Seq<(UInt128 Digest, UInt128 Value)>> stamps = Stamps(node, contents);
            return held.Add(node.Digest, node with {
                Key = Key(node, stamps),
                Ancestors = node.Inputs.Bind(input => held[input].Key.ToSeq() + held[input].Ancestors).Distinct().Strict(),
                Stamps = stamps.Map(static values => toHashMap(values)).IfNone(HashMap<UInt128, UInt128>()),
            });
        });
        HashMap<UInt128, LanguageExt.HashSet<UInt128>> outputs = toHashMap(toSeq(_outputs).Map(static top => (top, HashSet<UInt128>())));
        HashMap<UInt128, Node> kept = lowered.FoldBack((Readers: outputs, Kept: HashMap<UInt128, Node>()), (held, node) =>
            (from readers in held.Readers.Find(node.Digest)
             let read = lineage[node.Digest] with { Readers = readers.Count }
             let placed = (read.Key.Bind(cached).Map(texture => read with { Work = new Work.Cached(texture), Inputs = [] }) || Fuse(read, readers, held.Kept)).IfNone(read)
             select (
                 placed.Inputs.Filter(input => !_outputs.Contains(input)).Fold(held.Readers, (reading, input) =>
                     reading.AddOrUpdate(input, found => found.TryAdd(placed.Digest), HashSet(placed.Digest))),
                 held.Kept.AddOrUpdate(placed.Digest, placed))).IfNone(held)).Kept;
        return lowered.Choose(node => kept.Find(node.Digest)).Strict();
    }

    private Option<Node> Fuse(Node inner, LanguageExt.HashSet<UInt128> readers, HashMap<UInt128, Node> kept) {
        return _retained.Contains(inner.Digest) || readers.Count is not 1 ? None
            : from outer in kept.Find(readers.First()).Filter(outer => outer.Constant == inner.Constant)
              from work in Merged(outer.Work)
              select outer with {
                  Work = work,
                  Inputs = (inner.Inputs + outer.Inputs.Filter(input => input != inner.Digest)).Distinct(),
              };

        Option<Work> Merged(Work outer)
            => (inner.Work, outer) switch {
                (Work.FusedChain before, Work.FusedChain after) when before.Steps.Count + after.Steps.Count <= (int)Color_program_limit.steps && before.Window == after.Window
                    && Reads(after.Source) && !after.Steps.Exists(Binds) && Told(before.Steps, after.Steps)
                    => before with { Steps = Joined(before.Steps, after.Steps) },
                (Work.Layers below, Work.Layers above) when Reads(above.Backdrop) && !Named(above.Laid).Exists(Reads) && Named(below.Laid + above.Laid).Count <= Passes.Layers.Most
                    => new Work.Layers(below.Backdrop, below.Laid + above.Laid),
                _ => None,
            };

        static Seq<Picture> Named(Seq<LaidPicture<Picture>> laid) => laid.Bind(static layer => layer.Named + layer.Followed).Strict();

        bool Binds(KernelRecord step) => step.Record.Handles.Exists(handle => handle.Source is Picture pass && Reads(pass));

        static bool Told(Seq<KernelRecord> before, Seq<KernelRecord> after)
            => !before.Exists(step => after.Exists(next => next.Library != step.Library && string.Equals(next.Function, step.Function, StringComparison.Ordinal)));

        bool Reads(Picture pass) => _digests.TryGetValue(pass, out UInt128 digest) && digest == inner.Digest;
    }

    private static Seq<KernelRecord> Joined(Seq<KernelRecord> inner, Seq<KernelRecord> outer)
        => inner.Last == PixelKernels.Premultiply && outer.Head == PixelKernels.Unpremultiply ? inner.Init + outer.Tail : inner + outer;

    // --- [LOWERING]

    private static Seq<KernelRecord> Straight(Picture input, Seq<KernelRecord> steps)
        => !steps.IsEmpty && input.Content.Code() is metal_pixel_alpha.premultiplied
            ? PixelKernels.Unpremultiply.Cons(steps).Add(PixelKernels.Premultiply)
            : steps;

    private static Seq<KernelRecord> ColorSteps(ColorTransform transform, Picture input) => Straight(input, ColorKernels.Encode(transform, input));

    private Fin<UInt128> Lowering(GraphItem item)
        => item switch {
            KernelRun run => Ran(run),
            Picture.Kernel { Run: { Outputs: [KernelOutput.Picture] } run, Output: 0 } => Walked(run),
            Picture.Kernel kernel => Taken(kernel, kernel.Run, kernel.Output, static output => output is KernelOutput.Picture or KernelOutput.Updated { Prior: Picture }),
            KernelVolume.Written volume => Taken(volume, volume.Run, volume.Output, static output => output is KernelOutput.Volume or KernelOutput.Updated { Prior: KernelVolume }),
            KernelRows.Written rows => Taken(rows, rows.Run, rows.Output, static output => output is KernelOutput.Rows or KernelOutput.Updated { Prior: KernelRows }, textured: false),
            Picture pass => Lowering(pass),
            KernelRows.Held rows => HashRead((new XxHash128(), []), rows).Map(static read => read.Digest.GetCurrentHashAsUInt128()),
            KernelResource read => Fault.Of(ImagingReason.Unsupported, read.GetType()),
        };

    private Fin<UInt128> Taken(GraphItem item, KernelRun run, int output, Func<KernelOutput, bool> sort, bool textured = true)
        => from stated in run.Outputs.At(output).Filter(sort).ToFin(Fault.Of(ImagingReason.Unsupported, (run.Function, Output: output)))
           from made in Walked(run)
           from digest in Lower(item, new Work.Output(made, output, textured))
           select digest;

    private Fin<UInt128> Ran(KernelRun run)
        => run.Work switch { PixelKernel kernel => Ran(run, kernel), KernelPlan plan => Lower(run, new Work.Planned(run, plan)) };

    private Fin<UInt128> Ran(KernelRun run, PixelKernel kernel)
        => from record in KernelRecord.Of(kernel).Map(record => record with { Grid = run.Grid, GroupBytes = run.GroupBytes })
           from step in run is {
               Outputs: [KernelOutput.Picture { Extent.IsNone: true, Channels: 4 }], Grid.IsNone: true, GroupBytes: 0,
           } && kernel is { Reads: [Picture input], Constants.IsEmpty: true } ? _stitched(kernel).Map(joins => joins ? Some(input) : None) : Option<Picture>.None
           from digest in Lower(run, step.Match<Work>(Some: read => new Work.FusedChain(read, [record]), None: () => new Work.Run(run, record)))
           select digest;

    private Fin<UInt128> Lowering(Picture pass)
        => pass switch {
            Picture.Retained retained => Walked(retained.Input).Map(Retain),
            Picture.Frame frame => Lower(frame, _supplied.Bind(static held => held.Frame).Map<Work>(static pixels =>
                new Work.Data(new ImageSource.Frame(pixels))).IfNone(static () => new Work.Supplied())),
            Picture.Guide guide => Lower(
                guide, _supplied.Bind(held => held.Guides.Find(guide.Role)).Map<Work>(static pixels => new Work.Data(new ImageSource.Frame(pixels))).IfNone(() =>
                    new Work.Supplied(Some(guide.Role)))),
            Picture.Image image => Lower(image, new Work.Data(image.Source)),
            Picture.Point { Transform: ColorTransform.Sequence sequence } point when !sequence.Statistics.IsEmpty || ColorSteps(sequence, point.Input).Count > (int)Color_program_limit.steps
                => Walked(sequence.Steps.Fold(point.Input, static (pass, step) => new Picture.Point(pass, step))),
            Picture.Point point => ColorSteps(point.Transform, point.Input) switch {
                [] => Walked(point.Input),
                var steps => Lower(point, new Work.FusedChain(point.Input, steps)),
            },
            Picture.Positional positional => positional.Operation switch {
                PositionalOperation.Alpha { Convention: var to } when to == AlphaConvention.Straight && positional.Input is Picture.Positional { Operation: PositionalOperation.Alpha { Convention: var from } } paired
                    && from == AlphaConvention.Associated => Walked(paired.Input),
                PositionalOperation.EdgeSource { Channel: var channel } when channel == EdgeChannel.Color => Walked(positional.Input),
                var operation => PixelKernels.Positional(operation, positional.Input).Bind(step => Lower(positional, new Work.FusedChain(positional.Input, [step], positional.Window))),
            },
            Picture.Filtered filtered => Lower(filtered, Filtering.Plan(filtered)),
            Picture.Warped warped => WarpMaps.Moved(warped.Input, warped.Warp, warped.Role).Bind(moved => Walked(moved)),
            Picture.Generated { Field: ProceduralField.STMap map } generated =>
                WarpMaps.Places(map.Warp, new Picture.Frame(), Some(map), Some(generated.Extent)).Bind(places => Walked(places)),
            Picture.Generated { Field: ProceduralField.DensityLayer layer } generated when layer.Source.Basis is not White =>
                Sampled(generated, frame => layer with { Frame = frame * layer.Frame }, layer.Source.Basis is Voronoi ? 2 : 1,
                    double.Min(double.Abs(layer.Source.ScaleX), double.Abs(layer.Source.ScaleY))),
            Picture.Generated { Field: StreamFrame frame } generated =>
                from read in Walked(frame.Picture)
                let known = frame is { Runs: true, Interval.IsSome: true } && _lowered[read].Constant
                from keeps in known ? Streams.Counted(frame, generated.Extent).Map(static plan => plan is not { Earlier: 1u, Carried: 0UL }) : frame.Runs
                from digest in Lower(generated, Streams.Shown(frame, generated.Extent, keeps, stable: known || !keeps))
                select known && keeps ? Replayed(generated, frame, digest) : digest,
            Picture.Generated generated => Generated(generated).Bind(work => Lower(generated, work)),
            Picture.Pattern pattern => Patterns.Plan(pattern).Bind(work => Lower(pattern, work)),
            Picture.Convolved convolved => Lower(convolved, Work.Transform(convolved.Input, convolved, static (scope, pass, source, destination) =>
                scope.Image(pass.Spread).Bind(spread => Filtering.Convolved(scope, spread, pass.Border, source, destination)))),
            Picture.Composited composited => Passes.Layers.Laid(composited).Bind(laid => Lower(composited, new Work.Layers(composited.Backdrop, [laid]))),
            Picture.Masked masked => Selections.Plan(masked).Bind(work => Lower(masked, work)),
            Picture.Measured measured => Lower(measured, Statistics.Plan(measured)),
            Picture.Quantized owner => owner.Scheme switch {
                QuantizationScheme.Uniform uniform => Lower(owner, Uniform(owner.Input, uniform)),
                QuantizationScheme.Palettized palette => Lower(owner, Work.Transform(owner.Input, palette, QuantizationKernels.Painted)),
                QuantizationScheme.Jpeg { Saves.IsEmpty: true } => Walked(owner.Input),
                QuantizationScheme.Jpeg history => Lower(owner, Work.Transform(owner.Input, history, Videos.Saved)),
            },
            Picture.Sorted sorted => Lower(sorted, Filtering.Plan(sorted)),
            Picture.Denoised denoised => Lower(denoised, Work.Transform(denoised.Input, denoised, DenoisedPicture.Encode,
                retain: denoised.Filter.Kind is not (DenoiseKind.Albedo or DenoiseKind.Normal))).Map(Separate),
            Picture.Reconstructed view => Lower(view, Work.Transform(view.Input, view, ReconstructedPicture.Encode, static (pass, _) => pass.Extent, stable: false)),
            Picture.Kernel kernel => Fault.Of(ImagingReason.Unsupported, kernel.Run.Function),
        };

    private static Work Uniform(Picture input, QuantizationScheme.Uniform uniform)
        => uniform is { Pattern: DitherPattern.Diffusion, Amount: not 0f }
            ? Work.Transform(input, uniform, QuantizationKernels.Diffused)
            : new Work.FusedChain(input, Straight(input, [QuantizationKernels.Uniform(uniform)]));

    private static Fin<Work> Generated(Picture.Generated generated)
        => (generated.Field switch {
            ProceduralField.DepthVeil veil => new Work.Kernel(KernelRecord.Of(new Depth_veil { density = veil.Density }).Called(ShaderFunction.ImagingDepthVeil), [veil.Distances]),
            Reprojection projected => Reprojections.Encode(projected, generated.Extent),
            Finishing finishing => Restoration.Encode(finishing, generated.Extent),
            SurfacePicture drawn => Surfaces.Encode(drawn, generated.Extent),
            ProceduralField.SkyView sky => Atmospheres.Encode(sky, generated.Extent),
            ProceduralField.Fog fog => Atmospheres.Encode(fog, generated.Extent),
            ProceduralField.Volumes volumes => LitVolumes.Encode(volumes, generated.Extent),
            ProceduralField.PaintedFlame flame => LitVolumes.Encode(flame),
            ProceduralField.Weather weather => Storms.Encode(weather, generated.Extent),
            ProceduralField.WetPane pane => Storms.Encode(pane, generated.Extent),
            ProceduralField.GroundWeather ground => Grounds.Encode(ground, generated.Extent),
            ProceduralField.Sea sea => Waters.Encode(sea, generated.Extent),
            ProceduralField.IndirectLight light => Illumination.Encode(light, generated.Extent),
            ProceduralField.Slice slice => Atmospheres.Encode(slice, generated.Extent),
            DrawnIsolines lines => Surfaces.Encode(lines, generated.Extent),
            Matching match => ColorMatching.Encode(match, generated.Extent),
            Printing print => Impressions.Encode(print, generated.Extent),
            Tiling tiles => Tilings.Encode(tiles, generated.Extent),
            VectorView view => VectorPicture.Lowered(view),
            ProceduralField.Starfield stars => Starfields.Encode(stars, generated.Extent),
            ProceduralField.FilmTable film => Films.Table(film, generated.Extent),
            ProceduralField.ScatterSites sites => Work.Draw((sites, generated.Extent), generated.Extent, Populations.Relaxed),
            ProceduralField.PopulationLayer population => Populations.Encode(population, generated.Extent),
            ProceduralField.SkyProfile profile => Skies.Encode(profile, generated.Extent),
            ProceduralField.SkyKey sky => Skies.Encode(sky, generated.Extent),
            ProceduralField.Peaks peaks => Selections.Encode(peaks, generated.Extent),
            ProceduralField.DepthMeters depth => new Work.FusedChain(depth.Distances, [KernelRecord.Of(new shading_camera_depth { scale = depth.Meters }).Called(ShaderFunction.ImagingDepth)]),
            ProceduralField.UnitNormals normals => new Work.FusedChain(normals.Sums, [new KernelRecord(ShaderFunction.ImagingNormals)]),
            ProceduralField.ReferencePicture reference => Patterns.Encode(reference),
            ProceduralField.Flare flare => Work.Draw(flare, generated.Extent, Flares.Drawn),
            ProceduralField.NoiseMask mask => Patterns.Encode(mask, generated.Extent),
            ProceduralField.Spread spread => Work.Draw(spread, generated.Extent, Lenses.Spread),
            ProceduralField.STMap or StreamFrame => Fault.Of(ImagingReason.Unsupported, generated.Field.GetType()),
            ProceduralField.DensityLayer layer => Patterns.Encode(layer, generated.Extent),
            ProceduralField.ColorFieldLayer field => Patterns.Encode(field, generated.Extent),
            ProceduralField.Bolt bolt => Bolts.Encode(bolt, generated.Extent),
            ProceduralField.DamagedSignal signal => Videos.Damaged(signal, generated.Extent),
        })
        .Map(work => work is Work.Kernel kernel ? kernel with { Extent = Some(generated.Extent) } : work);

    private Fin<UInt128> Sampled(Picture.Generated pass, Func<Matrix3x2, ProceduralField> field, int spacing = 1, double period = 1d) {
        PixelExtent extent = pass.Extent;
        int rate = extent.ShortSide / PixelExtent.Reference.ShortSide;
        int step = int.Min(rate * spacing, int.CreateSaturating(period * extent.ShortSide / 16d));
        return rate < 2 || step < 2
            ? Generated(pass).Bind(work => Lower(pass, work))
            : PixelExtent.Validated(extent.Width / step, extent.Height / step).Bind(size => {
                Vector2 scale = extent.Point(Vector2.One) / size.Point(Vector2.One);
                return Walked(new Picture.Filtered(new Picture.Generated(size, field(Matrix3x2.CreateScale(scale))), new ImageFilter.Scale(extent, Resampling.BSpline) { Apart = true }));
            });
    }
}
