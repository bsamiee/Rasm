using System.Drawing;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Reconstruction;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Frames;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union FrameTexture(IMTLTexture, TextureLease) {
    public IMTLTexture Texture
        => this switch {
            IMTLTexture texture => texture,
            TextureLease lease => lease.Texture,
        };

    internal Option<UInt128> Digest => this is TextureLease lease ? lease.Digest : None;

    internal Fin<Unit> Kept(CommandResources resources)
        => this is TextureLease lease ? lease.Retain().ToFin(Fault.Of(MetalReason.Missing, lease.Shape)).Map(resources.Keep) : unit;
}

public record FrameOrder {
    public WorkPace Pace { get; init; } = WorkPace.Frame;

    public Option<IMTL4CommandQueue> Queue { get; init; }

    public Seq<(IMTLSharedEvent Event, ulong Value)> Waits { get; init; }

    public Seq<(IMTLSharedEvent Event, ulong Value)> Signals { get; init; }

    public Option<TemporalHistory> History { get; init; }

    public bool Reset { get; init; }

    private Option<(IMTL4CommandQueue Queue, IMTLSharedEvent Event)> Turn { get; init; }

    internal Option<FrameTextures> Textures => Optional(this as FrameTextures);

    internal FrameOrder Apart => this with { Queue = None, Waits = [], Signals = [], History = None };

    internal Fin<FrameOrder> Ordered(IMTLDevice device)
        => Queue.Traverse(queue => Optional(device.CreateSharedEvent()).ToFin(Fault.Of(MetalReason.Refused, nameof(Queue))).Map(turn => {
            queue.SignalEvent(turn, 1);
            return this with { Turn = Some((queue, turn)), Waits = Waits.Add((turn, 1)), Signals = Signals.Add((turn, 2)) };
        })).As().Map(ordered => ordered.IfNone(this));

    internal Unit Followed() => Turn.Iter(static turn => turn.Queue.WaitForEvent(turn.Event, 2));

    internal Unit Raised() => Signals.Filter(static signal => signal.Event.SignaledValue < signal.Value).Iter(static signal => signal.Event.SignaledValue = signal.Value);

    internal virtual Fin<Unit> Kept(CommandResources resources) => Turn.Iter(turn => resources.Keep(turn.Event));
}

public sealed record FrameTextures(FrameTexture Read, FrameTexture Write, FrozenDictionary<PlaneRole, FrameTexture> Guides) : FrameOrder {
    public Option<Rectangle> Region { get; init; }

    public bool Settled { get; init; }

    internal bool Writable(IMTLDevice device) {
        IMTLTexture target = Write.Texture;
        return (target.Drawn ? target.Supports(device, MTLTextureUsage.RenderTarget)
                : target.Supports(device, MTLTextureUsage.ShaderWrite) && CommandStream.PresentationFormat(target.PixelFormat))
            && !Guides.Values.AsIterable().Exists(guide => guide.Texture.SharesStorage(target)) && !Read.Texture.SharesStorage(target);
    }

    internal Option<FrameTexture> Bound(Work.Supplied work)
        => work.Role.Match(
            Some: role => Guides.TryGetValue(role, out FrameTexture guide) ? Some(guide) : None,
            None: () => Some(Read));

    internal override Fin<Unit> Kept(CommandResources resources)
        => (Seq(Read, Write) + toSeq(Guides.Values)).Traverse(texture => texture.Kept(resources)).As().Bind(_ => base.Kept(resources));
}
