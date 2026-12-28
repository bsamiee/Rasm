using MaterialStudio.Interface;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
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

internal sealed record SelectedSurface(SurfaceTarget Surface, HashMap<ComponentIndex, Guid> Materials) {
    internal Option<Guid> Material => Materials.Find(Surface.Face);

    internal static IO<Seq<SelectedSurface>> Read(RhinoDoc doc)
        => SurfaceTarget.Selected(doc).Bind(rows => rows.MapM(row => row.Materials(doc).Map(materials => new SelectedSurface(row, materials)))).OnMainThread;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Placement {
    internal static IO<Unit> SelectUses(RhinoDoc doc, MaterialEntry entry)
        => new MaterialTarget.Uses(entry.Id).Select(doc).Bind(count => when(count is 0,
            new Notice.Toast(doc, new ViewportSet.One(new ViewportTarget.Active()), $"No selectable surfaces use {entry.Name}.").Show().Map(unit)).As());

    // --- [REPEAT]

    internal static Widget Model(WidgetState<MaterialCatalog> state)
        => (from session in state.Session
            where !session.Hidden && session.Panel != PanelState.Closed && session.Tool == MaterialEditor.Edit.Key
            let catalog = state.Value
            where catalog.Setup.Measure && !catalog.Setup.Original && MaterialEditor.Measure.Shown(catalog)
            from target in catalog.Targets.Head
            from frame in target.Surface.Frame(state.Document)
            let width = state.Of(MaterialEditor.Finish.Lift(DesignMaterial.RepeatWidth.Member))
            let turn = state.Of(MaterialEditor.Finish.Lift(DesignMaterial.Rotation.Member))
            let reach = Handles.Reach(width, turn, frame)
            let across = ScalarPoint.Polar(frame, width, turn)
            let up = (Scalar)turn + double.Pi / 2d
            let tile = new WidgetPart(new Primitive.Path(frame.Origin, across, across.Around(frame, width, up), ScalarPoint.Polar(frame, width, up)) {
                Closed = true,
            }) { Role = WidgetRole.Guide }
            select reach.Gripped(grip => grip with { Readout = Readout.Of($"{width}  ·  {turn}"), Tooltip = MaterialEditor.Measure.Help })
                + tile).IfNone(Widget.Empty);

    extension(MaterialPlacement placement) {
        private Widget Outline(DocumentUnits units)
            => placement.Width.Filter(_ => placement.IsMeasured).Map(length => (Length: length, Width: Quantities.As(length, units.Length), placement.Frame)).Map(row => new Widget(
                new WidgetPart(new Primitive.Path(row.Frame.Origin, row.Frame.PointAt(row.Width, 0d), row.Frame.PointAt(row.Width, row.Width), row.Frame.PointAt(0d, row.Width)) {
                    Closed = true,
                }) { Role = WidgetRole.Guide },
                new WidgetPart(new Primitive.Path(row.Frame.Origin, row.Frame.PointAt(row.Width, 0d)) {
                    End = DimensionStyle.ArrowType.OpenArrow,
                }) { Role = WidgetRole.Axis },
                new WidgetPart(new Primitive.Label(units.Format(row.Length), row.Frame.PointAt(row.Width / 2d, 0d)) {
                    Places = LabelPlace.Beside,
                }) { Role = WidgetRole.Readout })).IfNone(Widget.Empty);
    }

    // --- [ASSIGNMENT]

    extension(MaterialCatalog catalog) {
        internal IO<Unit> Apply(MaterialAppearance sample) => catalog.Store(sample, Some<MaterialTarget>(catalog.Target));

        internal IO<Unit> AssignNative(Guid material)
            => MaterialEntry.Existing(catalog.Document, material).Bind(content => catalog.Target.Assign(catalog.Document, new StoredMaterial(content))) >> catalog.Preview.Clear;

        internal IO<Unit> ApplyPhysical(MaterialFinish finish)
            => (from material in Contents.Pending(catalog.Baked(finish))
                from applied in catalog.Target.Assign(catalog.Document, new StoredMaterial(material))
                from selected in Contents.Select(catalog.Document, RenderContentKind.Material, [material.Id])
                from opened in catalog.Stored(material.Id)
                select unit).Bracket().OnMainThread;

        internal IO<Unit> Displace(MaterialFinish finish)
            => MaterialBake.Of(finish, MaterialDetail.Resting, Some(catalog.Document))
                .Bind(bake => bake.Displace(catalog.Document, finish, catalog.Target.Rows.Map(static row => row.Object)));

        internal IO<Unit> Sampled => MainLoop.Turn >> Prompt.Of("Sample the material on an object or face", new PointRequest {
            Faces = Some<Func<FaceHit, bool>>(hit => hit.Object.Document?.RuntimeSerialNumber == catalog.Document.RuntimeSerialNumber),
        }, picked => IO.lift(picked.Face.ToFin(Fault.Of(RhinoReason.Missing, nameof(FaceHit))))
            .Bind(hit => new SurfaceTarget(hit.Object.Id, hit.Face).Material(catalog.Document))
            .Bind(material => catalog.Entries.Find(entry => entry.Id == material.Id && entry.Editable)
                .Match(Some: catalog.Open, None: () => catalog.AsPhysical(material)))).Ask(catalog.Document);

        internal IO<Unit> Pointed(MaterialAppearance sample, bool face) {
            TextureMappingType shape = (catalog.HasMaps, catalog.Setup.Placement, face) switch {
                (false, _, _) => TextureMappingType.None,
                (_, TextureMappingType.OcsMapping, true) => TextureMappingType.BoxMapping,
                _ => catalog.Setup.Placement,
            };
            bool Accept(FaceHit hit) => SurfaceTarget.Accepts(hit.Object) && hit.Object.Document?.RuntimeSerialNumber == catalog.Document.RuntimeSerialNumber
                && (!face || SurfaceTarget.IsFace(hit.Face)) && (shape is TextureMappingType.None || (hit.Object.ObjectType & SurfaceTarget.Shapes) is not ObjectType.None);

            MaterialTarget.Surfaces On(FaceHit hit) => catalog.Target with { Rows = [new SurfaceTarget(hit.Object.Id, face ? hit.Face : ComponentIndex.Unset)] };

            MaterialPlacement At(FaceHit hit) => new(shape) {
                Frame = hit.Plane.IfNone(hit.Frame),
                Width = sample.Repeat || Some(Quantities.From(hit.Object.Geometry.GetBoundingBox(accurate: false).Diagonal.Length, catalog.Units.Length)),
            };

            return (from turn in MainLoop.Turn
                    from picked in Prompt.Of(face ? "Pick a face for the material" : "Pick an object for the material", new PointRequest {
                        Faces = Some(Accept),
                        Handlers = [PointHandler.MouseMove(move => move.Face.Filter(Accept).Map(hit => catalog.Preview.Show(sample, On(hit), Some(At(hit))))
                            .IfNone(() => catalog.Preview.Clear))],
                        Preview = Some<Func<PointMove, Widget>>(move => move.Face.Filter(Accept).Map(hit => At(hit).Outline(catalog.Units)).IfNone(Widget.Empty)),
                    }).Ask(catalog.Document)
                    from hit in IO.lift(() => picked.Face.Filter(Accept).ToFin(Fault.Of(RhinoReason.Missing, nameof(FaceHit))))
                    from placement in catalog.Oriented(At(hit), next => catalog.Preview.Show(sample, On(hit), Some(next)))
                    from placed in catalog.Store(sample, Some<MaterialTarget>(On(hit)), Some(placement))
                    select unit).Ensuring(catalog.Restore).OnMainThread;
        }

        private IO<MaterialPlacement> Oriented(MaterialPlacement start, Func<MaterialPlacement, IO<Unit>> show) {
            Option<MaterialPlacement> At(Point3d point) => start.Spanning(point, catalog.Units.Length, catalog.Units.Tolerances.Absolute);
            return (catalog.Setup.SizeAtPick && start.IsMeasured) switch {
                true => Prompt.Of("Pick the far end of one repeat, or press Enter for the current size", new PointRequest {
                    Base = Some(start.Frame.Origin),
                    Default = start.Width.Map(width => start.Frame.PointAt(Quantities.As(width, catalog.Units.Length), 0d)),
                    Guide = new Guide { Constraint = Some<GuideConstraint>(new GuideConstraint.OnPlane(start.Frame)), ProjectsSnaps = true },
                    Handlers = [PointHandler.MouseMove(move => At(move.At).Map(show).IfNone(unitIO))],
                    Preview = Some<Func<PointMove, Widget>>(move => At(move.At).Map(placement => placement.Outline(catalog.Units)).IfNone(Widget.Empty)),
                }, pick => IO.lift(() => At(pick.Point).ToFin(Fault.Of(RhinoReason.OutOfRange, pick.Point)))).Ask(catalog.Document),
                false => IO.pure(start),
            };
        }
    }
}
