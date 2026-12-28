using System.Globalization;
using System.Numerics;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class ChannelNaming(string beautyLayer, Func<PlaneRole, string> guideName, string positionLayer, string inverseDepthLayer, Matrix4x4 fromZUp, Matrix4x4 viewAxes) {
    public Func<PlaneRole, string> MatteLayer { get; init; } = static role => role.ToString();

    public ExrLayer<TPixels> Beauty<TPixels>(TPixels beauty, bool alpha) where TPixels : notnull => new(beautyLayer, beauty, alpha ? ExrChannels.Rgba : ExrChannels.Rgb);

    public static ExrChannels Layout(PlaneRole role)
        => role.IsColor ? ExrChannels.Rgb
            : role == PlaneRole.Depth || role == PlaneRole.InverseDepth ? ExrChannels.Z
            : role == PlaneRole.Normal || role == PlaneRole.Position ? ExrChannels.Xyz
            : ExrChannels.V;

    public ExrLayer<Picture> Guide(PlaneRole role, Picture plane, Option<Camera> view = default)
        => new(guideName(role), role == PlaneRole.Normal
            ? new Picture.Point(plane, new ColorTransform.Affine(view.Map(camera => Matrix4x4.CreateFromQuaternion(Quaternion.Conjugate(camera.Orientation)) * viewAxes).IfNone(fromZUp)))
            : plane, Layout(role));

    public ExrLayer<Picture> Position(Picture distance, Camera camera)
        => new(positionLayer, new Picture.Positional(distance, new PositionalOperation.WorldPosition(camera, fromZUp)), ExrChannels.Xyz);

    public ExrLayer<Picture> InverseDepth(Picture distance)
        => new(inverseDepthLayer, new Picture.Positional(distance, new PositionalOperation.Reciprocal()), ExrChannels.Z);

    public Fin<Seq<ExrLayer<Picture>>> Mattes(PlaneRole role, Picture plane, Seq<(ushort Id, Option<string> Name, Vector3 Color)> identities) {
        return identities.IsEmpty ? Seq<ExrLayer<Picture>>() : Named(MatteLayer(role));

        Fin<Seq<ExrLayer<Picture>>> Named(string layer)
            => (Name: layer, Colors: toMap(identities.Map(static owner => (owner.Id, owner.Color))))
                .Cons(toSeq(identities.GroupBy(static owner => owner.Name.IfNone(() => owner.Id.ToString(CultureInfo.InvariantCulture)), StringComparer.Ordinal))
                    .Map(group => (Name: $"{layer}.{group.Key}", Colors: toMap(group.Select(static owner => (owner.Id, owner.Color))))))
                .Traverse(matte => PositionalOperation.Matte.Of(plane, matte.Colors).Map(pixels => new ExrLayer<Picture>(matte.Name, pixels, ExrChannels.Rgba))).As();
    }
}
