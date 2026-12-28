using System.Drawing;
using Metal;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Frames;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record FrameTextures(IMTLTexture Read, IMTLTexture Write, FrozenDictionary<GuideRole, IMTLTexture> Guides) {
    public Option<UInt128> Content { get; init; }
    public Option<Rectangle> Region { get; init; }
    public GpuPace Pace { get; init; } = GpuPace.Default;
    public FrozenDictionary<GuideRole, UInt128> GuideContents { get; init; } = FrozenDictionary<GuideRole, UInt128>.Empty;

    internal bool Writable(IMTLDevice device)
        => (Write.Drawn ? Write.Supports(device, MTLTextureUsage.RenderTarget)
                : Write.Supports(device, MTLTextureUsage.ShaderWrite) && CommandStream.PresentationFormat(Write.PixelFormat))
            && !Guides.Values.AsIterable().Exists(guide => guide.SharesStorage(Write)) && !Read.SharesStorage(Write);

    internal Option<(IMTLTexture Texture, Option<UInt128> Stamp)> Bound(Work.Supplied work)
        => work.Role.Match(
            Some: role => Optional(Guides.GetValueOrDefault(role)).Map(texture =>
                (texture, GuideContents.TryGetValue(role, out UInt128 digest) ? Some(digest) : Option<UInt128>.None)),
            None: () => Some((Read, Content)));
}

public sealed record FramePixels(PixelExtent Extent) {
    public Option<PixelFrame> Frame { get; init; }
    public HashMap<GuideRole, PixelFrame> Guides { get; init; }
    public GpuPace Pace { get; init; } = GpuPace.Default;

    public static implicit operator FramePixels(PixelExtent extent) => new(extent);

    public static implicit operator FramePixels(PixelFrame frame) => new(frame.Extent) { Frame = frame };
}
