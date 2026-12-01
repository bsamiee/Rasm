using System.Buffers.Binary;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using Foundation;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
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
    public static readonly MetalReason Missing = new("not available");
    public static readonly MetalReason Refused = new("refused by Metal");
    public static readonly MetalReason Mismatch = new("mismatched extent");
    public static readonly MetalReason Oversize = new("past the device's texture limit");
    public static readonly MetalReason Failed = new("failed on the GPU");
    public static readonly MetalReason Overflow = new("past the stack its kernel holds");

    public string Message { get; }
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class PassEncoder {
    private const int ShaperSide = 256;

    private static readonly AtomHashMap<ulong, PassEncoder> Encoders = AtomHashMap<ulong, PassEncoder>();

    private PassEncoder(IMTLDevice device, IMTLCommandQueue queue) =>
        (Device, Queue, Programs, Textures, Timings) = (device, queue, new Programs(device), new Textures(device), new Timings(device));

    public IMTLDevice Device { get; }
    public IMTLCommandQueue Queue { get; }
    internal Programs Programs { get; }
    internal Textures Textures { get; }
    internal Timings Timings { get; }

    // --- [FRAMES]

    public static IO<PassEncoder> For(IMTLDevice device) =>
        IO.lift(() => Encoders.Find(device.RegistryId).Match(
            Some: static encoder => encoder,
            None: () => Optional(device.CreateCommandQueue()).ToFin(Fault.Of(MetalReason.Refused, device.Name)).Map(queue => Encoders.FindOrAdd(device.RegistryId, new PassEncoder(device, queue)))));

    public IO<MPSCommandBuffer> Encode(PixelPass pass, FrameTextures frame, Reporting reporting) =>
        from buffer in Opened()
        from _ in Encoded(buffer, Some(frame), pass, new Output.Frame(new MPSImage(frame.Write, 4)), reporting)
        select (MPSCommandBuffer)buffer;

    private IO<CommandSegments> Opened() =>
        IO.lift(() => Optional(Queue.CommandBuffer()).ToFin(Fault.Of(MetalReason.Refused, Device.Name)).Map(first => new CommandSegments(first, new TextureLease(Textures))));

    private IO<MPSImage> Encoded(CommandSegments buffer, Option<FrameTextures> frame, PixelPass pass, Output output, Reporting reporting) =>
        (from graph in IO.lift(() => new PassGraph(Contents))
         from nodes in IO.lift(() => Plan.Of(graph, pass, buffer.Lease.Constant))
         from recording in IO.lift(() => Timings.Begin(reporting, Calls.Named(output), nodes.Count, output.Switch(nodes.Count, frame: static (_, frame) => (int)frame.Target.Height, readBack: static (stages, _) => stages)))
         let scope = new CommandScope(this, buffer, frame, recording, graph)
         from root in scope.Encoded(nodes, output).Bracket().MapFail(recording.Abandon)
         from joined in IO.lift(buffer.Joined().MapFail(recording.Abandon))
         from _ in IO.lift(() => scope.Finished(nodes))
         select root).MapFail(buffer.Abandoned);

    private static UInt128 Contents(ImageSource source) =>
        source.Switch(
            frame: static held => Textures.Digest(held.Data),
            file: static file => Textures.Digest(file, File.GetLastWriteTimeUtc(file.Path)));

    // --- [READ_BACKS]

    public static IO<PixelFrame> Rendered(PixelPass pass, PixelExtent extent, Reporting reporting) =>
        from read in ReadBack(pass, reporting)
        from frame in IO.lift(Fault.Unless(read.Extent == extent, MetalReason.Mismatch, (read.Extent, extent))
            .Map(_ => new PixelFrame(default, extent, extent, block => read.Texels.Span.CopyTo(MemoryMarshal.Cast<float, Vector4>(block)))))
        select frame;

    public static IO<MeasuredValue> Measure(PixelPass pass, Measurement measurement, Reporting reporting) =>
        from read in ReadBack(new PixelPass.Measured(pass, measurement), reporting)
        from value in IO.lift(PerformanceShaders.Statistics.Read(measurement, read.Texels.AsMemory2D(read.Extent.Height, read.Extent.Width)))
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
        from device in IO.lift(() => Optional(MTLDevice.SystemDefault).ToFin(Fault.Of(MetalReason.Missing, nameof(MTLDevice.SystemDefault))))
        from encoder in For(device)
        from buffer in encoder.Opened()
        from read in (from root in encoder.Encoded(buffer, None, pass, new Output.ReadBack(), reporting)
                      from extent in root.Colored
                      from shared in IO.lift(Optional(encoder.Device.CreateBuffer((nuint)extent.Width * (nuint)extent.Height * (nuint)Unsafe.SizeOf<Vector4>(), MTLResourceOptions.StorageModeShared)).ToFin(Fault.Of(MetalReason.Refused, extent)))
                      from texels in IO.lift(Committed(buffer, root, shared, extent))
                      select (Extent: extent, Texels: texels)).MapFail(buffer.Abandoned)
        select read;

    private static unsafe Fin<ReadOnlyMemory<Vector4>> Committed(MPSCommandBuffer buffer, MPSImage root, IMTLBuffer shared, PixelExtent extent) {
        IMTLBlitCommandEncoder blit = buffer.BlitCommandEncoder;
        blit.CopyFromTexture(root.Texture, 0, 0, new MTLOrigin(0, 0, 0), new MTLSize(extent.Width, extent.Height, 1), shared, 0, (nuint)(extent.Width * sizeof(Vector4)), (nuint)extent.Width * (nuint)extent.Height * (nuint)sizeof(Vector4));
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
}

internal sealed class CommandSegments(IMTLCommandBuffer first, TextureLease lease) : MPSCommandBuffer(first) {
    private const long SegmentTaps = 1L << 30;

    private readonly Atom<Seq<IMTLCommandBuffer>> committed = Atom(Seq<IMTLCommandBuffer>());
    private long spent;

    internal TextureLease Lease { get; } = lease;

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

    internal static Seq<MTLRegion> Regions(nuint width, nuint height, long taps, MTLSize group) {
        long texels = long.Max(SegmentTaps / long.Max(taps, 1L), group.Width * group.Height);
        nint wide = nint.Min((nint)width, nint.Max(group.Width, (nint)double.Sqrt(texels) / group.Width * group.Width));
        nint tall = nint.Min((nint)height, nint.Max(group.Height, (nint)(texels / wide) / group.Height * group.Height));
        return toSeq(Range(0, (int)(((nint)height + tall - 1) / tall))).Bind(row => toSeq(Range(0, (int)(((nint)width + wide - 1) / wide))).Map(column =>
            MTLRegion.Create2D(column * wide, row * tall, nint.Min(wide, (nint)width - (column * wide)), nint.Min(tall, (nint)height - (row * tall)))));
    }

    internal Fin<Unit> Joined() {
        Seq<IMTLCommandBuffer> segments = committed.Value;
        segments.Iter(static segment => segment.WaitUntilCompleted());
        return segments.Find(static segment => segment.Status is not MTLCommandBufferStatus.Completed).Match<Fin<Unit>>(Some: static failed => Refused(failed), None: static () => unit);
    }

    internal Error Abandoned(Error error) {
        ignore(Joined());
        ignore(Lease.Dropped(joined: true));
        return error;
    }

    protected override void Dispose(bool disposing) {
        if (disposing)
            ignore(Joined());
        ignore(Lease.Dropped(joined: disposing));
        base.Dispose(disposing);
    }

    internal static Fault<MetalReason> Refused(IMTLCommandBuffer buffer) =>
        Fault.Of(MetalReason.Failed, buffer.Status, inner: Optional(buffer.Error).Map(static error => Error.New(new NSErrorException(error))));
}

internal sealed class CommandScope {
    private const int Pinned = int.MaxValue;

    private readonly PassEncoder encoder;
    private readonly Option<FrameTextures> frame;
    private readonly Timings.Recording recording;
    private readonly PassGraph graph;
    private HashMap<UInt128, MPSImage> encoded = [];
    private readonly TextureLease lease;
    private Seq<MPSTemporaryImage> held = [];

    internal CommandScope(PassEncoder encoder, CommandSegments buffer, Option<FrameTextures> frame, Timings.Recording recording, PassGraph graph) =>
        (this.encoder, Buffer, this.frame, this.recording, this.graph, lease) = (encoder, buffer, frame, recording, graph, buffer.Lease);

    public IMTLDevice Device => encoder.Device;
    public CommandSegments Buffer { get; }

    // --- [IMAGES]

    public IO<MPSImage> Image(PixelPass pass) => IO.lift(() => encoded.Find(graph.Digest(pass)).ToFin(Fault.Of(MetalReason.Missing, Calls.Named(pass))));

    public IO<MPSTemporaryImage> Temporary(PixelExtent extent, int readers, int channels) =>
        use(IO.lift(Textures.Bounded(extent)).Map(bounded => Textures.Temporary(Buffer, bounded, readers, channels)), static image => ignore(image.Free()));

    public IO<Unit> Dispatch(Call call, MPSImage destination, Seq<MPSImage> inputs) =>
        encoder.Programs.Kernel(call.Library, call.Function).Bind(pipeline => Dispatched(call.Function, None, pipeline, call.Terms, call.Taps, destination, inputs));

    // --- [NODES]

    internal IO<MPSImage> Encoded(Seq<Node> nodes, Output output) =>
        toSeq(nodes.Index()).Fold(
            IO.pure(Option<MPSImage>.None),
            (prior, entry) => prior.Bind(_ => Encoded(entry.Item, entry.Index, entry.Index == nodes.Count - 1 ? Some(output) : None, entry.Item.Inputs.Map(input => encoded[input])).Map(static image => Some(image))))
            .Bind(static root => IO.lift(root.ToFin(Fault.Of(MetalReason.Missing, nameof(Plan)))));

    internal Unit Finished(Seq<Node> nodes) {
        TextureLease leased = lease;
        Buffer.AddScheduledHandler(_ => leased.Began());
        return recording.Finish(Buffer, nodes, done => leased.Completed(done.Status is MTLCommandBufferStatus.Completed));
    }

    private IO<MPSImage> Encoded(Node node, int stage, Option<Output> output, Seq<MPSImage> inputs) =>
        from counts in IO.lift(() => Pin(inputs))
        from image in Encoded(node, output)
        from _ in IO.lift(() => Release(counts))
        from placed in IO.lift(() => Recorded(node.Digest, image, stage))
        select placed;

    private IO<MPSImage> Encoded(Node node, Option<Output> output) =>
        node.Work.Switch(
            frame: _ => Bound(frame.Map(static bound => new MPSImage(bound.Read, 4)), nameof(Work.Frame), output),
            guide: guide => Bound(frame.Bind(bound => bound.Guides.TryGetValue(guide.Role, out IMTLTexture? texture) ? Some(texture) : None).Map(static texture => new MPSImage(texture, texture.PixelFormat is MTLPixelFormat.R32Float ? 1u : 4u)), guide.Role, output),
            data: data => Uploaded(data.Source).Bind(texture => Placed(new MPSImage(texture, 4), output)),
            cached: cached => Placed(new MPSImage(cached.Texture, 4 * cached.Texture.ArrayLength), output),
            program: program =>
                from source in Image(program.Source)
                from extent in Extent(source)
                from destination in Destination(node, output, extent)
                from pipeline in encoder.Programs.Run(program.Steps.Map(static step => step.Function))
                from _ in Dispatched(
                    string.Join(' ', program.Steps.Map(static step => step.Function)), Some(node.Digest), pipeline, program.Steps.Fold(Terms.Empty, static (terms, step) => terms.Record(step.Terms)), 1L,
                    destination, [source])
                select destination,
            kernel: kernel =>
                from textures in kernel.Textures.TraverseM(pass => Image(pass)).As()
                from extent in kernel.Extent.Match(Some: static stated => IO.pure(stated), None: () => Extent(textures[0]))
                from destination in Destination(node, output, extent)
                from pipeline in encoder.Programs.Kernel(kernel.Call.Library, kernel.Call.Function)
                from _ in Dispatched(kernel.Call.Function, Some(node.Digest), pipeline, kernel.Call.Terms, kernel.Call.Taps, destination, textures)
                select destination,
            filtered: filtered =>
                from source in Image(filtered.Pass.Input)
                from extent in Extent(source)
                from destination in Destination(node, output, PerformanceShaders.Filters.Extent(filtered.Pass.Filter, extent))
                from _ in PerformanceShaders.Filters.Encode(this, filtered.Pass.Filter, source, destination)
                select destination,
            measured: measured =>
                from source in Image(measured.Input)
                from extent in Extent(source)
                from destination in Destination(node, output, PerformanceShaders.Statistics.Extent(measured.Measurement, extent))
                from _ in PerformanceShaders.Statistics.Encode(this, measured.Measurement, source, destination)
                select destination,
            convolved: convolved =>
                from source in Image(convolved.Pass.Input)
                from spread in Image(convolved.Pass.Spread)
                from extent in Extent(source)
                from destination in Destination(node, output, extent)
                from _ in Graph.Fourier.Convolved(this, source, spread, convolved.Pass, destination)
                select destination,
            spectrum: spectrum =>
                from destination in Destination(node, output, Graph.Fourier.Layout(spectrum.Pass.Extent))
                from _ in Graph.Fourier.Generated(this, spectrum.Pass, destination)
                select destination,
            sorted: sorted =>
                from source in Image(sorted.Pass.Input)
                from extent in Extent(source)
                from destination in Destination(node, output, extent)
                from _ in Graph.Sorting.Sorted(this, sorted.Pass.Order, source, destination)
                select destination,
            palettized: palettized =>
                from source in Image(palettized.Input)
                from extent in Extent(source)
                from destination in Destination(node, output, extent)
                from _ in CoreImage.Filters.Palettized(this, palettized.Palette, palettized.Dither, source, destination)
                select destination,
            glyphs: glyphs =>
                from destination in Destination(node, output, glyphs.Extent)
                from _ in CoreImage.Filters.Glyphs(this, glyphs.Field, destination)
                select destination,
            denoised: denoised =>
                from source in Image(denoised.Pass.Input)
                from extent in Extent(source)
                from destination in Destination(node, output, extent)
                from _ in Denoising.Denoise.Denoised(this, denoised.Pass, source, destination)
                select destination);

    private MPSImage Recorded(UInt128 digest, MPSImage image, int stage) {
        encoded = encoded.AddOrUpdate(digest, image);
        recording.Signal(Buffer, stage);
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
            Some: root => root.Switch((Scope: this, Shape: shape),
                frame: static (state, frame) => state.Scope.Matched(frame.Target, state.Shape.Extent),
                readBack: static (state, _) => state.Scope.Persisted(state.Shape)),
            None: () => Allocated(node, shape));

    private IO<MPSImage> Allocated(Node node, Graph.TensorImage shape) =>
        node.Constant
            ? Persisted(shape).Bind(image => IO.lift(() => lease.Made(TextureKey.Pass(node.Digest), image.Texture)).Map(_ => image))
            : Temporary(shape.Extent, node.Readers, shape.Channels).Map(static image => (MPSImage)image);

    private IO<MPSImage> Persisted(Graph.TensorImage shape) =>
        IO.lift(() => encoder.Textures.Persistent(shape.Extent, shape.Channels).Map(texture => new MPSImage(texture, (nuint)shape.Channels)));

    private static IO<MPSImage> Matched(MPSImage target, PixelExtent extent) =>
        target.Colored.Bind(bound => IO.lift(Fault.Unless(bound == extent, MetalReason.Mismatch, (bound, extent)).Map(_ => target)));

    private IO<MPSImage> Bound(Option<MPSImage> image, object subject, Option<Output> output) =>
        IO.lift(image.ToFin(Fault.Of(MetalReason.Missing, subject))).Bind(found => Placed(found, output));

    private IO<MPSImage> Placed(MPSImage image, Option<Output> output) =>
        output.Bind(static root => root.Switch<Option<MPSImage>>(frame: static frame => frame.Target, readBack: static _ => None)).Match(
            Some: target => image.Colored.Bind(extent => Matched(target, extent)).Bind(_ => IO.lift(() => Copied(image, target))),
            None: () => IO.pure(image));

    private MPSImage Copied(MPSImage source, MPSImage target) {
        IMTLBlitCommandEncoder blit = Buffer.BlitCommandEncoder;
        blit.CopyFromTexture(source.Texture, 0, 0, new MTLOrigin(0, 0, 0), new MTLSize((nint)source.Width, (nint)source.Height, 1), target.Texture, 0, 0, new MTLOrigin(0, 0, 0));
        blit.EndEncoding();
        return target;
    }

    private static IO<PixelExtent> Extent(MPSImage image) => IO.lift(PixelExtent.Validated((int)image.Width, (int)image.Height));

    // --- [TEXTURES]

    private IO<IMTLTexture> Content(TextureKey key, IO<IMTLTexture> made) =>
        IO.lift(() => lease.Found(key)).Bind(found => found.Match(Some: static texture => IO.pure(texture), None: () => made.Map(texture => lease.Made(key, texture))));

    private IO<IMTLTexture> Uploaded(ImageSource source) =>
        source.Switch(
            frame: held => Content(new TextureKey(typeof(ImageSource.Frame), Textures.Digest(held.Data)), IO.lift(() => encoder.Textures.Uploaded(held.Data))),
            file: file =>
                from written in IO.lift(() => File.GetLastWriteTimeUtc(file.Path))
                from texture in Content(new TextureKey(typeof(ImageSource.File), Textures.Digest(file, written)), Decoded(file).Bind(decoded => IO.lift(encoder.Textures.Uploaded(decoded))))
                select texture);

    private IO<PixelFrame> Decoded(ImageSource.File file) =>
        ImageFile.Read(file.Path, file.Layer)
        | @catch(static error => error.Filter<Fault<ImagingReason>>().Head is Fault<ImagingReason> fault && fault.Reason == ImagingReason.UnknownFormat, _ => ImageIO.Decoding.Decoded(file));

    private IO<Seq<(int Offset, MPSImage Image)>> Handles(Seq<Binding> bindings) => bindings.TraverseM(binding => Handle(binding.Source).Map(image => (binding.Offset, image))).As();

    private IO<MPSImage> Handle(Table source) =>
        source.Switch(
            pass: held => Image(held.Source),
            texels: texels => Content(new TextureKey(typeof(Table.Texels), Textures.Digest(texels)), IO.lift(() => encoder.Textures.Uploaded(texels))).Map(static texture => new MPSImage(texture, 4)),
            lattice: lattice => Content(new TextureKey(typeof(Table.Lattice), Textures.Digest(lattice)), IO.lift(() => encoder.Textures.Uploaded(lattice))).Map(static texture => new MPSImage(texture, 4)),
            curve: curve => Content(new TextureKey(typeof(Table.Curve), Textures.Digest(curve)), IO.lift(() => encoder.Textures.Uploaded(curve))).Map(static texture => new MPSImage(texture, 4)));

    // --- [ENCODING]

    private IO<Unit> Dispatched(string name, Option<UInt128> node, IMTLComputePipelineState pipeline, Terms terms, long taps, MPSImage destination, Seq<MPSImage> textures) =>
        from handles in Handles(terms.Bindings)
        from arguments in IO.lift(() => Arguments(terms.Bytes, handles))
        from _ in IO.lift(() => Issued(name, node, pipeline, taps, destination, textures, arguments, handles))
        select unit;

    private unsafe Fin<IMTLBuffer> Arguments(ImmutableArray<byte> terms, Seq<(int Offset, MPSImage Image)> handles) {
        byte[] bytes = new byte[(int.Max(terms.Length, Terms.Span) + Terms.Span - 1) / Terms.Span * Terms.Span];
        terms.CopyTo(bytes, 0);
        foreach ((int offset, MPSImage image) in handles)
            BinaryPrimitives.WriteUInt64LittleEndian(bytes.AsSpan(offset), image.Texture.GpuResourceId.Impl);
        fixed (byte* start = bytes)
            return Optional(Device.CreateBuffer((nint)start, (nuint)bytes.Length, MTLResourceOptions.StorageModeShared)).ToFin(Fault.Of(MetalReason.Refused, bytes.Length));
    }

    private unsafe Unit Issued(
        string name, Option<UInt128> node, IMTLComputePipelineState pipeline, long taps, MPSImage destination, Seq<MPSImage> textures, IMTLBuffer arguments, Seq<(int Offset, MPSImage Image)> handles) {
        MTLSize group = new((nint)pipeline.ThreadExecutionWidth, (nint)(pipeline.MaxTotalThreadsPerThreadgroup / pipeline.ThreadExecutionWidth), 1);
        Seq<MTLRegion> regions = CommandSegments.Regions(destination.Width, destination.Height, taps, group);
        foreach ((int index, MTLRegion region) in regions.Index()) {
            GridOrigin origin = new() { X = (uint)region.Origin.X, Y = (uint)region.Origin.Y };
            ignore(Buffer.Spent(region.Size.Width * region.Size.Height * taps));
            IMTLComputeCommandEncoder pass = recording.Pass(Buffer, name, node, opens: index is 0, closes: index == regions.Count - 1);
            pass.SetComputePipelineState(pipeline);
            pass.SetTexture(destination.Texture, 0);
            foreach ((int at, MPSImage image) in textures.Index())
                pass.SetTexture(image.Texture, (nuint)(at + 1));
            pass.SetBuffer(arguments, 0, 0);
            pass.SetBytes((nint)(&origin), (nuint)sizeof(GridOrigin), 1);
            foreach ((int _, MPSImage image) in handles)
                pass.UseResource(image.Texture, MTLResourceUsage.Read);
            pass.DispatchThreads(region.Size, group);
            pass.EndEncoding();
        }
        foreach (MPSImage image in (textures + handles.Map(static handle => handle.Image)).Distinct())
            Read(image);
        return unit;
    }
}
