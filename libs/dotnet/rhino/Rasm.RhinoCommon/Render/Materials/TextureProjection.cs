using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Units;
using Rhino;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record TextureProjection(TextureWrapType Wrap) {
    public sealed record Mapped(int Channel, TextureWrapType Wrap) : TextureProjection(Wrap) {
        public Vector3d Repeat { get; init; } = new(1d, 1d, 1d);
        public Vector3d Offset { get; init; }
    }

    public sealed record Boxed(UnitsNet.Length Width, UnitsNet.Length Height) : TextureProjection(TextureWrapType.Repeating) {
        private readonly Option<UnitsNet.Length> _depth;

        public Vector3d OffsetMeters { get; init; }

        public UnitsNet.Length Depth { get => _depth.IfNone(Width); init => _depth = Some(value); }
        internal Vector3d Repeat => new(1d / Width.Meters.ToDouble(), 1d / Height.Meters.ToDouble(), 1d / Depth.Meters.ToDouble());
    }

    public sealed record Projected(TextureProjectionMode Mode, TextureWrapType Wrap, Vector3d Repeat, Vector3d Offset) : TextureProjection(Wrap) {
        public Option<TextureEnvironmentMappingMode> Environment { get; init; }
    }

    public (UnitsNet.Angle U, UnitsNet.Angle V, UnitsNet.Angle W) Rotation { get; init; } = (UnitsNet.Angle.Zero, UnitsNet.Angle.Zero, UnitsNet.Angle.Zero);

    private (TextureProjectionMode Mode, Vector3d Repeat, Vector3d Offset) Placement => this switch {
        Mapped map => (TextureProjectionMode.MappingChannel, map.Repeat, map.Offset),
        Boxed box => (TextureProjectionMode.WcsBox, box.Repeat, box.OffsetMeters),
        Projected view => (view.Mode, view.Repeat, view.Offset),
    };

    private (Vector3d Repeat, Vector3d Offset) Normalized => Placement switch {
        (TextureProjectionMode.Wcs or TextureProjectionMode.WcsBox, var repeat, var offset) =>
            (repeat.X switch { 0d => repeat, _ => repeat / double.Abs(repeat.X) },
                new Vector3d(offset.X * repeat.X, offset.Y * repeat.Y, offset.Z * repeat.Z)),
        (_, var repeat, var offset) => (repeat, offset),
    };

    public Step<RenderContent> Applied
        => Step.Write<RenderContent>(content => IO.lift(() => Conversions.Cast<RenderTexture>(content, content.Id).Map(texture => {
            RenderContent.ChangeContexts context = Contents.Context(texture);
            (TextureProjectionMode mode, Vector3d repeat, Vector3d offset) = Placement;
            Set(texture.GetProjectionMode(), mode, texture.SetProjectionMode);
            Set(texture.GetWrapType(), Wrap, texture.SetWrapType);
            _ = Optional(this as Mapped).Iter(map => Set(texture.GetMappingChannel(), map.Channel, texture.SetMappingChannel));
            _ = Optional(this as Projected).Bind(static view => view.Environment)
                .Iter(value => Set(texture.GetInternalEnvironmentMappingMode(), value, texture.SetEnvironmentMappingMode));
            Set(texture.GetRepeat(), repeat, texture.SetRepeat);
            Set(texture.GetOffset(), offset, texture.SetOffset);
            Set(texture.GetRotation(), new Vector3d(Rotation.U.Degrees.ToDouble(), Rotation.V.Degrees.ToDouble(), Rotation.W.Degrees.ToDouble()), texture.SetRotation);
            return unit;

            void Set<T>(T current, T value, Action<T, RenderContent.ChangeContexts> write)
                => _ = Conversions.Present(!Conversions.Same(current, value), value).Iter(next => write(next, context));
        })));

    public Mapped OnChannel(int channel) {
        (Vector3d repeat, Vector3d offset) = Normalized;
        return new Mapped(channel, Wrap) { Rotation = Rotation, Repeat = repeat, Offset = offset };
    }

    public Boxed InBox(UnitsNet.Length width) {
        (Vector3d repeat, Vector3d offset) = Normalized;
        UnitsNet.Length Span(double count) => count switch { 0d => width, _ => width / count };
        (UnitsNet.Length across, UnitsNet.Length up, UnitsNet.Length depth) = (Span(repeat.X), Span(repeat.Y), Span(repeat.Z));
        return new Boxed(across, up) {
            Wrap = Wrap, Rotation = Rotation, Depth = depth,
            OffsetMeters = new Vector3d(across.Meters.ToDouble() * offset.X, up.Meters.ToDouble() * offset.Y, depth.Meters.ToDouble() * offset.Z),
        };
    }

    internal TextureProjection On(int channel, Option<UnitsNet.Length> width) => channel switch {
        0 => width.Map<TextureProjection>(InBox).IfNone(this),
        _ => OnChannel(channel),
    };

    public static TextureProjection Read(RenderTexture texture) {
        Vector3d offset = texture.GetOffset();
        Vector3d repeat = texture.GetRepeat();
        TextureWrapType wrap = texture.GetWrapType();
        TextureProjection projection = texture.GetProjectionMode() switch {
            TextureProjectionMode.MappingChannel => new Mapped(texture.GetMappingChannel(), wrap) { Repeat = repeat, Offset = offset },
            TextureProjectionMode.WcsBox when repeat is { X: not 0d, Y: not 0d, Z: not 0d } =>
                new Boxed(Meters(1d / repeat.X), Meters(1d / repeat.Y)) {
                    Depth = Meters(1d / repeat.Z), OffsetMeters = offset, Wrap = wrap,
                },
            var mode => new Projected(mode, wrap, repeat, offset) {
                Environment = mode switch { TextureProjectionMode.EnvironmentMap => Some(texture.GetInternalEnvironmentMappingMode()), _ => None },
            },
        };
        Vector3d degrees = texture.GetRotation();
        return projection with { Rotation = (FromDegrees(degrees.X), FromDegrees(degrees.Y), FromDegrees(degrees.Z)) };

        static UnitsNet.Length Meters(double value) => UnitsNet.Length.FromMeters(Quantities.Exact(value));
        static UnitsNet.Angle FromDegrees(double value) => UnitsNet.Angle.FromDegrees(Quantities.Exact(value));
    }

    private (TextureProjectionMode Mode, Vector3d Repeat, Vector3d Offset) Scaled(double metersPerUnit) => Placement switch {
        (var mode, var repeat, var offset) when mode is TextureProjectionMode.Wcs or TextureProjectionMode.WcsBox => (mode, repeat * metersPerUnit, offset / metersPerUnit),
        var placement => placement,
    };

    public Transform Local(RhinoDoc doc) {
        (_, Vector3d repeat, Vector3d offset) = Scaled(LengthUnit.Scale(doc.ModelUnits, in LengthUnit.Meters));
        return Transform.TextureMapping(offset, repeat, new Vector3d(Rotation.U.Radians.ToDouble(), Rotation.V.Radians.ToDouble(), Rotation.W.Radians.ToDouble()));
    }

    public void Place(SimulatedTexture texture, double metersPerUnit) {
        (TextureProjectionMode mode, Vector3d repeat, Vector3d offset) = Scaled(metersPerUnit);
        int channel = this switch { Mapped map => map.Channel, Boxed or Projected => texture.MappingChannel };
        SimulatedTexture.EnvironmentMappingModes environment = Optional(this as Projected).Bind(static view => view.Environment)
            .Map(static mode => mode.ToSimulatedEnvironmentMappingMode()).IfNone(SimulatedTexture.EnvironmentMappingModes.Automatic);
        texture.SetMappingChannelAndProjectionMode(mode.ToSimulatedTextureProjectionMode(), channel, environment);
        texture.Repeating = Wrap is TextureWrapType.Repeating;
        texture.Repeat = new Vector2d(repeat.X, repeat.Y);
        texture.Offset = new Vector2d(offset.X, offset.Y);
        texture.Rotation = Rotation.W.Degrees.ToDouble();
    }
}
