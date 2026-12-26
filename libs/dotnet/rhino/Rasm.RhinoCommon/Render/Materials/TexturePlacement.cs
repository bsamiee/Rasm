using Rasm.Imaging.Materials;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Engines;
using Rasm.RhinoCommon.Settings;
using Rasm.Traversals;
using Rasm.Skia.Editing.Values;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Render;
using Rhino.Render.CustomRenderMeshes;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PlacementParts(Vector3d Position, Vector3d Scale, Vector3d Rotation, Vector3d Offset, Vector3d Repeat, Vector3d Turn);

public sealed record TextureDisplacement(int Channel, UnitsNet.Length Black, UnitsNet.Length White) {
    public bool Enabled { get; init; } = true;

    internal IO<Unit> Write(RhinoDoc doc, Guid owner, Guid texture) {
        Seq<(string Name, object Value)> parameters = [
            ("texture", texture), ("channel", Channel),
            ("black-point", Quantities.As(Black, doc.ModelUnits)), ("white-point", Quantities.As(White, doc.ModelUnits)),
            ("on", Enabled),
        ];
        return parameters.IterM(parameter => Calls.Of(() => doc.Objects.FindId(owner)).Bind(found =>
            new ParameterOwner.Meshes(found, MeshProviderIds.Displacement).Write(parameter.Name, parameter.Value)));
    }

    public IO<Unit> Write(File3dmObject owner, Guid texture, LengthUnit units, Seq<int> faces = default)
        => IO.lift(() => {
            File3dmMeshModifiers modifiers = owner.Attributes.File3dmMeshModifiers;
            File3dmDisplacement modifier = modifiers.Displacement ?? modifiers.CreateDisplacement();
            double black = Quantities.As(Black, units);
            double white = Quantities.As(White, units);
            Seq<int> assigned = toSeq(modifier.GetSubItemFaceIndexes());
            return faces switch {
                [] => Whole(),
                _ => faces.Distinct().Traverse(Face).As().Map(static _ => unit),
            };

            Fin<Unit> Whole() {
                modifier.TextureId = texture;
                modifier.MappingChannel = Channel;
                modifier.BlackPoint = black;
                modifier.WhitePoint = white;
                modifier.On = Enabled;
                return unit;
            }

            Fin<Unit> Face(int face) {
                return assigned.Contains(face) switch {
                    true => Updated(),
                    false => Fault.Unless(modifier.AddSubItem(face, Enabled, texture, Channel, black, white), RhinoReason.Declined, face),
                };

                Unit Updated() {
                    modifier.SetSubItemTexture(face, texture);
                    modifier.SetSubItemMappingChannel(face, Channel);
                    modifier.SetSubItemBlackPoint(face, black);
                    modifier.SetSubItemWhitePoint(face, white);
                    modifier.SetSubItemOn(face, Enabled);
                    return unit;
                }
            }
        });
}

public closed record TextureProjection(TextureWrapType Wrap) {
    public Vector3d Rotation { get; init; }

    public sealed record Mapped(int Channel, TextureWrapType Wrap) : TextureProjection(Wrap) {
        public Vector3d Repeat { get; init; } = new(1d, 1d, 1d);
        public Vector3d Offset { get; init; }
    }

    public sealed record Boxed(UnitsNet.Length Width, UnitsNet.Length Height) : TextureProjection(TextureWrapType.Repeating) {
        public UnitsNet.Length Depth { get; init; } = Width;
        public Vector3d OffsetMeters { get; init; }
        internal Vector3d Repeat => new(1d / Width.Meters.ToDouble(), 1d / Height.Meters.ToDouble(), 1d / Depth.Meters.ToDouble());
    }

    public sealed record Projected(TextureProjectionMode Mode, TextureWrapType Wrap, Vector3d Repeat, Vector3d Offset) : TextureProjection(Wrap) {
        public Option<TextureEnvironmentMappingMode> Environment { get; init; }
    }

    public static TextureProjection From(MaterialMaps maps) {
        TextureWrapType wrap = maps.Edges switch {
            var (across, down) when across == WrapMode.Periodic && down == WrapMode.Periodic => TextureWrapType.Repeating,
            _ => TextureWrapType.Clamped,
        };
        return maps.UvMap.Match<TextureProjection>(
            Some: name => new Mapped(parseInt(name).Filter(static channel => channel > 0).IfNone(1), wrap),
            None: () => maps.Span.Meters.ToDouble() switch {
                > 0d => new Boxed(maps.Pitch * maps.Window.Width, maps.Pitch * maps.Window.Height) { Wrap = wrap },
                _ => new Mapped(1, wrap),
            });
    }

    private (TextureProjectionMode Mode, Vector3d Repeat, Vector3d Offset) Placement => this switch {
        Mapped map => (TextureProjectionMode.MappingChannel, map.Repeat, map.Offset),
        Boxed box => (TextureProjectionMode.WcsBox, box.Repeat, box.OffsetMeters),
        Projected view => (view.Mode, view.Repeat, view.Offset),
    };

    private (Vector3d Repeat, Vector3d Offset) Normalized => Placement switch {
        (TextureProjectionMode.Wcs or TextureProjectionMode.WcsBox, var repeat, var offset) =>
            (repeat.X switch { 0d => new Vector3d(1d, 1d, 1d), _ => repeat / repeat.X },
                new Vector3d(offset.X * repeat.X, offset.Y * repeat.Y, offset.Z * repeat.Z)),
        (_, var repeat, var offset) => (repeat, offset),
    };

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

    public static TextureProjection Read(RenderTexture texture) {
        Vector3d offset = texture.GetOffset();
        Vector3d repeat = texture.GetRepeat();
        TextureWrapType wrap = texture.GetWrapType();
        TextureProjection projection = texture.GetProjectionMode() switch {
            TextureProjectionMode.MappingChannel => new Mapped(texture.GetMappingChannel(), wrap) { Repeat = repeat, Offset = offset },
            TextureProjectionMode.WcsBox when repeat.X != 0d && repeat.Y != 0d && repeat.Z != 0d =>
                new Boxed(Meters(1d / repeat.X), Meters(1d / repeat.Y)) {
                    Depth = Meters(1d / repeat.Z), OffsetMeters = offset, Wrap = wrap,
                },
            var mode => new Projected(mode, wrap, repeat, offset) {
                Environment = mode switch { TextureProjectionMode.EnvironmentMap => Some(texture.GetEnvironmentMappingMode()), _ => None },
            },
        };
        return projection with { Rotation = texture.GetRotation() };

        static UnitsNet.Length Meters(double value) => UnitsNet.Length.FromMeters(Quantities.Exact(value));
    }

    public Step<RenderContent> Applied
        => Step.Write<RenderContent>(content => IO.lift(() => Conversions.Cast<RenderTexture>(content, content.Id).Map(texture => {
            RenderContent.ChangeContexts context = Contents.Context(texture);
            (TextureProjectionMode mode, Vector3d repeat, Vector3d offset) = Placement;
            Set(texture.GetProjectionMode(), mode, texture.SetProjectionMode);
            Set(texture.GetWrapType(), Wrap, texture.SetWrapType);
            _ = Optional(this as Mapped).Iter(map => Set(texture.GetMappingChannel(), map.Channel, texture.SetMappingChannel));
            _ = Optional(this as Projected).Bind(static view => view.Environment)
                .Iter(value => Set(texture.GetEnvironmentMappingMode(), value, texture.SetEnvironmentMappingMode));
            Set(texture.GetRepeat(), repeat, texture.SetRepeat);
            Set(texture.GetOffset(), offset, texture.SetOffset);
            Set(texture.GetRotation(), Rotation, texture.SetRotation);
            return unit;

            void Set<T>(T current, T value, Action<T, RenderContent.ChangeContexts> write)
                => _ = Conversions.Present(!Conversions.Same(current, value), value).Iter(next => write(next, context));
        })));

    public void Place(SimulatedTexture texture, double metersPerUnit) {
        (TextureProjectionMode mode, Vector3d repeat, _) = Placement;
        int channel = this switch { Mapped map => map.Channel, Boxed or Projected => texture.MappingChannel };
        SimulatedTexture.EnvironmentMappingModes environment = Optional(this as Projected).Bind(static view => view.Environment)
            .Map(static mode => mode.ToSimulatedEnvironmentMappingMode()).IfNone(SimulatedTexture.EnvironmentMappingModes.Automatic);
        texture.SetMappingChannelAndProjectionMode(mode.ToSimulatedTextureProjectionMode(), channel, environment);
        texture.Repeating = Wrap is TextureWrapType.Repeating;
        Vector3d scale = mode switch {
            TextureProjectionMode.Wcs or TextureProjectionMode.WcsBox => repeat * metersPerUnit,
            _ => repeat,
        };
        Vector3d offset = Normalized.Offset;
        texture.Repeat = new Vector2d(scale.X, scale.Y);
        texture.Offset = new Vector2d(offset.X, offset.Y);
        texture.Rotation = Rotation.Z;
    }
}

public sealed record TexturePlacement(int Channel, TextureMapping Mapping) {
    public Option<Transform> Local { get; init; }

    // --- [OBJECTS]

    public static int AvailableChannel(RhinoObject owner)
        => Enumerable.Range(2, int.MaxValue - 1).Except(owner.GetTextureChannels().Append(ObjectAttributes.OCSMappingChannelId)
            .Concat(Contents.Materials(owner).Bind(Contents.Tree).Choose(static content => content switch {
                RenderTexture texture when texture.GetProjectionMode() is TextureProjectionMode.MappingChannel => Some(texture.GetMappingChannel()),
                MetalMaterial material => material.Binding.Read().Map(static finish => finish.MappingChannel).ToOption(),
                _ => None,
            }))).First();

    public static IO<Seq<TexturePlacement>> Read(RhinoObject rhinoObject)
        => IO.lift(() => toSeq(rhinoObject.GetTextureChannels())).Bind(channels => channels.MapM(channel =>
            Scopes.Acquired(Calls.Of(() => (rhinoObject.GetTextureMapping(channel, out Transform local), local)), static read => IO.lift(read.Value.Dispose))
                .Map(read => new TexturePlacement(channel, read.Value) { Local = Some(read.Out) }))).OnMainThread;

    public IO<Unit> Assign(RhinoObject rhinoObject)
        => IO.lift(() => Fault.Unless((Mapping.MappingType is TextureMappingType.OcsMapping) == (Channel == ObjectAttributes.OCSMappingChannelId),
            RhinoReason.Mismatched, (Mapping.MappingType, Channel)))
            .Bind(_ => Calls.Accepted(() => Local.Match(
                Some: local => rhinoObject.SetTextureMapping(Channel, Mapping, local),
                None: () => rhinoObject.SetTextureMapping(Channel, Mapping)) is not 0)).OnMainThread;

    public static IO<Unit> Framed(RhinoObject owner, Plane frame)
        => Scopes.Acquired(Calls.Of(() => TextureMapping.CreateOcsMapping(frame)))
            .Bind(mapping => new TexturePlacement(ObjectAttributes.OCSMappingChannelId, mapping).Assign(owner)).Bracket().OnMainThread;

    public static IO<Unit> Framed(RhinoDoc doc, string label, Seq<RhinoObject> objects)
        => Commits.Commit(doc, label, objects.IterM(static found => Framed(found, found.ObjectFrame()))).Map(static _ => unit);

    public static IO<Unit> Cleared(RhinoDoc doc, string label, Seq<RhinoObject> objects, int channel)
        => Commits.Commit(doc, label, objects.IterM(found => Calls.Accepted(() => found.SetTextureMapping(channel, tm: null) is not 0))).Map(static _ => unit);

    // --- [PARTS]

    public IO<PlacementParts> Parts
        => IO.lift(() => {
            Mapping.Decompose(
                Local.IfNone(Transform.Identity), out Vector3d position, out Vector3d scale, out Vector3d rotation, out Vector3d offset, out Vector3d repeat, out Vector3d turn);
            return new PlacementParts(position, scale, rotation, offset, repeat, turn);
        });

    public IO<Seq<(Point3d Texture, int Side)>> Evaluate(Seq<(Point3d Point, Vector3d Normal)> samples)
        => IO.lift(() => {
            Transform local = Local.IfNone(Transform.Identity);
            Transform normals = local.Transpose();
            return local.TryGetInverse(out Transform points) switch {
                true => Calls.Each(samples, Fin<(Point3d Texture, int Side)> (sample, index) =>
                    Mapping.Evaluate(sample.Point, sample.Normal, out Point3d texture, points, normals) switch {
                        0 => Fault.Of(RhinoReason.Declined, sample.Point, index),
                        var side => (texture, side),
                    }),
                false => Fault.Of(RhinoReason.Declined, local),
            };
        });

    // --- [COORDINATES]

    public IO<Seq<Mesh>> Projected(RhinoObject owner, GeometryBase shape)
        => Scopes.Acquired((from parameters in use(Calls.Of(() => owner.GetRenderMeshParameters()))
                            from meshes in IO.lift(() => MeshRequest.Tessellate(shape, MeshType.Render, Some(parameters)))
                            select toSeq(meshes)).Bracket())
            .Map(meshes => {
                Transform local = Local.IfNone(Transform.Identity);
                _ = meshes.Iter(mesh => mesh.SetTextureCoordinates(Mapping, local, lazy: false, seamCheck: true));
                return meshes;
            }).OnMainThread;

    public IO<(Mesh Mesh, int Dimension, Seq<Point3d> Coordinates)> Prepare(Mesh source)
        => Prepared(source, mesh => {
            Transform local = Local.IfNone(Transform.Identity);
            mesh.SetCachedTextureCoordinates(Mapping, ref local);
        }, mesh => mesh.GetCachedTextureCoordinates(Mapping.Id));

    public static IO<(Mesh Mesh, int Dimension, Seq<Point3d> Coordinates)> Prepare(Mesh source, RhinoObject owner, Material material, Texture texture)
        => Prepared(source, mesh => mesh.SetCachedTextureCoordinatesFromMaterial(owner, material), mesh => mesh.GetCachedTextureCoordinates(owner, texture))
            .OnMainThread;

    private static IO<(Mesh Mesh, int Dimension, Seq<Point3d> Coordinates)> Prepared(
        Mesh source, Action<Mesh> prepare, Func<Mesh, CachedTextureCoordinates?> read)
        => Scopes.Transfer(Calls.Copied(source, prepare), mesh =>
            Scopes.Acquired(Calls.Of(() => read(mesh)))
                .Map(cache => (mesh, cache.Dim, toSeq(cache).Strict()))
                .Bracket());
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ColorRampGradients {
    extension(ColorRamp) {
        public static Fin<ColorRamp> Of(ColorGradient gradient)
            => toSeq(gradient.GetColorStops())
                .Traverse(static stop => Fraction.Validated((float)stop.Position)
                    .Map(at => new Skia.Media.Stop(new Skia.Media.ColorValue.Fixed(RhinoTheme.ToUnicolour(stop.Color)), at)))
                .As()
                .Bind(static stops => Fault.Unless(!stops.IsEmpty, RhinoReason.Missing, nameof(ColorGradient.GetColorStops))
                    .Map(ColorRamp (_) => new ColorRamp.Smooth(stops) { Space = Wacton.Unicolour.ColourSpace.Rgb }));
    }

    extension(ColorRamp ramp) {
        public IO<Unit> Write(ColorGradient gradient)
            => IO.lift(() => ramp.Stops
                    .Traverse(static stop => stop.Color.Literal.Map(color => new ColorStop(RhinoTheme.ToColor(color), (float)stop.At)))
                    .As()
                    .ToFin(Fault.Of(RhinoReason.Unsupported, ramp)))
                .Map(stops => ramp switch {
                    ColorRamp.Stepped => stops
                        .Zip(stops.Tail.Map(static stop => stop.Position).Add(1d), static (stop, until) => Seq(stop, new ColorStop(stop.Color, until)))
                        .Flatten(),
                    ColorRamp.Smooth or ColorRamp.Mapped => stops,
                })
                .Bind(stops => IO.lift(() => gradient.SetColorStops(stops)));
    }
}
