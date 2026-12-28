using System.ComponentModel;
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

[Description("Texture a frame reads or writes. A lease is held until the GPU ends and can state what it holds, so pictures made from it are kept for reuse. A plain texture is its caller's to keep")]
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

public sealed record FrameTextures(FrameTexture Read, FrameTexture Write, FrozenDictionary<PlaneRole, FrameTexture> Guides) {
    public Option<Rectangle> Region { get; init; }

    [Description("A frame goes ahead of other work. State another pace for a render nobody is watching, such as one that goes to a file")]
    public WorkPace Pace { get; init; } = WorkPace.Frame;

    [Description("Whether the textures already hold their pictures. One that does not state its content is then read where that finds work kept from an earlier frame")]
    public bool Settled { get; init; }

    [Description("Values other queues or devices reach before the GPU starts this frame. The frames submitted after it on the same GPU wait with it")]
    public Seq<(IMTLSharedEvent Event, ulong Value)> Waits { get; init; }

    [Description("Values the frame reaches when it ends, also where it fails or is refused, so nobody waits for it in vain")]
    public Seq<(IMTLSharedEvent Event, ulong Value)> Signals { get; init; }

    [Description("Frames before this one, for steps that gather light or motion over time. Without it those steps start afresh")]
    public Option<TemporalHistory> History { get; init; }

    [Description("Whether the frames before show something else, as at a cut")]
    public bool Reset { get; init; }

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

    internal Unit Raised() => Signals.Filter(static signal => signal.Event.SignaledValue < signal.Value).Iter(static signal => signal.Event.SignaledValue = signal.Value);

    internal Fin<Unit> Kept(CommandResources resources)
        => (Seq(Read, Write) + toSeq(Guides.Values)).Traverse(texture => texture.Kept(resources)).As().Map(static _ => unit);
}
