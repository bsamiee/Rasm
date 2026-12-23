using System.Globalization;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class ChannelNaming(string beautyLayer, Func<GuideRole, string> guideName, string positionLayer, string inverseDepthLayer, Matrix4x4 fromZUp, Matrix4x4 viewAxes) {
    public Func<GuideRole, string> MatteLayer { get; init; } = static role => role.ToString();

    public ExrLayer<PixelFrame> Beauty(PixelFrame beauty, bool alpha) => new(beautyLayer, beauty, alpha ? ExrChannels.Rgba : ExrChannels.Rgb);

    public static ExrChannels Layout(GuideRole role)
        => role.Map(depth: ExrChannels.Z, normal: ExrChannels.Xyz, albedo: ExrChannels.Rgb, objectId: ExrChannels.V, materialId: ExrChannels.V);

    public ExrLayer<PixelPass> Guide(GuideRole role, PixelPass plane, Option<Camera> view = default)
        => new(guideName(role), role == GuideRole.Normal
            ? new PixelPass.Point(plane, new ColorTransform.Affine(view.Map(camera => Matrix4x4.CreateFromQuaternion(Quaternion.Conjugate(camera.Orientation)) * viewAxes).IfNone(fromZUp)))
            : plane, Layout(role));

    public ExrLayer<PixelPass> Position(PixelPass distance, Camera camera)
        => new(positionLayer, new PixelPass.Positional(distance, new PositionalOperation.WorldPosition(camera, fromZUp)), ExrChannels.Xyz);

    public ExrLayer<PixelPass> InverseDepth(PixelPass distance)
        => new(inverseDepthLayer, new PixelPass.Positional(distance, new PositionalOperation.Reciprocal()), ExrChannels.Z);

    public Fin<Seq<ExrLayer<PixelPass>>> Mattes(GuideRole role, PixelPass plane, Seq<(ushort Id, Option<string> Name, Vector3 Color)> identities) {
        return identities.IsEmpty ? Seq<ExrLayer<PixelPass>>() : Named(MatteLayer(role));

        Fin<Seq<ExrLayer<PixelPass>>> Named(string layer)
            => (Name: layer, Colors: toMap(identities.Map(static owner => (owner.Id, owner.Color))))
                .Cons(toSeq(identities.GroupBy(static owner => owner.Name.IfNone(() => owner.Id.ToString(CultureInfo.InvariantCulture)), StringComparer.Ordinal))
                    .Map(group => (Name: $"{layer}.{group.Key}", Colors: toMap(group.Select(static owner => (owner.Id, owner.Color))))))
                .Traverse(matte => PositionalOperation.Matte.Of(plane, matte.Colors).Map(pixels => new ExrLayer<PixelPass>(matte.Name, pixels, ExrChannels.Rgba))).As();
    }
}
