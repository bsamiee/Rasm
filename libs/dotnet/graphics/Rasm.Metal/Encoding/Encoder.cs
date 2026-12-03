using System.Buffers.Binary;
using System.Collections.Generic;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using CoreImage;
using Foundation;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Metal.PerformanceShaders;
using TinyEXR;

namespace Rasm.Metal.Encoding;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record FrameTextures(IMTLTexture Read, IMTLTexture Write, FrozenDictionary<GuideRole, IMTLTexture> Guides);

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
internal abstract partial record Output {
    internal sealed record Frame(MPSImage Target) : Output;
    internal sealed record ReadBack : Output;
}

// --- [ERRORS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class MetalReason : IFaultReason {
    public static readonly MetalReason Missing = new("missing");
    public static readonly MetalReason Refused = new("refused by Metal");
    public static readonly MetalReason Mismatch = new("mismatched extent");
    public static readonly MetalReason Oversize = new("over device texture limit");
    public static readonly MetalReason Failed = new("from command buffer");
    public static readonly MetalReason Overflow = new("over kernel stack depth");
    public static readonly MetalReason Timeout = new("over GPU watchdog budget");

    public string Message { get; }
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class PassEncoder : IDisposable {
    private const int ShaperSide = 256;

    private static readonly Dictionary<ulong, PassEncoder> Encoders = [];
    private static readonly Lock Gate = new();

    static PassEncoder() => MTLDevice.GetAllDevices(static (device, _) => Evict(device), out _);

    private PassEncoder(IMTLDevice device, IMTLCommandQueue queue) {
        Device = device;
        Queue = queue;
        Programs = new Programs(device);
        Textures = new Textures(device);
        Timings = new Timings(device);
        MpsKernels = new MpsKernelCache(device);
        Executables = new Graph.Executables(device);
        Context = new Lazy<Fin<CIContext>>(() => CoreImage.Filters.Context(device));
        Oidn = new Denoising.OidnDevice(queue);
    }

    public IMTLDevice Device { get; }
    public IMTLCommandQueue Queue { get; }
    internal Programs Programs { get; }
    internal Textures Textures { get; }
    internal Timings Timings { get; }
    internal MpsKernelCache MpsKernels { get; }
    internal Graph.Executables Executables { get; }
    internal Lazy<Fin<CIContext>> Context { get; }
    internal Denoising.OidnDevice Oidn { get; }

    // --- [FRAMES]

    public static IO<PassEncoder> For(IMTLDevice device) =>
        IO.lift(() => {
            lock (Gate) {
                Fin<PassEncoder> encoder = Encoders.TryGetValue(device.RegistryId, out PassEncoder? held)
                    ? held
                    : Optional(device.CreateCommandQueue()).ToFin(Fault.Of(MetalReason.Refused, device.Name)).Map(queue => new PassEncoder(device, queue));
                encoder.IfSucc(opened => Encoders[device.RegistryId] = opened);
                return encoder;
            }
        });

    public IO<MPSCommandBuffer> Encode(PixelPass pass, FrameTextures frame, Reporting reporting) =>
        (from target in frame.Write.Wrap()
         from buffer in Opened()
         from _ in Encoded(buffer, Some(frame), pass, new Output.Frame(target), reporting)
         select (MPSCommandBuffer)buffer).Bracket();

    private IO<CommandSegments> Opened() =>
        IO.lift(() => Optional(Queue.CommandBuffer()).ToFin(Fault.Of(MetalReason.Refused, Device.Name)).Map(first => new CommandSegments(first, new TextureLease(Textures))));

    private IO<IMTLTexture> Encoded(CommandSegments buffer, Option<FrameTextures> frame, PixelPass pass, Output output, Reporting reporting) =>
        (from graph in IO.lift(static () => new PassGraph(Contents))
         from nodes in IO.lift(() => graph.Compiled(pass, buffer.Lease.Constant))
         from recording in IO.lift(() => Timings.Begin(buffer, reporting, Calls.Named(output), nodes.Count))
         let scope = new CommandScope(this, buffer, frame, recording, graph)
         from root in scope.Encoded(nodes, output).Map(static root => root.Texture).Bracket().MapFail(recording.Abandon)
         from joined in IO.lift(buffer.Joined().MapFail(recording.Abandon))
         from _ in IO.lift(() => scope.Finished(nodes))
         select root).MapFail(error => {
             buffer.Dispose();
             return error;
         });

    private static UInt128 Contents(ImageSource source) =>
        source.Switch(
            frame: static held => Textures.Bounded(held.Data.Size).Map(_ => Textures.Digest(held.Data)).ThrowIfFail(),
            file: static file => Textures.Digest(file, new FileInfo(file.Path)));

    // --- [READ_BACKS]

    public static IO<PixelFrame> Rendered(PixelPass pass, PixelExtent extent, Reporting reporting) =>
        from read in ReadBack(pass, reporting)
        from frame in IO.lift(Fault.Unless(read.Extent == extent, MetalReason.Mismatch, (read.Extent, extent))
            .Map(_ => new PixelFrame(default, extent, extent, block => read.Texels.Span.CopyTo(MemoryMarshal.Cast<float, Vector4>(block)))))
        select frame;

    public static IO<MeasuredValue> Measure(PixelPass pass, Measurement measurement, Reporting reporting) =>
        from read in ReadBack(new PixelPass.Measured(pass, measurement), reporting)
        from value in IO.lift(Statistics.Read(measurement, read.Texels.AsMemory2D(read.Extent.Height, read.Extent.Width)))
        select value;

    public static IO<ColorTransform> Bake(LutSpace space, int size, Func<PixelPass, PixelPass> chain, Gamut working, ColorEncoding target, Reporting reporting) =>
        from nodes in IO.lift(Fault.Unless(size >= 2, ImagingReason.Range, size).Map(_ => size * size * size))
        from extent in IO.lift(Textures.Folded(nodes))
        let linear = new ColorEncoding(working, new Transfer.Linear())
        let lattice = new PixelPass.Point(new PixelPass.Data(new ImageSource.Frame(Lattice(extent, size))), ColorTransform.Of([space.Back, space.Encoding.To(linear)]))
        from read in ReadBack(new PixelPass.Point(chain(lattice), linear.To(target)), reporting)
        from table in IO.lift(Lut3D.From(size, Samples(read.Texels[..nodes]), Vector3.Zero, Vector3.One))
        from shaper in space.Into.Steps.IsEmpty ? IO.pure(Seq<ColorTransform>()) : Shaper(space, reporting).Map(static curve => Seq(curve))
        select ColorTransform.Of(shaper.Add(new ColorTransform.Cube(table, LutInterpolation.Tetrahedral)));

    private static IO<ColorTransform> Shaper(LutSpace space, Reporting reporting) =>
        from ends in IO.lift(PixelExtent.Validated(2, 1))
        from bounds in ReadBack(new PixelPass.Point(Ramp(ends, Vector4.UnitW, Vector4.One), space.Back), reporting)
        from extent in IO.lift(PixelExtent.Validated(ShaperSide, ShaperSide))
        from curve in ReadBack(new PixelPass.Point(Ramp(extent, bounds.Texels.Span[0], bounds.Texels.Span[1]), space.Into), reporting)
        from table in IO.lift(Lut1D.From(Samples(curve.Texels), bounds.Texels.Span[0].AsVector3(), bounds.Texels.Span[1].AsVector3()))
        select (ColorTransform)new ColorTransform.ChannelCurve(table);

    private static IO<(PixelExtent Extent, ReadOnlyMemory<Vector4> Texels)> ReadBack(PixelPass pass, Reporting reporting) =>
        from device in IO.lift(static () => Optional(MTLDevice.SystemDefault).ToFin(Fault.Of(MetalReason.Missing, nameof(MTLDevice.SystemDefault))))
        from encoder in For(device)
        from read in (from buffer in use(encoder.Opened())
                      from root in encoder.Encoded(buffer, None, pass, new Output.ReadBack(), reporting)
                      from extent in IO.lift(PixelExtent.Validated((int)root.Width, (int)root.Height))
                      from shared in use(IO.lift(Optional(encoder.Device.CreateBuffer((nuint)extent.Width * (nuint)extent.Height * (nuint)Unsafe.SizeOf<Vector4>(), MTLResourceOptions.StorageModeShared)).ToFin(Fault.Of(MetalReason.Refused, extent))))
                      from texels in IO.lift(Committed(buffer, root, shared, extent))
                      select (Extent: extent, Texels: texels)).Bracket()
        select read;

    private static unsafe Fin<ReadOnlyMemory<Vector4>> Committed(MPSCommandBuffer buffer, IMTLTexture root, IMTLBuffer shared, PixelExtent extent) {
        using IMTLBlitCommandEncoder blit = buffer.BlitCommandEncoder;
        blit.CopyFromTexture(root, 0, 0, new MTLOrigin(0, 0, 0), new MTLSize(extent.Width, extent.Height, 1), shared, 0, (nuint)(extent.Width * sizeof(Vector4)), (nuint)extent.Width * (nuint)extent.Height * (nuint)sizeof(Vector4));
        blit.EndEncoding();
        buffer.Commit();
        buffer.WaitUntilCompleted();
        return buffer.Status is MTLCommandBufferStatus.Completed
            ? new ReadOnlyMemory<Vector4>(new ReadOnlySpan<Vector4>((void*)shared.Contents, extent.Width * extent.Height).ToArray())
            : CommandSegments.Refused(buffer);
    }

    private static PixelPass.Data Ramp(PixelExtent extent, Vector4 low, Vector4 high) =>
        new(new ImageSource.Frame(new PixelFrame(default, extent, extent, block => {
            Span<Vector4> texels = MemoryMarshal.Cast<float, Vector4>(block);
            for (int x = 0; x < texels.Length; x++)
                texels[x] = Vector4.Lerp(low, high, (float)x / (texels.Length - 1));
        })));

    private static PixelFrame Lattice(PixelExtent extent, int size) =>
        new(default, extent, extent, block => {
            Span<Vector4> nodes = MemoryMarshal.Cast<float, Vector4>(block);
            nodes.Clear();
            for (int node = 0; node < size * size * size; node++)
                nodes[node] = new Vector4(node % size, node / size % size, node / (size * size), size - 1) / (size - 1);
        });

    private static ReadOnlyMemory<float> Samples(ReadOnlyMemory<Vector4> texels) {
        float[] samples = GC.AllocateUninitializedArray<float>(3 * texels.Length);
        MemoryMarshal.Cast<Vector4, float>(texels.Span).AsSpan2D(texels.Length, 4)[.., ..3].CopyTo(samples.AsSpan().AsSpan2D(texels.Length, 3));
        return samples;
    }

    // --- [RELEASE]

    public void Dispose() {
        Oidn.Dispose();
        Executables.Dispose();
        MpsKernels.Dispose();
        Programs.Dispose();
        Textures.Dispose();
        if (Context.IsValueCreated)
            Context.Value.IfSucc(static context => context.Dispose());
        Queue.Dispose();
    }

    private static void Evict(IMTLDevice device) {
        lock (Gate) {
            if (Encoders.Remove(device.RegistryId, out PassEncoder? evicted))
                evicted.Dispose();
        }
    }
}

internal sealed class CommandSegments(IMTLCommandBuffer first, TextureLease lease) : MPSCommandBuffer(first) {
    private const long SegmentTaps = 1L << 30;

    private readonly Atom<Seq<IMTLCommandBuffer>> committed = Atom(Seq<IMTLCommandBuffer>());
    private long spent;

    internal TextureLease Lease { get; } = lease;

    internal event EventHandler? Dropped;

    public override void Commit() {
        ignore(Lease.Began());
        base.Commit();
    }

    public override void CommitAndContinue() {
        IMTLCommandBuffer segment = RootCommandBuffer;
        ignore(committed.Swap(held => held.Add(segment)));
        spent = 0L;
        base.CommitAndContinue();
    }

    internal IMTLCommandBuffer First => committed.Value.Head.IfNone(RootCommandBuffer);

    internal Unit Spent(long taps) {
        if (spent > 0L && spent + taps > SegmentTaps)
            CommitAndContinue();
        spent += taps;
        return unit;
    }

    internal static Fin<Seq<MTLRegion>> Regions(nuint width, nuint height, long taps, MTLSize group) {
        long texels = SegmentTaps / long.Max(taps, 1L);
        if (texels < (long)group.Width * group.Height)
            return Fault.Of(MetalReason.Timeout, (taps, group.Width, group.Height));
        nint wide = nint.Min((nint)width, nint.Max(group.Width, (nint)double.Sqrt(texels) / group.Width * group.Width));
        nint tall = nint.Min((nint)height, nint.Max(group.Height, (nint)(texels / wide) / group.Height * group.Height));
        return toSeq(Range(0, (int)(((nint)height + tall - 1) / tall))).Bind(row => toSeq(Range(0, (int)(((nint)width + wide - 1) / wide))).Map(column =>
            MTLRegion.Create2D(column * wide, row * tall, nint.Min(wide, (nint)width - (column * wide)), nint.Min(tall, (nint)height - (row * tall)))));
    }

    internal static Fin<Seq<(StepWindow Steps, long Taps)>> Windows(nuint width, nuint height, int lag, long taps) {
        (long wide, long tall) = ((long)width, (long)height);
        long step = long.Min(tall, (wide + lag - 1) / lag) * long.Max(taps, 1L);
        long span = (SegmentTaps - (wide * tall)) / step;
        long steps = wide + (lag * (tall - 1));
        return span < 1L
            ? Fault.Of(MetalReason.Timeout, (taps, lag, wide, tall))
            : toSeq(Range(0, (int)((steps + span - 1) / span))).Map(window => (window * span, long.Min(steps, (window + 1) * span)) switch {
                var (start, end) => (new StepWindow { Start = (uint)start, End = (uint)end }, (step * (end - start)) + (start is 0L ? wide * tall : 0L)),
            });
    }

    internal Fin<Unit> Joined() {
        Seq<IMTLCommandBuffer> segments = committed.Value;
        segments.Iter(static segment => segment.WaitUntilCompleted());
        return segments.Find(static segment => segment.Status is not MTLCommandBufferStatus.Completed).Match<Fin<Unit>>(Some: static failed => Refused(failed), None: static () => unit);
    }

    protected override void Dispose(bool disposing) {
        if (disposing)
            ignore(Joined());
        if (Lease.Dropped(joined: disposing) && disposing)
            Dropped?.Invoke(this, EventArgs.Empty);
        base.Dispose(disposing);
    }

    internal static Fault<MetalReason> Refused(IMTLCommandBuffer buffer) =>
        Fault.Of(MetalReason.Failed, buffer.Status, inner: Optional(buffer.Error).Map(static error => LanguageExt.Common.Error.New(new NSErrorException(error))));
}

internal sealed class CommandScope {
    private const int Pinned = int.MaxValue;

    private readonly Option<FrameTextures> frame;
    private readonly Timings.Recording recording;
    private readonly PassGraph graph;
    private HashMap<UInt128, MPSImage> encoded = [];
    private readonly TextureLease lease;
    private Seq<MPSTemporaryImage> held = [];

    internal CommandScope(PassEncoder encoder, CommandSegments buffer, Option<FrameTextures> frame, Timings.Recording recording, PassGraph graph) =>
        (Encoder, Buffer, this.frame, this.recording, this.graph, lease) = (encoder, buffer, frame, recording, graph, buffer.Lease);

    public CommandSegments Buffer { get; }
    internal PassEncoder Encoder { get; }

    // --- [IMAGES]

    public IO<MPSImage> Image(PixelPass pass) => IO.lift(() => encoded.Find(graph.Digest(pass)).ToFin(Fault.Of(MetalReason.Missing, Calls.Named(pass))));

    public IO<MPSTemporaryImage> Temporary(PixelExtent extent, int readers, int channels) =>
        use(IO.lift(Textures.Bounded(extent)).Map(bounded => Textures.Temporary(Buffer, bounded, readers, channels)), static image => {
            ignore(image.Free());
            image.Dispose();
        });

    public IO<Unit> Dispatch(Call call, MPSImage destination, Seq<MPSImage> inputs) =>
        Encoder.Programs.Kernel(call.Library, call.Function).Bind(pipeline => Dispatched(None, pipeline.Value, call, destination, inputs)).Bracket();

    // --- [NODES]

    internal IO<MPSImage> Encoded(Seq<Node> nodes, Output output) =>
        toSeq(nodes.Index()).Fold(
            IO.pure(Option<MPSImage>.None),
            (prior, entry) => prior.Bind(_ => Encoded(entry.Item, entry.Index, entry.Index == nodes.Count - 1 ? Some(output) : None, entry.Item.Inputs.Map(input => encoded[input])).Map(static image => Some(image))))
            .Bind(static root => IO.lift(root.ToFin(Fault.Of(MetalReason.Missing, nameof(Node)))));

    internal Unit Finished(Seq<Node> nodes) {
        TextureLease leased = lease;
        Buffer.AddScheduledHandler(_ => leased.Began());
        return recording.Finish(nodes, done => leased.Completed(done.Status is MTLCommandBufferStatus.Completed));
    }

    private IO<MPSImage> Encoded(Node node, int stage, Option<Output> output, Seq<MPSImage> inputs) =>
        from counts in IO.lift(() => Pin(inputs))
        from image in Encoded(node, output)
        from _ in IO.lift(() => Release(counts))
        from placed in IO.lift(() => Recorded(node.Digest, image, stage))
        select placed;

    private IO<MPSImage> Encoded(Node node, Option<Output> output) =>
        node.Work.Switch((Scope: this, Node: node, Output: output),
            frame: static (state, _) => state.Scope.Bound(state.Scope.frame.Map(static bound => bound.Read), nameof(Work.Frame), state.Output),
            guide: static (state, guide) => state.Scope.Bound(state.Scope.frame.Bind(bound => bound.Guides.TryGetValue(guide.Role, out IMTLTexture? texture) ? Some(texture) : None), guide.Role, state.Output),
            data: static (state, data) => state.Scope.Uploaded(state.Node.Digest, data.Source).Bind(texture => state.Scope.Placed(texture, state.Output)),
            cached: static (state, cached) => state.Scope.Placed(cached.Texture, state.Output),
            program: static (state, program) =>
                (from source in state.Scope.Image(program.Source)
                 from extent in Extent(source)
                 from destination in state.Scope.Destination(state.Node, state.Output, extent)
                 from pipeline in state.Scope.Encoder.Programs.Run(program.Steps.Map(static step => step.Function))
                 from _ in state.Scope.Dispatched(
                     Some(state.Node.Digest), pipeline.Value, program.Steps.Fold(Parameters.Empty, static (parameters, step) => parameters.Record(step.Parameters)).Called(string.Join(' ', program.Steps.Map(static step => step.Function))),
                     destination, [source])
                 select destination).Bracket(),
            kernel: static (state, kernel) =>
                (from textures in kernel.Textures.TraverseM(pass => state.Scope.Image(pass)).As()
                 from extent in kernel.Extent.Match(Some: static stated => IO.pure(stated), None: () => Extent(textures[0]))
                 from destination in state.Scope.Destination(state.Node, state.Output, extent)
                 from pipeline in state.Scope.Encoder.Programs.Kernel(kernel.Call.Library, kernel.Call.Function)
                 from _ in state.Scope.Dispatched(Some(state.Node.Digest), pipeline.Value, kernel.Call, destination, textures)
                 select destination).Bracket(),
            filtered: static (state, filtered) =>
                from source in state.Scope.Image(filtered.Pass.Input)
                from extent in Extent(source)
                from destination in state.Scope.Destination(state.Node, state.Output, Filters.Extent(filtered.Pass.Filter, extent))
                from _ in Filters.Encode(state.Scope, filtered.Pass.Filter, source, destination)
                select destination,
            measured: static (state, measured) =>
                from source in state.Scope.Image(measured.Input)
                from extent in Extent(source)
                from destination in state.Scope.Destination(state.Node, state.Output, Statistics.Extent(measured.Measurement, extent))
                from _ in Statistics.Encode(state.Scope, measured.Measurement, source, destination)
                select destination,
            convolved: static (state, convolved) =>
                from source in state.Scope.Image(convolved.Pass.Input)
                from spread in state.Scope.Image(convolved.Pass.Spread)
                from extent in Extent(source)
                from destination in state.Scope.Destination(state.Node, state.Output, extent)
                from _ in Graph.Fourier.Convolved(state.Scope, source, spread, convolved.Pass, destination)
                select destination,
            spectrum: static (state, spectrum) =>
                from destination in state.Scope.Destination(state.Node, state.Output, Graph.Fourier.Layout(spectrum.Pass.Extent))
                from _ in Graph.Fourier.Generated(state.Scope, spectrum.Pass, destination)
                select destination,
            sorted: static (state, sorted) =>
                from source in state.Scope.Image(sorted.Pass.Input)
                from extent in Extent(source)
                from destination in state.Scope.Destination(state.Node, state.Output, extent)
                from _ in Graph.Sorting.Sorted(state.Scope, sorted.Pass.Order, source, destination)
                select destination,
            palettized: static (state, palettized) =>
                from source in state.Scope.Image(palettized.Input)
                from extent in Extent(source)
                from destination in state.Scope.Destination(state.Node, state.Output, extent)
                from _ in CoreImage.Filters.Palettized(state.Scope, palettized.Palette, palettized.Dither, source, destination)
                select destination,
            glyphs: static (state, glyphs) =>
                from destination in state.Scope.Destination(state.Node, state.Output, glyphs.Extent)
                from _ in CoreImage.Filters.Glyphs(state.Scope, glyphs.Field, destination)
                select destination,
            denoised: static (state, denoised) =>
                from source in state.Scope.Image(denoised.Pass.Input)
                from extent in Extent(source)
                from destination in state.Scope.Destination(state.Node, state.Output, extent)
                from _ in Denoising.Denoise.Denoised(state.Scope, denoised.Pass, source, destination)
                select destination);

    private MPSImage Recorded(UInt128 digest, MPSImage image, int stage) {
        encoded = encoded.AddOrUpdate(digest, image);
        recording.Signal(stage);
        return image;
    }

    // --- [READ_COUNTS]

    private Seq<(MPSTemporaryImage Image, nuint Count)> Pin(Seq<MPSImage> inputs) {
        Seq<(MPSTemporaryImage Image, nuint Count)> counts = toSeq(inputs.OfType<MPSTemporaryImage>()).Distinct().Map(static image => (Image: image, Count: image.ReadCount)).Strict();
        counts.Iter(static entry => entry.Image.ReadCount = Pinned);
        held = counts.Map(static entry => entry.Image).Strict();
        return counts;
    }

    private Unit Release(Seq<(MPSTemporaryImage Image, nuint Count)> counts) {
        held = [];
        return counts.Iter(static entry => entry.Image.ReadCount = entry.Count - 1);
    }

    private Unit Read(MPSImage image) {
        if (image is MPSTemporaryImage temporary && !held.Exists(pinned => ReferenceEquals(pinned, temporary)) && temporary.ReadCount > 0)
            temporary.ReadCount -= 1;
        return unit;
    }

    // --- [DESTINATIONS]

    private IO<MPSImage> Destination(Node node, Option<Output> output, PixelExtent extent) => Destination(node, output, new Graph.TensorImage(extent, 4));

    private IO<MPSImage> Destination(Node node, Option<Output> output, Graph.TensorImage shape) =>
        output.Match(
            Some: root => root.Switch((Scope: this, Node: node, Shape: shape),
                frame: static (state, frame) => Matched(frame.Target, state.Shape.Extent),
                readBack: static (state, _) => state.Scope.Leased(state.Node, state.Shape)),
            None: () => node.Constant ? Leased(node, shape) : Temporary(shape.Extent, node.Readers, shape.Channels).Map(static image => (MPSImage)image));

    private IO<MPSImage> Leased(Node node, Graph.TensorImage shape) =>
        IO.lift(() => Encoder.Textures.Persistent(shape.Extent, shape.Channels).Map(texture => lease.Made(TextureKey.Pass(node.Digest), texture))).Bind(static texture => texture.Wrap());

    private static IO<MPSImage> Matched(MPSImage target, PixelExtent extent) =>
        target.Colored.Bind(bound => IO.lift(Fault.Unless(bound == extent, MetalReason.Mismatch, (bound, extent)).Map(_ => target)));

    private IO<MPSImage> Bound(Option<IMTLTexture> texture, object subject, Option<Output> output) =>
        IO.lift(texture.ToFin(Fault.Of(MetalReason.Missing, subject))).Bind(found => Placed(found, output));

    private IO<MPSImage> Placed(IMTLTexture texture, Option<Output> output) =>
        texture.Wrap().Bind(image => output.Bind(static root => root.Switch<Option<MPSImage>>(frame: static frame => frame.Target, readBack: static _ => None)).Match(
            Some: target => image.Colored.Bind(extent => Matched(target, extent)).Bind(_ => IO.lift(() => Copied(image, target))),
            None: () => IO.pure(image)));

    private MPSImage Copied(MPSImage source, MPSImage target) {
        using IMTLBlitCommandEncoder blit = Buffer.BlitCommandEncoder;
        blit.CopyFromTexture(source.Texture, 0, 0, new MTLOrigin(0, 0, 0), new MTLSize((nint)source.Width, (nint)source.Height, 1), target.Texture, 0, 0, new MTLOrigin(0, 0, 0));
        blit.EndEncoding();
        return target;
    }

    private static IO<PixelExtent> Extent(MPSImage image) => IO.lift(PixelExtent.Validated((int)image.Width, (int)image.Height));

    // --- [TEXTURES]

    private IO<IMTLTexture> Content(TextureKey key, IO<IMTLTexture> made) =>
        IO.lift(() => lease.Found(key)).Bind(found => found.Match(Some: static texture => IO.pure(texture), None: () => made.Map(texture => lease.Made(key, texture))));

    private IO<IMTLTexture> Uploaded(UInt128 digest, ImageSource source) =>
        Content(TextureKey.Pass(digest), source.Switch(Encoder.Textures,
            frame: static (textures, held) => IO.lift(() => textures.Uploaded(held.Data)),
            file: static (textures, file) => ImageIO.Decoding.Read(file.Path, file.Layer).Bind(decoded => IO.lift(textures.Uploaded(decoded)))));

    private IO<Seq<(int Offset, MPSImage Image)>> Handles(Seq<Binding> bindings) => bindings.TraverseM(binding => Handle(binding.Source).Map(image => (binding.Offset, image))).As();

    private IO<MPSImage> Handle(Table source) =>
        source.Switch(this,
            pass: static (scope, held) => scope.Image(held.Source),
            texels: static (scope, texels) => scope.Content(new TextureKey(typeof(Table.Texels), Textures.Digest(texels)), IO.lift(() => scope.Encoder.Textures.Uploaded(texels))).Bind(static texture => texture.Wrap()),
            lattice: static (scope, lattice) => scope.Content(new TextureKey(typeof(Table.Lattice), Textures.Digest(lattice)), IO.lift(() => scope.Encoder.Textures.Uploaded(lattice))).Bind(static texture => texture.Wrap()),
            curve: static (scope, curve) => scope.Content(new TextureKey(typeof(Table.Curve), Textures.Digest(curve)), IO.lift(() => scope.Encoder.Textures.Uploaded(curve))).Bind(static texture => texture.Wrap()));

    // --- [ENCODING]

    private const int InlineParameterLimit = 4096;

    private IO<Unit> Dispatched(Option<UInt128> node, IMTLComputePipelineState pipeline, Call call, MPSImage destination, Seq<MPSImage> textures) =>
        (from pieces in IO.lift(Pieces(pipeline, call, destination))
         from handles in Handles(call.Parameters.Bindings)
         let length = (int.Max(call.Parameters.Bytes.Length, Parameters.Span) + Parameters.Span - 1) / Parameters.Span * Parameters.Span
         from _ in length <= InlineParameterLimit
             ? IO.lift(() => IssuedInline(call.Function, node, pipeline, pieces, destination, textures, call.Parameters.Bytes, length, handles))
             : from arguments in use(IO.lift(() => Arguments(call.Parameters.Bytes, length, handles)))
               from issued in IO.lift(() => Issued(call.Function, node, pipeline, pieces, destination, textures, arguments, handles))
               select issued
         select unit).Bracket();

    private static Fin<Seq<(ImmutableArray<byte> Bound, MTLSize Grid, MTLSize Group, long Taps)>> Pieces(IMTLComputePipelineState pipeline, Call call, MPSImage destination) =>
        new MTLSize((nint)pipeline.ThreadExecutionWidth, (nint)(pipeline.MaxTotalThreadsPerThreadgroup / pipeline.ThreadExecutionWidth), 1) switch {
            var group => call.Wavefront.Match(
                Some: lag => CommandSegments.Windows(destination.Width, destination.Height, lag, call.Taps).Map(windows => windows.Map(window => (
                    Bound: Parameters.Of(window.Steps).Bytes, Grid: new MTLSize(nint.Min(group.Width, (nint)destination.Width), nint.Min(group.Height, (nint)destination.Height), 1), Group: group,
                    window.Taps))),
                None: () => CommandSegments.Regions(destination.Width, destination.Height, call.Taps, group).Map(regions => regions.Map(region => (
                    Bound: Parameters.Of(new GridOrigin { X = (uint)region.Origin.X, Y = (uint)region.Origin.Y }).Bytes, Grid: region.Size, Group: group,
                    Taps: region.Size.Width * region.Size.Height * call.Taps)))),
        };

    private static void Pack(ImmutableArray<byte> parameters, Seq<(int Offset, MPSImage Image)> handles, Span<byte> target) {
        parameters.AsSpan().CopyTo(target);
        foreach ((int offset, MPSImage image) in handles)
            BinaryPrimitives.WriteUInt64LittleEndian(target[offset..], image.Texture.GpuResourceId.Impl);
    }

    private Fin<IMTLBuffer> Arguments(ImmutableArray<byte> parameters, int length, Seq<(int Offset, MPSImage Image)> handles) {
        using SpanOwner<byte> bytes = SpanOwner<byte>.Allocate(length, AllocationMode.Clear);
        Pack(parameters, handles, bytes.Span);
        fixed (byte* start = bytes.Span)
            return Optional(Encoder.Device.CreateBuffer((nint)start, (nuint)length, MTLResourceOptions.StorageModeShared)).ToFin(Fault.Of(MetalReason.Refused, length));
    }

    private Unit IssuedInline(
        string name, Option<UInt128> node, IMTLComputePipelineState pipeline, Seq<(ImmutableArray<byte> Bound, MTLSize Grid, MTLSize Group, long Taps)> pieces, MPSImage destination,
        Seq<MPSImage> textures, ImmutableArray<byte> parameters, int length, Seq<(int Offset, MPSImage Image)> handles) {
        using SpanOwner<byte> bytes = SpanOwner<byte>.Allocate(length, AllocationMode.Clear);
        Pack(parameters, handles, bytes.Span);
        fixed (byte* start = bytes.Span) {
            nint address = (nint)start;
            return EncodePieces(name, node, pipeline, pieces, destination, textures, handles, pass => pass.SetBytes(address, (nuint)length, 0));
        }
    }

    private Unit Issued(
        string name, Option<UInt128> node, IMTLComputePipelineState pipeline, Seq<(ImmutableArray<byte> Bound, MTLSize Grid, MTLSize Group, long Taps)> pieces, MPSImage destination,
        Seq<MPSImage> textures, IMTLBuffer arguments, Seq<(int Offset, MPSImage Image)> handles) =>
        EncodePieces(name, node, pipeline, pieces, destination, textures, handles, pass => pass.SetBuffer(arguments, 0, 0));

    private Unit EncodePieces(
        string name, Option<UInt128> node, IMTLComputePipelineState pipeline, Seq<(ImmutableArray<byte> Bound, MTLSize Grid, MTLSize Group, long Taps)> pieces, MPSImage destination,
        Seq<MPSImage> textures, Seq<(int Offset, MPSImage Image)> handles, Action<IMTLComputeCommandEncoder> bindParameters) {
        foreach ((int index, (ImmutableArray<byte> Bound, MTLSize Grid, MTLSize Group, long Taps) piece) in pieces.Index()) {
            ignore(Buffer.Spent(piece.Taps));
            using IMTLComputeCommandEncoder pass = recording.Pass(name, node, opens: index is 0, closes: index == pieces.Count - 1);
            pass.SetComputePipelineState(pipeline);
            pass.SetTexture(destination.Texture, 0);
            foreach ((int at, MPSImage image) in textures.Index())
                pass.SetTexture(image.Texture, (nuint)(at + 1));
            bindParameters(pass);
            fixed (byte* bound = piece.Bound.AsSpan())
                pass.SetBytes((nint)bound, (nuint)piece.Bound.Length, 1);
            foreach ((int _, MPSImage image) in handles)
                pass.UseResource(image.Texture, MTLResourceUsage.Read);
            pass.DispatchThreads(piece.Grid, piece.Group);
            pass.EndEncoding();
        }
        foreach (MPSImage image in (textures + handles.Map(static handle => handle.Image)).Distinct())
            Read(image);
        return unit;
    }
}
