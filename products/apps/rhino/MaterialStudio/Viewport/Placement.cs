using MaterialStudio.Interface;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Styling;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Skia.Mounting;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;

namespace MaterialStudio.Viewport;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum Projection { Existing, ObjectFrame, Surface, Planar, Box }

internal readonly record struct SurfaceTarget(Guid Object, ComponentIndex Part) {
    internal HashMap<ComponentIndex, Guid> Assignments { get; init; }
    internal Option<Guid> Material => Assignments.Find(Part);

    internal ObjRef Reference(RhinoDoc doc) => Part.IsSet switch {
        true => new ObjRef(doc, Object, Part),
        false => new ObjRef(doc, Object),
    };

    internal Plane Frame(RhinoDoc doc) {
        using ObjRef reference = Reference(doc);
        return reference.Object() switch {
            { Geometry: SubD subd } when Part.IsSet && subd.Faces.Find(Part.Index) is { } face => face.SurfaceCenterFrame,
            { Geometry: Mesh mesh } when Part.IsSet && mesh.Faces.GetFaceVertices(Part.Index, out Point3f a, out Point3f b, out Point3f c, out Point3f d)
                => new Plane(mesh.Faces.GetFaceCenter(Part.Index), Vector3d.CrossProduct(c - a, d - b)),
            { } when Part.IsSet && (reference.Face() ?? reference.Surface()) is { } surface
                && surface.ClosestPoint(surface.GetBoundingBox(accurate: false).Center, out double u, out double v)
                && surface.FrameAt(u, v, out Plane frame) => frame,
            { } owner when owner.Geometry.GetBoundingBox(accurate: false) is { IsValid: true } bounds => owner.ObjectFrame() with { Origin = bounds.Center },
            _ => Plane.Unset,
        };
    }
}

internal sealed record SurfacePlacement(SurfaceTarget Target, MaterialSample Sample, Projection Mode, Plane Frame, double Width, int Channel = 1) {
    internal IO<Option<TexturePlacement>> Mapping => Mode switch {
        Projection.Existing => IO.pure(Option<TexturePlacement>.None),
        Projection.Surface => Created(TextureMapping.CreateSurfaceParameterMapping),
        Projection.Planar => Created(() => TextureMapping.CreatePlaneMapping(Frame, Span, Span, Span)),
        Projection.Box or Projection.ObjectFrame => Created(() => TextureMapping.CreateBoxMapping(Frame, Span, Span, Span, capped: true)),
    };

    private Interval Span => new(0d, Sample switch {
        MaterialSample.Formed formed => Width / formed.Finish.Scale,
        MaterialSample.Physical => Width,
    });

    private IO<Option<TexturePlacement>> Created(Func<TextureMapping> create)
        => Scopes.Acquired(Calls.Of(create)).Map(mapping => Some(new TexturePlacement(Channel, mapping)));

    internal IO<ContentTarget.Objects> Applied(ContentTarget.Objects target)
        => Mode switch {
            Projection.ObjectFrame => IO.pure(target with { Frame = Some(Frame) }),
            _ => Mapping.Map(mapping => target with { Mapping = mapping }),
        };

    internal MaterialSample Projected(DocumentUnits units) {
        UnitsNet.Length width = Quantities.From(Width, units.Length);
        return (Mode, Sample) switch {
            (Projection.Existing, _) => Sample,
            (_, MaterialSample.Formed formed) => new MaterialSample.Formed(formed.Finish with {
                MappingChannel = Channel,
                Scale = Channel switch {
                    0 => width.Meters.ToDouble() / formed.Finish.Design.Width.Meters.ToDouble(),
                    _ => formed.Finish.Scale,
                },
            }),
            (_, MaterialSample.Physical physical) => new MaterialSample.Physical(physical.Material with {
                Textures = physical.Material.Textures.Map(texture => texture with {
                    Projection = Placed(texture.Projection.IfNone(() => new TextureProjection.Mapped(Channel, TextureWrapType.Repeating))),
                }).Strict(),
            }),
        };

        TextureProjection Placed(TextureProjection original) => Channel switch {
            0 => original.InBox(width),
            _ => original.OnChannel(Channel),
        };
    }

    internal Option<SurfacePlacement> Measured(Point3d end, double tolerance) {
        Vector3d along = Frame.ClosestPoint(end) - Frame.Origin;
        return Conversions.Present(along.Length > tolerance, along).Map(axis =>
            this with { Frame = new Plane(Frame.Origin, axis, Vector3d.CrossProduct(Frame.Normal, axis)), Width = axis.Length });
    }

    internal Widget Outline(DocumentUnits units)
        => Mode switch {
            Projection.Planar or Projection.Box or Projection.ObjectFrame => new Widget(
                new WidgetPart(new Primitive.Path(Frame.Origin, Frame.PointAt(Width, 0d), Frame.PointAt(Width, Width), Frame.PointAt(0d, Width)) {
                    Closed = true,
                }) { Role = WidgetRole.Guide },
                new WidgetPart(new Primitive.Path(Frame.Origin, Frame.PointAt(Width, 0d)) {
                    End = DimensionStyle.ArrowType.OpenArrow,
                }) { Role = WidgetRole.Axis },
                new WidgetPart(new Primitive.Label(units.Format(Width), Frame.PointAt(Width / 2d, 0d)) {
                    Places = LabelPlace.Beside,
                }) { Role = WidgetRole.Readout }),
            Projection.Existing or Projection.Surface => Widget.Empty,
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Placement {
    internal const ObjectType Surfaces = ObjectType.Surface | ObjectType.Brep | ObjectType.Mesh | ObjectType.Extrusion | ObjectType.SubD;

    private static bool Editable(RhinoObject found)
        => !found.IsLocked && !found.IsReference && !found.IsInstanceDefinitionGeometry
            && (found.ObjectType & (Surfaces | ObjectType.InstanceReference)) != ObjectType.None;

    internal static bool Face(ComponentIndex component)
        => component.ComponentIndexType is ComponentIndexType.BrepFace or ComponentIndexType.MeshFace or ComponentIndexType.SubdFace
            or ComponentIndexType.ExtrusionWallSurface or ComponentIndexType.ExtrusionCapSurface;

    internal static IO<Seq<SurfaceTarget>> Selected(RhinoDoc doc)
        => new ObjectTarget.Selected(IncludeSubObjects: true, UseFastSelection: true).In(doc)
            .Bind(static objects => objects.Filter(Editable).MapM(static owner => {
                Seq<ComponentIndex> parts = Conversions.Rows(owner.GetSelectedSubObjects());
                Seq<ComponentIndex> selected = parts switch {
                    [] when ObjectSelection.Of(owner).On => [ComponentIndex.Unset],
                    _ => parts.Filter(Face),
                };
                return selected.MapM(part => MaterialLink.Assignments(owner, part)
                    .Map(slots => new SurfaceTarget(owner.Id, part) { Assignments = slots }));
            })).Map(static selected => selected.Flatten().Distinct().Strict()).OnMainThread;

    internal static IO<Unit> SelectUses(RhinoDoc doc, MaterialEntry entry)
        => (from rows in new ObjectTarget.All(new ObjectEnumeratorSettings { ObjectTypeFilter = Surfaces | ObjectType.InstanceReference }).In(doc)
            let available = rows.Filter(static owner => Editable(owner) && owner.IsSelectable(
                ignoreSelectionState: true, ignoreGripsState: false, ignoreLayerLocking: false, ignoreLayerVisibility: false))
            let uses = available.Partition(owner => owner.GetRenderMaterial(ComponentIndex.Unset)?.Id == entry.Id)
            let whole = uses.Item1.Map(static owner => (owner.Id, ObjectSelection.Persistent)).Strict()
            let faces = uses.Item2.Bind(owner => MaterialLink.Subobjects(owner)
                .Filter(part => Face(part) && owner.GetRenderMaterial(part)?.Id == entry.Id && owner.IsSubObjectSelectable(part, ignoreSelectionState: true))
                .Map(part => (owner.Id, part, ObjectSelection.Selected))).Strict()
            from selected in whole.IsEmpty && faces.IsEmpty
                ? new Notice.Toast(doc, new ViewportSet.One(new ViewportTarget.Active()), $"No selectable surfaces use {entry.Name}.").Show().Map(unit)
                : Commits.Drawn(doc, new Redraw.AllViews(), Selection.Of(whole, faces, []).Select(doc, SelectionChange.Replaced))
            select unit).OnMainThread;

    // --- [REPEAT]

    internal static Widget Model(WidgetState<MaterialCatalog> state)
        => (from session in state.Session
            where !session.Hidden && session.Panel != PanelState.Closed && session.Tool == MaterialEditor.Edit.Key
            let catalog = state.Value
            where catalog.Setup.Measure && !catalog.Setup.Original && MaterialEditor.Measure.Shown(catalog)
            from target in catalog.Targets.Head
            let frame = target.Frame(state.Document)
            where frame.IsValid
            let width = state.Of(MaterialEditor.Finish.Lift(MetalMaterial.RepeatWidth.Member))
            let turn = state.Of(MaterialEditor.Finish.Lift(MetalMaterial.Rotation.Member))
            let reach = Handles.Reach(width, turn, frame)
            let across = ScalarPoint.Polar(frame, width, turn)
            let up = (Scalar)turn + double.Pi / 2d
            let tile = new WidgetPart(new Primitive.Path(frame.Origin, across, across.Around(frame, width, up), ScalarPoint.Polar(frame, width, up)) {
                Closed = true,
            }) { Role = WidgetRole.Guide }
            select reach.Gripped(grip => grip with { Readout = Readout.Of($"{width}  ·  {turn}"), Tooltip = MaterialEditor.Measure.Help })
                + tile).IfNone(Widget.Empty);

    // --- [ASSIGNMENT]

    extension(MaterialCatalog catalog) {
        private IO<Unit> With(Seq<SurfaceTarget> targets, Func<ContentTarget.Objects, IO<Unit>> apply)
            => targets.MapM(target => use(() => target.Reference(catalog.Document))).Bind(rows => apply(new ContentTarget.Objects(rows) {
                Blocks = RenderMaterial.AssignToBlockChoices.Never,
                Faces = catalog.Setup.KeepFaces switch {
                    true => RenderMaterial.AssignToSubFaceChoices.Keep,
                    false => RenderMaterial.AssignToSubFaceChoices.Remove,
                },
            })).Bracket().OnMainThread;

        internal IO<Unit> Apply(MaterialSample sample)
            => catalog.With(catalog.Targets, target => catalog.Store(sample, Some<ContentTarget>(target)));

        internal IO<Unit> AssignNative(Guid material)
            => catalog.With(catalog.Targets, target => MaterialEntry.Existing(catalog.Document, material)
                .Bind(content => Contents.Assign(catalog.Document, content, target))) >> catalog.Preview.Clear;

        internal IO<Unit> ApplyPhysical(MaterialFinish finish)
            => (from material in Contents.Pending(catalog.Baked(finish))
                from applied in catalog.With(catalog.Targets, target => Contents.Assign(catalog.Document, material, target))
                from selected in Contents.Select(catalog.Document, RenderContentKind.Material, [material.Id])
                from opened in catalog.Stored(material.Id)
                select unit).Bracket().OnMainThread;

        internal IO<Unit> Displace(MaterialFinish finish)
            => MaterialBake.Of(finish.Design, MaterialDetail.Resting, Some(catalog.Document))
                .Bind(bake => catalog.With(catalog.Targets, target => bake.Displace(catalog.Document, finish, target.Rows)));

        internal IO<Unit> Sampled => MainLoop.Turn >> Prompt.Of("Sample the material on an object or face", new PointRequest {
            Faces = Some<Func<FaceHit, bool>>(hit => hit.Object.Document?.RuntimeSerialNumber == catalog.Document.RuntimeSerialNumber),
        }, picked => IO.lift(picked.Face.ToFin(Fault.Of(RhinoReason.Missing, nameof(FaceHit))))
            .Bind(hit => BakeSurface.Assigned(hit.Object, hit.Face))
            .Bind(material => catalog.Entries.Find(entry => entry.Id == material.Id && entry.Editable)
                .Match(Some: catalog.Open, None: () => catalog.AsPhysical(material)))).Ask(catalog.Document);

        internal IO<Unit> Pointed(MaterialSample sample, bool face) {
            Projection mode = (catalog.HasMaps, catalog.Setup.Placement, face) switch {
                (false, _, _) => Projection.Existing,
                (_, Projection.ObjectFrame, true) => Projection.Box,
                _ => catalog.Setup.Placement,
            };
            Option<double> width = mode switch {
                Projection.Existing or Projection.Surface => Some(0d),
                _ => (catalog.Finish.Map(static finish => finish.Width) || catalog.Physical.Bind(static material => material.Textures
                        .Choose(static map => map.Projection).Choose(static projection => projection is TextureProjection.Boxed box ? Some(box.Width) : None).Head))
                    .Map(length => Quantities.As(length, catalog.Units.Length)),
            };
            bool Accept(FaceHit hit) => Editable(hit.Object) && hit.Object.Document?.RuntimeSerialNumber == catalog.Document.RuntimeSerialNumber
                && (!face || Face(hit.Face)) && (mode is Projection.Existing || (hit.Object.ObjectType & Surfaces) != ObjectType.None);

            SurfacePlacement At(FaceHit hit) {
                SurfaceTarget target = new(hit.Object.Id, face ? hit.Face : ComponentIndex.Unset);
                Plane frame = mode is Projection.Existing or Projection.Surface ? default : hit.Plane.IfNone(hit.Frame);
                return new(target, sample, mode, frame, width.IfNone(() => hit.Object.Geometry.GetBoundingBox(accurate: false).Diagonal.Length));
            }

            return (from turn in MainLoop.Turn
                    from bake in catalog.Finish.Traverse(finish => MaterialBake.Of(finish.Design, MaterialDetail.Moving, Some(catalog.Document))).As()
                    let show = new Func<Option<SurfacePlacement>, IO<Unit>>(next => catalog.Preview.Show(next.Map<PreviewRequest>(
                        placement => new PreviewRequest.Placed(placement, catalog.Units, bake))))
                    from picked in Prompt.Of(face ? "Pick a face for the material" : "Pick an object for the material", new PointRequest {
                        Faces = Some<Func<FaceHit, bool>>(Accept),
                        Handlers = [PointHandler.MouseMove((PointMove move) => show(move.Face.Filter(Accept).Map(At)))],
                        Preview = Some<Func<PointMove, Widget>>(move => move.Face.Filter(Accept).Map(hit => At(hit).Outline(catalog.Units)).IfNone(Widget.Empty)),
                    }).Ask(catalog.Document)
                    from hit in IO.lift(() => picked.Face.Filter(Accept).ToFin(Fault.Of(RhinoReason.Missing, nameof(FaceHit))))
                    from oriented in catalog.Oriented(At(hit), show)
                    let placement = oriented with {
                        Channel = mode switch {
                            Projection.Existing or Projection.ObjectFrame => 0,
                            _ when face => TexturePlacement.AvailableChannel(hit.Object),
                            _ => int.Max(1, catalog.Finish.Map(static finish => finish.MappingChannel).IfNone(oriented.Channel)),
                        },
                    }
                    from placed in catalog.With([placement.Target], target => placement.Applied(target)
                        .Bind(applied => catalog.Store(placement.Projected(catalog.Units), Some<ContentTarget>(applied))))
                    select unit).Ensuring(catalog.Restore).OnMainThread;
        }

        private IO<SurfacePlacement> Oriented(SurfacePlacement start, Func<Option<SurfacePlacement>, IO<Unit>> show) {
            Option<SurfacePlacement> At(Point3d point) => start.Measured(point, catalog.Units.Tolerances.Absolute);
            return (catalog.Setup.SizeAtPick, start.Mode) switch {
                (true, Projection.Box or Projection.Planar or Projection.ObjectFrame) => Prompt.Of("Pick the far end of one repeat, or press Enter for the current size", new PointRequest {
                    Base = Some(start.Frame.Origin),
                    Default = Some(start.Frame.PointAt(start.Width, 0d)),
                    Guide = new Guide { Constraint = Some<GuideConstraint>(new GuideConstraint.OnPlane(start.Frame)), ProjectsSnaps = true },
                    Handlers = [PointHandler.MouseMove((PointMove move) => show(At(move.At)))],
                    Preview = Some<Func<PointMove, Widget>>(move => At(move.At).Map(placement => placement.Outline(catalog.Units)).IfNone(Widget.Empty)),
                }, pick => IO.lift(() => At(pick.Point).ToFin(Fault.Of(RhinoReason.OutOfRange, pick.Point)))).Ask(catalog.Document),
                _ => IO.pure(start),
            };
        }
    }
}
