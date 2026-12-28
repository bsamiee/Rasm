using System.Linq.Expressions;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Materials;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Units;
using Rasm.Storage.Files;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using Wacton.Unicolour;

namespace MaterialStudio.Editing;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class PhysicalEditor {
    private static readonly Scale s_ior = Scale.Free.Above(1d) with { Usual = Some((1d, 2.5d)) };
    private static readonly Scale s_amount = Scale.Percent with { Low = double.NegativeInfinity, High = double.PositiveInfinity, Usual = Some((0d, 1d)) };

    private static Field<PhysicalMaterial, double> Level(Expression<Func<PhysicalMaterial, double>> read, Scale? scale = null)
        => Row.Of(Property.Of(read) with { Domain = _ => new Domain<double>.Measured(scale ?? Scale.Percent) });

    private static Field<PhysicalMaterial, Unicolour> Color(Expression<Func<PhysicalMaterial, Color4f>> read)
        => Row.Of(Property.Of(read).Mapped(static color => RhinoTheme.ToUnicolour(color), static color => RhinoTheme.ToColor4f(color)));

    private static Field<T, double> Distance<T>(Expression<Func<T, UnitsNet.Length>> read, Scale? scale = null) where T : notnull
        => Row.Of(Property.Of(read).Mapped(static length => length.Meters.ToDouble(),
            static meters => UnitsNet.Length.FromMeters(Quantities.Exact(meters))) with {
            Domain = _ => new Domain<double>.Measured(scale ?? Scale.Length.Above(0d)),
        });

    private static Group<StudioState> InStudio(Group<PhysicalMaterial> group)
        => group.Under<StudioState>(static state => state.Physical, static (state, material) => state.With(material));

    // --- [TEXTURES]

    private static readonly Group<MaterialTexture> s_image = new(
        Row.Of<MaterialTexture, FilePath>("Image", static map => map.File, static (map, file) => map.WithImage(file),
            static _ => new Domain<FilePath>.File(new FileRules(FileChoice.Open))) with { Shown = static map => map.File.IsSome },
        Row.Of<MaterialTexture, double>("Amount", static map => map.Amount.Bind(static value =>
                value.Match(Left: static amount => Some(amount), Right: static _ => None)),
            static (map, amount) => map with { Amount = Some<Either<double, UnitsNet.Length>>(amount) },
            static _ => new Domain<double>.Measured(s_amount)) with { Shown = static map => map.Amount.Exists(static value => value.IsLeft) },
        Row.Of<MaterialTexture, double>("Distance", static map => map.Amount.Bind(static value => value.ToOption()).Map(static length => length.Meters.ToDouble()),
            static (map, meters) => map with { Amount = Some<Either<double, UnitsNet.Length>>(UnitsNet.Length.FromMeters(Quantities.Exact(meters))) },
            static _ => new Domain<double>.Measured(Scale.Length)) with { Shown = static map => map.Amount.Exists(static value => value.IsRight) },
        Row.Of<MaterialTexture, bool>("Linear data", static map => map.Linear, static (map, value) => map with { Linear = Some(value) })
            with { Shown = static map => map.Linear.IsSome },
        Row.Of<MaterialTexture, bool>("Use alpha", static map => map.UseAlpha, static (map, value) => map with { UseAlpha = Some(value) })
            with { Shown = static map => map.UseAlpha.IsSome });

    // --- [MAPPING]

    private static Seq<Row<T>> Axes<T>(string name, Func<T, Vector3d> read, Func<T, Vector3d, T> write, Func<T, Scale>? scale = null) where T : notnull
        => Seq("U", "V", "W").Map<Row<T>>((axis, index) => Row.Of<T, double>($"{name} {axis}",
            state => Some(read(state)[index]), (state, value) => write(state, index switch {
                0 => read(state) with { X = value },
                1 => read(state) with { Y = value },
                _ => read(state) with { Z = value },
            }), state => new Domain<double>.Measured(scale?.Invoke(state) ?? Scale.Free)));

    private static Group<MaterialTexture> Mapping<T>(Seq<Row<T>> fields) where T : TextureProjection
        => new Group<T>(fields).Under<MaterialTexture>(static map => map.Projection.Bind(static pose => pose is T held ? Some(held) : None),
            static (map, projection) => map with { Projection = Some<TextureProjection>(projection) });

    private static readonly Seq<Group<MaterialTexture>> s_fields = [
        s_image,
        Mapping([
            Row.Of(Property.Of(static (TextureProjection.Mapped map) => map.Channel) with { Domain = static _ => new Domain<int>.Measured(Scale.Count.Above(1d)) }),
            .. Axes<TextureProjection.Mapped>(nameof(TextureProjection.Mapped.Repeat), static map => map.Repeat, static (map, repeat) => map with { Repeat = repeat }),
            .. Axes<TextureProjection.Mapped>(nameof(TextureProjection.Mapped.Offset), static map => map.Offset, static (map, offset) => map with { Offset = offset }),
        ]),
        Mapping([
            Distance<TextureProjection.Boxed>(static map => map.Width, Scale.Length.Above(double.Epsilon)),
            Distance<TextureProjection.Boxed>(static map => map.Height, Scale.Length.Above(double.Epsilon)),
            Distance<TextureProjection.Boxed>(static map => map.Depth, Scale.Length.Above(double.Epsilon)),
            .. Axes<TextureProjection.Boxed>("Offset", static box => box.OffsetMeters,
                static (box, offset) => box with { OffsetMeters = offset }, static _ => Scale.Length),
        ]),
        Mapping([
            Row.Of<TextureProjection.Projected, TextureProjectionMode>("Projection", static view => Some(view.Mode)),
            Row.Of<TextureProjection.Projected, TextureEnvironmentMappingMode>("Environment", static view => view.Environment,
                static (view, environment) => view with { Environment = Some(environment) }) with { Shown = static view => view.Environment.IsSome },
            .. Axes<TextureProjection.Projected>(nameof(TextureProjection.Projected.Repeat), static view => view.Repeat,
                static (view, repeat) => view with { Repeat = repeat }),
            .. Axes<TextureProjection.Projected>(nameof(TextureProjection.Projected.Offset), static view => view.Offset,
                static (view, offset) => view with { Offset = offset },
                static view => view.Mode is TextureProjectionMode.Wcs or TextureProjectionMode.WcsBox ? Scale.Length : Scale.Free),
        ]),
        Mapping([
            Row.Of<TextureProjection, TextureWrapType>(nameof(TextureProjection.Wrap), static pose => Some(pose.Wrap), static (pose, wrap) => pose with { Wrap = wrap }),
            .. Axes<TextureProjection>(nameof(TextureProjection.Rotation), static pose => pose.Rotation,
                static (pose, rotation) => pose with { Rotation = rotation }, static _ => Scale.Angle),
        ]),
    ];

    // --- [SLOTS]

    private static Item<MaterialTexture> Image(MaterialTexture map) => new(map.IsNormalMap ? "Normal" : TextureImport.Title(map.Role)) {
        Note = map.File.Map(static file => Path.GetFileName(file.To())),
        Terms = map.File.Map(static file => file.To()).ToSeq(),
    };

    private static Option<FilePath> Colored(StudioState state)
        => state.Physical.Bind(static material => material.Textures.Find(static map => map.Role is TextureType.PBR_BaseColor)).Bind(static map => map.File);

    private static readonly Group<StudioState> s_maps = new(
        Row.Run<StudioState>("Add or Replace Maps", static state => TextureImport.Browse(state, add: true)),
        Row.Run<StudioState>("Print the Picture…", static state => PictureSheet.IsOffered
            ? Colored(state).Map(file => PictureSheet.Ask(state, file)).ToFin(Fault.Of(RhinoReason.Missing, nameof(TextureType.PBR_BaseColor))) : PictureSheet.Refusal) with {
            Shown = static state => Colored(state).IsSome,
            Help = "Makes a poster, a sign or a printed panel of the base color, as a material of its own. This one stays as it is.",
        },
        InStudio(new Group<PhysicalMaterial>(
            Row.Choose<PhysicalMaterial, MaterialTexture>("Match Mapping", static material => material.Textures.Filter(static map => map.Projection.IsSome),
                static (material, source) => material with {
                    Textures = material.Textures.Map(map => map with { Projection = source.Projection }).Strict(),
                }) with {
                Shown = static material => material.Textures.Count > 1 && material.Textures.Exists(static map => map.Projection.IsSome),
                Help = "Choose a map to copy its projection, scale, offsets and rotation to every map.",
                Identity = Some<Func<MaterialTexture, Key>>(static map => Item.KeyOf(map.Role)),
                Face = static (_, map) => Image(map),
            },
            Row.Each(static (PhysicalMaterial material) => material.Textures) with {
                Ordered = false,
                Identity = Some<Func<MaterialTexture, Key>>(static map => Item.KeyOf(map.Role)),
                Face = static (_, map) => Image(map) with {
                    On = Some(Row.Of(static (MaterialTexture texture) => texture.Enabled)),
                    Body = s_fields,
                },
                Shown = static material => !material.Textures.IsEmpty,
            }))) { Name = "Maps", Shown = static state => state.Physical.IsSome };

    // --- [SOURCE]

    private static Option<MaterialFinish> Source(StudioState state)
        => state.Physical.Bind(_ => state.Stored).Bind(entry => Optional(state.Document.RenderMaterials.Find(entry.Id)))
            .Bind(static material => MaterialFinish.Of(material).ToOption().Bind(identity));

    private static readonly Group<StudioState> s_source = new(
        Row.Run<StudioState>("Edit Source Design", static state => Source(state)
            .Map(finish => StudioState.Draft(state.Document, finish, state.Name)).ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialFinish)))) with {
            Shown = static state => Source(state).IsSome,
            Help = "Open a draft of the design these maps were baked from.",
        });

    internal static Seq<Group<StudioState>> Groups { get; } = [
        s_source,
        InStudio(new Group<PhysicalMaterial>(
            Color(static material => material.BaseColor),
            Level(static material => material.Roughness),
            Level(static material => material.Metallic),
            Level(static material => material.Opacity)) { Name = "Surface" }),
        s_maps,
        .. Seq(
            new Group<PhysicalMaterial>(
                Row.Of(static (PhysicalMaterial material) => material.BRDF) with { Name = "Reflection model" },
                Level(static material => material.ReflectiveIOR, s_ior) with { Name = "Reflection IOR" },
                Level(static material => material.Specular, s_amount.Above(0d)),
                Level(static material => material.SpecularTint),
                Level(static material => material.Anisotropic) with { Name = "Anisotropy" },
                Row.Of(Property.Of(static (PhysicalMaterial material) => material.AnisotropicRotation).Mapped(
                    static angle => angle.Radians.ToDouble(), static radians => UnitsNet.Angle.FromRadians(Quantities.Exact(radians))) with {
                    Domain = static _ => new Domain<double>.Measured(Scale.Angle),
                }) with { Name = "Direction" }) { Name = "Reflection" },
            new Group<PhysicalMaterial>(
                Level(static material => material.Clearcoat),
                Level(static material => material.ClearcoatRoughness),
                Level(static material => material.Sheen),
                Level(static material => material.SheenTint)) { Name = "Coat and sheen" },
            new Group<PhysicalMaterial>(
                Level(static material => material.OpacityIOR, s_ior) with { Name = "Refraction IOR" },
                Level(static material => material.OpacityRoughness),
                Level(static material => material.Alpha),
                Row.Of(static (PhysicalMaterial material) => material.UseBaseColorAlpha)) { Name = "Transparency" },
            new Group<PhysicalMaterial>(
                Level(static material => material.Subsurface),
                Color(static material => material.SubsurfaceScatteringColor) with { Name = "Scattering color" },
                Distance<PhysicalMaterial>(static material => material.SubsurfaceScatteringRadius) with { Name = "Scattering radius" }) { Name = "Subsurface" },
            new Group<PhysicalMaterial>(
                Color(static material => material.Emission),
                Level(static material => material.EmissionMultiplier, Scale.Free.Above(0d) with { Usual = Some((0d, 8d)) }) with { Name = "Strength" }) { Name = "Emission" })
            .Map(static section => InStudio(section with { Folded = true })),
    ];
}
