using Rasm.Metal.Materials;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Materials;

public sealed record MaterialFinish(MaterialDesign Design) {
    internal (Option<MaterialDesign> Previous, Option<string> Shaders, Option<string> Origin) Reading { get; init; }

    public double Scale { get; init; } = 1d;
    public double Across { get; init; }
    public double Up { get; init; }
    public double Rotation { get; init; }
    public int MappingChannel { get; init; }
    public bool Displacement { get; init; }

    public UnitsNet.Length Width => Design.Width * Scale;

    public bool IsMapped => MappingChannel > 0;

    internal TextureProjection Projection => MappingChannel switch {
        > 0 => new TextureProjection.Mapped(MappingChannel, TextureWrapType.Repeating) {
            Repeat = new Vector3d(1d / Scale, 1d / Scale, 1d), Offset = new Vector3d(Across, Up, 0d), Rotation = new Vector3d(0d, 0d, Rotation),
        },
        _ => new TextureProjection.Boxed(Width, Width) {
            OffsetMeters = new Vector3d(Across, Up, 0d) * Width.Meters.ToDouble(), Rotation = new Vector3d(0d, 0d, Rotation),
        },
    };
}
