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

    internal Fin<FrameTexture> Kept(CommandResources resources)
        => this is TextureLease lease ? lease.Retain().ToFin(Fault.Of(MetalReason.Missing, lease.Shape)).Map(held => new FrameTexture(resources.Hold(held))) : this;
}

public record FrameOrder {
    public WorkPace Pace { get; init; } = WorkPace.Frame;
    public Option<IMTL4CommandQueue> Queue { get; init; }
    public Seq<(IMTLSharedEvent Event, ulong Value)> Waits { get; init; }
    public Seq<(IMTLSharedEvent Event, ulong Value)> Signals { get; init; }
    public Option<TemporalHistory> History { get; init; }
    public bool Reset { get; init; }

    internal Option<FrameTextures> Textures => Optional(this as FrameTextures);
    internal FrameOrder Apart => this with { Queue = None, Waits = [], Signals = [], History = None };

    internal Unit Raised()
        => CommandResources.Released([], Signals.Map<Action>(static signal => () => {
            if (signal.Event.SignaledValue < signal.Value)
                signal.Event.SignaledValue = signal.Value;
        }));
}

public sealed record FrameTextures(FrameTexture Read, FrameTexture Write, FrozenDictionary<PlaneRole, FrameTexture> Guides) : FrameOrder {
    public Option<Rectangle> Region { get; init; }
    public bool Settled { get; init; }

    internal bool Writable(IMTLDevice device) {
        IMTLTexture target = Write.Texture;
        return target.Writable(device) && !Read.Texture.SharesMemory(target) && !Guides.Values.AsIterable().Exists(guide => guide.Texture.SharesMemory(target));
    }

    internal Option<FrameTexture> Bound(Work.Supplied work)
        => work.Role.Match(
            Some: role => Guides.TryGetValue(role, out FrameTexture guide) ? Some(guide) : None,
            None: () => Some(Read));

    internal Fin<FrameTextures> Kept(CommandResources resources)
        => from read in Read.Kept(resources)
           from write in Write.Kept(resources)
           from guides in Guides.Values.AsIterable().Exists(static plane => plane is TextureLease)
               ? toSeq(Guides).Traverse(row => row.Value.Kept(resources).Map(held => (row.Key, Value: held))).As()
                    .Map(held => held.ToFrozenDictionary(static row => row.Key, static row => row.Value, Guides.Comparer))
               : Guides
           select this with { Read = read, Write = write, Guides = guides };
}
