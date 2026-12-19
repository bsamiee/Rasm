using System.Collections.Specialized;
using System.Drawing;
using System.IO.Hashing;
using System.Runtime.CompilerServices;
using Rasm.Data;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;
using Rhino.Render;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Editing;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Step<T>(Func<T, IO<T>> Run, object Subject) where T : class {
    public Option<Func<T, bool>> Holds { get; init; }
}

public sealed record EditStage<T>(Func<T, IO<T>> Copy, Func<T, T, bool> Unchanged, Func<T, T, IO<T>> Commit) where T : class {

    // --- [APPLICATION]

    public IO<T> Apply(T live, Seq<Step<T>> steps)
        => OnTarget([live], IO.lift(() => steps.AsEnumerable().TakeWhile(step => step.Holds.Exists(holds => holds(live))).Count())
            .Bind(prefix => prefix == steps.Count
                ? IO.pure(live)
                : Staged(live, steps, prefix, static _ => unitIO).Map(static edited => edited.Value)));

    public IO<(T Value, TResult Result)> Apply<TResult>(T live, Func<T, IO<TResult>> edit) => OnTarget([live], Staged(live, [], 0, edit));

    private IO<(T Value, TResult Result)> Staged<TResult>(T live, Seq<Step<T>> steps, int prefix, Func<T, IO<TResult>> edit)
        => IO.env.Bind(IO<(T Value, TResult Result)> (EnvIO scope) => (
            from staged in Copy(live).Scoped(Some(scope))
            from versions in steps.Map(static (step, index) => (Step: step, Index: index)).Skip(prefix).FoldM(Seq(staged), (held, row) => {
                T current = held[^1];
                return OnTarget([current], IO.lift(() => row.Index > prefix && row.Step.Holds.Exists(holds => holds(current))
                        ? IO.pure(current)
                        : row.Step.Run(current)).Flatten().Scoped(Some(scope)))
                    .Map(next => ReferenceEquals(current, next) ? held : held.Add(next))
                    | @catch(error => Dropped(live, held) >> IO.fail<Seq<T>>(
                        Error.Many(error.FoldM(leaf => Seq(leaf is Fault<RhinoReason> { Index.IsNone: true } fault ? fault with { Index = row.Index } : leaf)).As())));
            })
            let current = versions[^1]
            from result in OnTarget([live, current],
                    (from value in IO.pure(current).Bind(edit)
                     from written in !Unchanged(live, current) ? Commit(live, current) : IO.pure(live)
                     select (Value: written, Result: value)).Scoped(Some(scope)))
                | @catch(error => Dropped(live, versions) >> IO.fail<(T Value, TResult Result)>(error))
            from dropped in Dropped(live, versions.Filter(version => !ReferenceEquals(version, result.Value)))
            select result).Uninterrupted);

    private static IO<TOut> OnTarget<TOut>(Seq<T> targets, IO<TOut> work)
        => targets.Choose(static target => Optional(target as GeometryBase)).Strict() switch {
            { IsEmpty: true } => work,
            var geometry => Calls.OnGeometry(geometry, work),
        };

    private static IO<Unit> Dropped(T live, Seq<T> versions) => IO.lift(() => Calls.Disposed(versions.Filter(version => !ReferenceEquals(version, live))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe class Step {

    private static readonly Option<Func<int, bool>> s_nonNegative = Some<Func<int, bool>>(static index => index >= 0);

    // --- [STEPS]

    public static Step<T> Of<T>(Func<T, bool> call, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class
        => Write<T>(target => Calls.Accepted(() => call(target), member, line), member, line);

    public static Step<T> Then<T>(Func<T, IO<T>> derive, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class => new(derive, (member, line));

    public static Step<T> Set<T, TValue>(
        Func<T, TValue> read, Action<T, TValue> write, TValue value, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class
        => Write<T>(target => IO.lift(() => write(target, value)), member, line) with { Holds = Some<Func<T, bool>>(target => Conversions.Same(read(target), value)) };

    public static Step<T> Write<T>(Func<T, IO<Unit>> write, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class
        => Then<T>(target => write(target).Map(_ => target), member, line);

    public static Step<T> Count<T>(Func<T, long> call, Func<long, bool> accepts, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class
        => Write<T>(target => IO.lift(() => call(target)).Bind(count => IO.lift(Fault.Unless(accepts(count), RhinoReason.Declined, count))), member, line);

    public static Step<T> At<T>(ComponentIndexType kind, Seq<int> indices, Func<T, Seq<int>, bool> call, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        where T : GeometryBase => Write<T>(target => IO.lift(() => target.Within(kind, indices).Bind(held => Fault.Unless(call(target, held), RhinoReason.Declined, (member, line)))), member, line);

    // --- [TRANSFORMS]

    public static Step<T> Transformed<T>(Transform xform) where T : GeometryBase
        => new(copy =>
            from shape in copy is Curve or Surface or Extrusion && xform.SimilarityType is TransformSimilarityType.NotSimilarity && !copy.IsDeformable ? Deformed(copy, None) : IO.pure(copy)
            let reversed = xform.Determinant < 0d && shape switch {
                Brep brep => brep.SolidOrientation is BrepSolidOrientation.Outward,
                Mesh mesh => mesh.IsClosed && Conversions.SignedVolume(mesh).Exists(static volume => volume > 0d),
                SubD subdivision => subdivision.IsSolid,
                _ => false,
            }
            from oriented in Calls.Accepted(() => shape.Transform(xform)).Bind(_ => shape switch {
                Brep brep when reversed && brep.SolidOrientation is BrepSolidOrientation.Inward => IO.lift(brep.Flip),
                Mesh mesh when reversed => IO.lift(() => mesh.Flip(vertexNormals: true, faceNormals: true, faceOrientation: true)),
                SubD subdivision when reversed => Calls.Accepted(subdivision.Flip),
                _ => IO.pure(unit),
            })
                | @catch(error => IO.lift(() => Calls.Disposed(Seq(shape).Filter(made => !ReferenceEquals(made, copy)))) >> IO.fail<Unit>(error))
            select shape, xform);

    public static Step<T> Deformable<T>(Option<int> index = default) where T : GeometryBase => new(copy => Deformed(copy, index), index);

    private static IO<T> Deformed<T>(T copy, Option<int> index) where T : GeometryBase
        => IO.lift(copy.MakeDeformable).Bind(ready => ready ? IO.pure(copy) : copy switch {
            Extrusion extrusion when typeof(T).IsAssignableFrom(typeof(Brep)) =>
                Scopes.Transfer(Calls.Of<GeometryBase>(() => extrusion.ToBrep(splitKinkyFaces: false)), static made => IO.lift(Conversions.Cast<T>(made))),
            Extrusion => IO.fail<T>(Fault.Of(RhinoReason.Unsupported, (copy.ObjectType, typeof(T)), index)),
            Surface surface => Scopes.Transfer(Calls.Of<GeometryBase>(surface.ToNurbsSurface), static made => IO.lift(Conversions.Cast<T>(made))),
            Curve curve => Scopes.Transfer(Calls.Of<GeometryBase>(curve.ToNurbsCurve), static made => IO.lift(Conversions.Cast<T>(made))),
            _ => IO.fail<T>(Fault.Of(RhinoReason.Unsupported, copy.ObjectType, index)),
        });

    // --- [COMPONENTS]

    extension(GeometryBase geometry) {
        public Fin<Seq<ComponentIndex>> Within(Seq<ComponentIndex> components) {
            return components.Head.Match<Fin<Seq<ComponentIndex>>>(
                Some: first => components.ForAll(component => component.ComponentIndexType == first.ComponentIndexType)
                    ? Validate(geometry, components, Tested(geometry, first.ComponentIndexType), static component => component)
                    : ValidateMixed(geometry, components),
                None: static () => Seq<ComponentIndex>());

            static Fin<Seq<ComponentIndex>> ValidateMixed(GeometryBase owner, Seq<ComponentIndex> requested) {
                HashMap<ComponentIndexType, Option<Func<int, bool>>> tests = toHashMap(
                    requested.Map(static component => component.ComponentIndexType).Distinct().Map(kind => (kind, Tested(owner, kind))));
                return Calls.Each(requested, (component, at) => Checked(owner, component, component, tests.Find(component.ComponentIndexType).Flatten(), at));
            }
        }

        public Fin<Seq<int>> Within(ComponentIndexType kind, Seq<int> indices)
            => indices.IsEmpty ? Seq<int>() : Validate(geometry, indices, Tested(geometry, kind), index => new ComponentIndex(kind, index));
    }

    private static Fin<Seq<TItem>> Validate<TItem>(GeometryBase geometry, Seq<TItem> items, Option<Func<int, bool>> test, Func<TItem, ComponentIndex> indexed)
        => Calls.Each(items, (item, at) => Checked(geometry, item, indexed(item), test, at));

    private static Fin<TItem> Checked<TItem>(GeometryBase geometry, TItem item, ComponentIndex component, Option<Func<int, bool>> test, int at)
        => test.Match(
            Some: holds => holds(component.Index)
                ? Fin.Succ(item)
                : Fault.Of(RhinoReason.OutOfRange, (component, Geometry: geometry.ObjectType), at),
            None: () => Fault.Of(RhinoReason.Mismatched, (Component: component.ComponentIndexType, Geometry: geometry.ObjectType), at));

    private static Option<Func<int, bool>> Tested(GeometryBase geometry, ComponentIndexType kind)
        => (geometry, kind) switch {
            (Brep brep, ComponentIndexType.BrepVertex) => Below(brep.Vertices.Count),
            (Brep brep, ComponentIndexType.BrepEdge) => Below(brep.Edges.Count),
            (Brep brep, ComponentIndexType.BrepFace) => Below(brep.Faces.Count),
            (Brep brep, ComponentIndexType.BrepTrim) => Below(brep.Trims.Count),
            (Brep brep, ComponentIndexType.BrepLoop) => Below(brep.Loops.Count),
            (Mesh mesh, ComponentIndexType.MeshVertex) => Below(mesh.Vertices.Count),
            (Mesh mesh, ComponentIndexType.MeshTopologyVertex) => Below(mesh.TopologyVertices.Count),
            (Mesh mesh, ComponentIndexType.MeshTopologyEdge) => Below(mesh.TopologyEdges.Count),
            (Mesh mesh, ComponentIndexType.MeshFace) => Below(mesh.Faces.Count),
            (Mesh mesh, ComponentIndexType.MeshNgon) => Below(mesh.Ngons.Count),
            (InstanceReferenceGeometry, ComponentIndexType.InstanceDefinitionPart) => s_nonNegative,
            (PolyCurve polycurve, ComponentIndexType.PolycurveSegment) => Below(polycurve.SegmentCount),
            (PointCloud cloud, ComponentIndexType.PointCloudPoint) => Below(cloud.Count),
            (_, ComponentIndexType.GroupMember) => s_nonNegative,
            (Extrusion extrusion, ComponentIndexType.ExtrusionBottomProfile or ComponentIndexType.ExtrusionTopProfile or ComponentIndexType.ExtrusionWallSurface) =>
                Below(extrusion.ProfileCount),
            (Extrusion extrusion, ComponentIndexType.ExtrusionWallEdge) => Below(2 * extrusion.ProfileCount),
            (Extrusion extrusion, ComponentIndexType.ExtrusionCapSurface) =>
                Some<Func<int, bool>>(index => (index is 0 && extrusion.IsCappedAtBottom) || (index is 1 && extrusion.IsCappedAtTop)),
            (Extrusion, ComponentIndexType.ExtrusionPath) => Some<Func<int, bool>>(static index => index is >= -1 and <= 1),
            (SubD subd, ComponentIndexType.SubdVertex or ComponentIndexType.SubdEdge or ComponentIndexType.SubdFace) =>
                Some<Func<int, bool>>(id => id is not 0 && subd.ComponentFromComponentIndex(new ComponentIndex(kind, id)) is not null),
            (Hatch hatch, ComponentIndexType.HatchLoop) => Below(Native.Available
                ? Native.Value<int>(hatch.ObjectType, count => DocumentNative.rhino_hatch_loop_count((void*)Interop.NativeGeometryConstPointer(hatch), count), hatch)
                    .IfFail(_ => CountHatchLoops(hatch))
                : CountHatchLoops(hatch)),
            (LinearDimension, ComponentIndexType.DimLinearPoint) => s_nonNegative,
            (RadialDimension, ComponentIndexType.DimRadialPoint) => s_nonNegative,
            (AngularDimension, ComponentIndexType.DimAngularPoint) => s_nonNegative,
            (OrdinateDimension, ComponentIndexType.DimOrdinatePoint) => s_nonNegative,
            (TextEntity, ComponentIndexType.DimTextPoint) => s_nonNegative,
            (Centermark, ComponentIndexType.DimCentermarkPoint) => s_nonNegative,
            (Leader leader, ComponentIndexType.DimLeaderPoint) => Below(leader.Points2D.Length),
            _ => None,
        };

    private static int CountHatchLoops(Hatch hatch)
        => hatch.Get2dCurves(outer: true).Concat(hatch.Get2dCurves(outer: false)).Count(static curve => {
            using Curve? held = curve;
            return held is not null;
        });

    private static Option<Func<int, bool>> Below(int count) => Some<Func<int, bool>>(index => index >= 0 && index < count);
}

public static unsafe class EditStage {

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "ConstPointer")]
    private static extern nint ConstPointer(CommonObject value);

    // --- [STAGES]

    public static EditStage<T> InPlace<T>() where T : class => new(Copy: IO.pure, Unchanged: ReferenceEquals, Commit: static (_, staged) => IO.pure(staged));

    public static EditStage<T> Geometry<T>() where T : GeometryBase
        => new(
            Copy: static live => live is SubD original
                ? Calls.Copied(live, copy => Optional(copy as SubD).Iter(edited => edited.CopyEvaluationCache(in original)))
                : Calls.Copied(live),
            Unchanged: Same,
            Commit: static (_, staged) =>
                IO.lift(() => Optional(staged as SubD).Iter(static subd => {
                    subd.UpdateAllTagsAndSectorCoefficients();
                    subd.ClearEvaluationCache();
                })) >> IO.lift(() => staged.IsValidWithLog(out string log) ? Fin.Succ(staged) : Fault.Of(RhinoReason.Invalid, staged.ObjectType, inner: Error.New(log))));

    public static Func<T, T, bool> Archived<T>(Func<T, T?> copy) where T : CommonObject
        => (live, staged) => {
            using T? untouched = copy(live);
            return untouched is not null && Same(untouched, staged);
        };

    public static bool Held<T>(T live, Seq<Step<T>> steps) where T : class => steps.ForAll(step => step.Holds.Exists(holds => holds(live)));

    // --- [EQUALITY]

    public static bool Same<T>(T live, T staged) where T : CommonObject {
        return ReferenceEquals(live, staged) || (live, staged) switch {
            (ObjectAttributes left, ObjectAttributes right) => Native.Available
                ? Native.Value<bool>(nameof(ObjectAttributes), same => DocumentNative.rhino_attributes_same((void*)ConstPointer(left), (void*)ConstPointer(right), same), left, right)
                    .IfFail(_ => AttributesSameManaged(left, right))
                : AttributesSameManaged(left, right),
            (DimensionStyle left, DimensionStyle right) => DimensionStyleSame(left, right),
            (HatchPattern left, HatchPattern right) => Native.Available
                ? Native.Value<bool>(nameof(HatchPattern), same => DocumentNative.rhino_hatchpattern_same((void*)ConstPointer(left), (void*)ConstPointer(right), same), left, right)
                    .IfFail(_ => HatchPatternSameManaged(left, right))
                : HatchPatternSameManaged(left, right),
            (Layer left, Layer right) => LayerSame(left, right),
            (Linetype left, Linetype right) => LinetypeSame(left, right),
            (SectionStyle left, SectionStyle right) => SectionStyleSame(left, right),
            (GeometryBase left, GeometryBase right) => left.GetType() == right.GetType()
                && GeometryBase.GeometryEquals(left, right)
                && UserStringsSame(left.UserStringCount, right.UserStringCount, left.GetUserStrings, right.GetUserStrings)
                && UserDataSame(left, right),
            (PageViewGroup left, PageViewGroup right) => PageViewGroupSame(left, right),
            (Markup left, Markup right) => MarkupSame(left, right),
            (ModelComponent left, ModelComponent right) when left.GetType() == right.GetType() =>
                SameId(left.Id, right.Id) && SameText(left.Name, right.Name) && left.DataCRC(0u) == right.DataCRC(0u) && UserDataSame(left, right),
            _ => false,
        };

        static bool DimensionStyleSame(DimensionStyle left, DimensionStyle right) {
            return SameId(left.Id, right.Id)
                && left.ParentId == right.ParentId
                && SameText(left.Name, right.Name)
                && (Native.Available
                    ? (from leftDigest in Native.Value<rhino_sha1>(nameof(DimensionStyle), hash => DocumentNative.rhino_dimstyle_hash_read((void*)ConstPointer(left), hash), left)
                       from rightDigest in Native.Value<rhino_sha1>(nameof(DimensionStyle), hash => DocumentNative.rhino_dimstyle_hash_read((void*)ConstPointer(right), hash), right)
                       select SameSha1(leftDigest, rightDigest))
                        .IfFail(_ => DimensionStyleContentHash(left) == DimensionStyleContentHash(right))
                    : DimensionStyleContentHash(left) == DimensionStyleContentHash(right))
                && UserStringsSame(left.UserStringCount, right.UserStringCount, left.GetUserStrings, right.GetUserStrings)
                && UserDataSame(left, right);

            static bool SameSha1(rhino_sha1 a, rhino_sha1 b)
                => new ReadOnlySpan<byte>(&a, sizeof(rhino_sha1)).SequenceEqual(new ReadOnlySpan<byte>(&b, sizeof(rhino_sha1)));
        }

        static bool LayerSame(Layer left, Layer right) {
            using SectionStyle? leftSection = left.GetCustomSectionStyle();
            using SectionStyle? rightSection = right.GetCustomSectionStyle();
            bool leftHasOverrides = left.HasPerViewportSettings(Guid.Empty);
            bool rightHasOverrides = right.HasPerViewportSettings(Guid.Empty);
            return SameId(left.Id, right.Id)
                && left.ParentLayerId == right.ParentLayerId
                && SameText(left.Name, right.Name)
                && SameText(left.Description, right.Description)
                && left.IgesLevel == right.IgesLevel
                && SameColor(left.Color, right.Color)
                && SameColor(left.PlotColor, right.PlotColor)
                && SameDouble(left.PlotWeight, right.PlotWeight)
                && left.LinetypeIndex == right.LinetypeIndex
                && left.RenderMaterialIndex == right.RenderMaterialIndex
                && left.SectionStyleIndex == right.SectionStyleIndex
                && left.IsVisible == right.IsVisible
                && left.IsLocked == right.IsLocked
                && left.IsExpanded == right.IsExpanded
                && left.ModelIsVisible == right.ModelIsVisible
                && left.ModelPersistentVisibility == right.ModelPersistentVisibility
                && left.GetPersistentVisibility() == right.GetPersistentVisibility()
                && left.GetPersistentLocking() == right.GetPersistentLocking()
                && left.PerViewportIsVisibleInNewDetails == right.PerViewportIsVisibleInNewDetails
                && leftHasOverrides == rightHasOverrides
                && (!leftHasOverrides || PerViewportLayerSame(left, right))
                && ((leftSection is null && rightSection is null) || (leftSection is not null && rightSection is not null && SectionStyleSame(leftSection, rightSection)))
                && UserStringsSame(left.UserStringCount, right.UserStringCount, left.GetUserStrings, right.GetUserStrings)
                && UserDataSame(left, right);

            static bool PerViewportLayerSame(Layer a, Layer b)
                => OpenViewportIds().ForAll(id => {
                    bool aHas = a.HasPerViewportSettings(id);
                    bool bHas = b.HasPerViewportSettings(id);
                    return aHas == bHas && (!aHas || (
                        SameColor(a.PerViewportColor(id), b.PerViewportColor(id))
                        && SameColor(a.PerViewportPlotColor(id), b.PerViewportPlotColor(id))
                        && SameDouble(a.PerViewportPlotWeight(id), b.PerViewportPlotWeight(id))
                        && a.PerViewportIsVisible(id) == b.PerViewportIsVisible(id)
                        && a.PerViewportPersistentVisibility(id) == b.PerViewportPersistentVisibility(id)));
                });
        }

        static bool PageViewGroupSame(PageViewGroup left, PageViewGroup right)
            => SameId(left.Id, right.Id)
                && SameText(left.Name, right.Name)
                && SameText(left.Description, right.Description)
                && left.IsExpanded == right.IsExpanded
                && left.MemberCount == right.MemberCount
                && Conversions.Rows(left.GetMembers()).Map(static page => page.MainViewport.Id).Strict()
                    == Conversions.Rows(right.GetMembers()).Map(static page => page.MainViewport.Id).Strict()
                && UserStringsSame(left.UserStringCount, right.UserStringCount, left.GetUserStrings, right.GetUserStrings)
                && UserDataSame(left, right);

        static bool MarkupSame(Markup left, Markup right) {
            using ViewportInfo? leftViewport = left.Viewport;
            using ViewportInfo? rightViewport = right.Viewport;
            return SameId(left.Id, right.Id)
                && SameText(left.Name, right.Name)
                && SameText(left.Comments, right.Comments)
                && left.IsPageView == right.IsPageView
                && SameText(left.CreatedBy, right.CreatedBy)
                && SameText(left.ModifiedBy, right.ModifiedBy)
                && left.Created == right.Created
                && left.Modified == right.Modified
                && leftViewport?.Id == rightViewport?.Id
                && (left.GetBackgroundImageBytes() ?? []).AsSpan().SequenceEqual((right.GetBackgroundImageBytes() ?? []).AsSpan())
                && UserDataSame(left, right);
        }
    }

    // --- [HASHING]

    public static UInt128 Hash<T>(T value) where T : CommonObject {
        return value switch {
            ObjectAttributes attributes => Native.Available
                ? Native.Value<uint>(nameof(ObjectAttributes), crc => DocumentNative.rhino_attributes_crc((void*)ConstPointer(attributes), 0u, crc), attributes)
                    .Match(Succ: static crc => ContentKeys.Of(nameof(ObjectAttributes), hash => hash.Integer(crc)), Fail: _ => AttributesHashManaged(attributes))
                : AttributesHashManaged(attributes),
            DimensionStyle style => DimensionStyleHash(style),
            HatchPattern pattern => HatchPatternHash(pattern),
            Layer layer => LayerHash(layer),
            Linetype linetype => ContentKeys.Of(nameof(Linetype), hash => AppendLinetype(hash.Id(linetype.Id), linetype)),
            SectionStyle section => ContentKeys.Of(nameof(SectionStyle), hash => AppendSectionStyle(hash.Id(section.Id), section)),
            GeometryBase geometry => ContentKeys.Of(nameof(GeometryBase), hash => AppendUserData(
                AppendUserStrings(hash.Integer((int)geometry.ObjectType).Integer(geometry.DataCRC(0u)), geometry.UserStringCount, geometry.GetUserStrings), geometry)),
            PageViewGroup group => PageViewGroupHash(group),
            Markup markup => MarkupHash(markup),
            ModelComponent component => ContentKeys.Of(component.GetType().Name,
                hash => AppendUserData(AppendText(hash.Id(component.Id), component.Name).Integer(component.DataCRC(0u)), component)),
            _ => ContentKeys.Of(value.GetType().Name, hash => AppendUserData(hash.Integer(value.GetHashCode()), value)),
        };

        static UInt128 DimensionStyleHash(DimensionStyle style)
            => Native.Available
                ? Native.Value<rhino_sha1>(nameof(DimensionStyle), digest => DocumentNative.rhino_dimstyle_hash_read((void*)ConstPointer(style), digest), style)
                    .Match(
                        Succ: digest => ContentKeys.Of(nameof(DimensionStyle), hash => {
                            rhino_sha1 held = digest;
                            return AppendUserData(
                                AppendUserStrings(
                                    AppendText(hash.Id(style.Id).Id(style.ParentId), style.Name).Bytes(new ReadOnlySpan<byte>(&held, sizeof(rhino_sha1))),
                                    style.UserStringCount, style.GetUserStrings),
                                style);
                        }),
                        Fail: _ => DimensionStyleHashManaged(style))
                : DimensionStyleHashManaged(style);

        static UInt128 HatchPatternHash(HatchPattern pattern)
            => ContentKeys.Of(nameof(HatchPattern), hash => {
                XxHash128 head = AppendText(AppendText(hash.Id(pattern.Id), pattern.Name), pattern.Description)
                    .Integer((int)pattern.FillType).Integer((int)pattern.PatternUnitSystem).Integer(Convert.ToInt32(pattern.AlwaysModelDistances))
                    .Integer(pattern.HatchLineCount);
                XxHash128 lined = toSeq(Enumerable.Range(0, pattern.HatchLineCount)).Fold(head, (held, index) => {
                    using HatchLine? line = pattern.HatchLineAt(index);
                    return line is null
                        ? held.Integer(0)
                        : toSeq(Enumerable.Range(0, line.DashCount)).Fold(
                            held.Integer(1).Number(line.Angle).Number(line.BasePoint.X).Number(line.BasePoint.Y)
                                .Number(line.Offset.X).Number(line.Offset.Y).Integer(line.DashCount),
                            (dashHash, dash) => dashHash.Number(line.DashAt(dash)));
                });
                return AppendUserData(AppendUserStrings(lined, pattern.UserStringCount, pattern.GetUserStrings), pattern);
            });

        static UInt128 LayerHash(Layer layer)
            => ContentKeys.Of(nameof(Layer), hash => {
                bool hasOverrides = layer.HasPerViewportSettings(Guid.Empty);
                XxHash128 head = AppendText(AppendText(hash.Id(layer.Id).Id(layer.ParentLayerId), layer.Name), layer.Description)
                    .Integer(layer.IgesLevel).Integer(layer.Color.ToArgb()).Integer(layer.PlotColor.ToArgb()).Number(layer.PlotWeight)
                    .Integer(layer.LinetypeIndex).Integer(layer.RenderMaterialIndex).Integer(layer.SectionStyleIndex)
                    .Integer(Convert.ToInt32(layer.IsVisible)).Integer(Convert.ToInt32(layer.IsLocked)).Integer(Convert.ToInt32(layer.IsExpanded))
                    .Integer(Convert.ToInt32(layer.ModelIsVisible)).Integer(Convert.ToInt32(layer.ModelPersistentVisibility))
                    .Integer(Convert.ToInt32(layer.GetPersistentVisibility())).Integer(Convert.ToInt32(layer.GetPersistentLocking()))
                    .Integer(Convert.ToInt32(layer.PerViewportIsVisibleInNewDetails)).Integer(Convert.ToInt32(hasOverrides));
                XxHash128 overridden = !hasOverrides
                    ? head
                    : OpenViewportIds().Filter(layer.HasPerViewportSettings).Fold(head, (held, id) => held.Id(id)
                        .Integer(layer.PerViewportColor(id).ToArgb()).Integer(layer.PerViewportPlotColor(id).ToArgb())
                        .Number(layer.PerViewportPlotWeight(id)).Integer(Convert.ToInt32(layer.PerViewportIsVisible(id)))
                        .Integer(Convert.ToInt32(layer.PerViewportPersistentVisibility(id))));
                using SectionStyle? customSection = layer.GetCustomSectionStyle();
                XxHash128 sectioned = customSection is null ? overridden.Integer(0) : AppendSectionStyle(overridden.Integer(1), customSection);
                return AppendUserData(AppendUserStrings(sectioned, layer.UserStringCount, layer.GetUserStrings), layer);
            });

        static UInt128 PageViewGroupHash(PageViewGroup group)
            => ContentKeys.Of(nameof(PageViewGroup), hash => AppendUserData(
                AppendUserStrings(
                    AppendText(AppendText(hash.Id(group.Id), group.Name), group.Description)
                        .Integer(Convert.ToInt32(group.IsExpanded))
                        .Rows(Conversions.Rows(group.GetMembers()).Map(static page => page.MainViewport.Id).Strict(), static (held, id) => held.Id(id)),
                    group.UserStringCount, group.GetUserStrings),
                group));

        static UInt128 MarkupHash(Markup markup)
            => ContentKeys.Of(nameof(Markup), hash => {
                using ViewportInfo? viewport = markup.Viewport;
                return AppendUserData(
                    AppendText(AppendText(AppendText(AppendText(hash.Id(markup.Id), markup.Name), markup.Comments)
                        .Integer(Convert.ToInt32(markup.IsPageView)), markup.CreatedBy), markup.ModifiedBy)
                        .Integer(markup.Created.Ticks).Integer(markup.Modified.Ticks)
                        .Id(viewport?.Id ?? Guid.Empty).Bytes(markup.GetBackgroundImageBytes() ?? []),
                    markup);
            });
    }

    // --- [MANAGED_COMPARATORS]

    private static bool AttributesSameManaged(ObjectAttributes left, ObjectAttributes right) {
        using Linetype? leftLinetype = left.GetCustomLinetype();
        using Linetype? rightLinetype = right.GetCustomLinetype();
        using SectionStyle? leftSection = left.GetCustomSectionStyle();
        using SectionStyle? rightSection = right.GetCustomSectionStyle();
        using MeshingParameters? leftMesh = left.CustomMeshingParameters;
        using MeshingParameters? rightMesh = right.CustomMeshingParameters;
        bool leftHasActive = left.GetActiveInViewportOverrides(out Guid[]? leftActiveIds, out bool leftActive);
        bool rightHasActive = right.GetActiveInViewportOverrides(out Guid[]? rightActiveIds, out bool rightActive);
        return left.ObjectId == right.ObjectId
            && SameText(left.Name, right.Name)
            && SameText(left.Url, right.Url)
            && left.LayerIndex == right.LayerIndex
            && left.LinetypeIndex == right.LinetypeIndex
            && left.MaterialIndex == right.MaterialIndex
            && left.SectionStyleIndex == right.SectionStyleIndex
            && left.DisplayOrder == right.DisplayOrder
            && left.WireDensity == right.WireDensity
            && left.ViewportId == right.ViewportId
            && left.MarkupId == right.MarkupId
            && left.Mode == right.Mode
            && left.Visible == right.Visible
            && left.CastsShadows == right.CastsShadows
            && left.ReceivesShadows == right.ReceivesShadows
            && left.Space == right.Space
            && left.ColorSource == right.ColorSource
            && left.PlotColorSource == right.PlotColorSource
            && left.PlotWeightSource == right.PlotWeightSource
            && left.MaterialSource == right.MaterialSource
            && left.LinetypeSource == right.LinetypeSource
            && left.SectionAttributesSource == right.SectionAttributesSource
            && left.ObjectDecoration == right.ObjectDecoration
            && left.ClippingPlaneLabelStyle == right.ClippingPlaneLabelStyle
            && SameColor(left.ObjectColor, right.ObjectColor)
            && SameColor(left.PlotColor, right.PlotColor)
            && SameDouble(left.PlotWeight, right.PlotWeight)
            && SameDouble(left.LinetypePatternScale, right.LinetypePatternScale)
            && SameColor(left.HatchBackgroundFillColor, right.HatchBackgroundFillColor)
            && SameColor(left.HatchBackgroundFillPrintColor, right.HatchBackgroundFillPrintColor)
            && left.HatchBoundaryVisible == right.HatchBoundaryVisible
            && SameColor(left.HatchBoundaryColor, right.HatchBoundaryColor)
            && SameColor(left.HatchBoundaryPlotColor, right.HatchBoundaryPlotColor)
            && left.HatchBoundaryColorSource == right.HatchBoundaryColorSource
            && left.HatchBoundaryPlotColorSource == right.HatchBoundaryPlotColorSource
            && SameDouble(left.HatchBoundaryPlotWeightMillimeters, right.HatchBoundaryPlotWeightMillimeters)
            && left.DetailBackgroundVisible == right.DetailBackgroundVisible
            && (Seq(Guid.Empty) + OpenViewportIds()).ForAll(viewport =>
                left.HasDisplayModeOverride(viewport) == right.HasDisplayModeOverride(viewport)
                && (!left.HasDisplayModeOverride(viewport) || left.GetDisplayModeOverride(viewport) == right.GetDisplayModeOverride(viewport)))
            && left.EnableCustomMeshingParameters == right.EnableCustomMeshingParameters
            && SamePlane(left.ObjectFrame(), right.ObjectFrame())
            && (left.GetGroupList() ?? []).AsSpan().SequenceEqual((right.GetGroupList() ?? []).AsSpan())
            && SameGuidSet(left.GetHideInDetailOverrides(), right.GetHideInDetailOverrides())
            && leftHasActive == rightHasActive
            && (!leftHasActive || (leftActive == rightActive && SameGuidSet(leftActiveIds, rightActiveIds)))
            && ((leftLinetype is null && rightLinetype is null) || (leftLinetype is not null && rightLinetype is not null && LinetypeSame(leftLinetype, rightLinetype)))
            && ((leftSection is null && rightSection is null) || (leftSection is not null && rightSection is not null && SectionStyleSame(leftSection, rightSection)))
            && ((leftMesh is null && rightMesh is null) || (leftMesh is not null && rightMesh is not null && SameMeshingParameters(leftMesh, rightMesh)))
            && DecalCrcs(left) == DecalCrcs(right)
            && MaterialRefRows(left) == MaterialRefRows(right)
            && UserStringsSame(left.UserStringCount, right.UserStringCount, left.GetUserStrings, right.GetUserStrings)
            && UserDataSame(left, right);

        static bool SameGuidSet(Guid[]? a, Guid[]? b)
            => toSeq(a ?? []).OrderBy(static id => id).SequenceEqual(toSeq(b ?? []).OrderBy(static id => id));

        static bool SamePlane(Plane a, Plane b)
            => a.IsValid == b.IsValid && (!a.IsValid || (
                SameDouble(a.Origin.X, b.Origin.X) && SameDouble(a.Origin.Y, b.Origin.Y) && SameDouble(a.Origin.Z, b.Origin.Z)
                && SameDouble(a.XAxis.X, b.XAxis.X) && SameDouble(a.XAxis.Y, b.XAxis.Y) && SameDouble(a.XAxis.Z, b.XAxis.Z)
                && SameDouble(a.YAxis.X, b.YAxis.X) && SameDouble(a.YAxis.Y, b.YAxis.Y) && SameDouble(a.YAxis.Z, b.YAxis.Z)));

        static bool SameMeshingParameters(MeshingParameters a, MeshingParameters b)
            => SameDouble(a.Tolerance, b.Tolerance) && SameDouble(a.RelativeTolerance, b.RelativeTolerance)
                && SameDouble(a.MinimumTolerance, b.MinimumTolerance) && SameDouble(a.MinimumEdgeLength, b.MinimumEdgeLength)
                && SameDouble(a.MaximumEdgeLength, b.MaximumEdgeLength) && SameDouble(a.GridAspectRatio, b.GridAspectRatio)
                && SameDouble(a.GridAngle, b.GridAngle) && SameDouble(a.GridAmplification, b.GridAmplification)
                && SameDouble(a.RefineAngle, b.RefineAngle) && a.GridMinCount == b.GridMinCount && a.GridMaxCount == b.GridMaxCount
                && a.JaggedSeams == b.JaggedSeams && a.RefineGrid == b.RefineGrid && a.SimplePlanes == b.SimplePlanes
                && a.ComputeCurvature == b.ComputeCurvature && a.ClosedObjectPostProcess == b.ClosedObjectPostProcess
                && a.DoublePrecision == b.DoublePrecision;
    }

    private static UInt128 AttributesHashManaged(ObjectAttributes attributes)
        => ContentKeys.Of(nameof(ObjectAttributes), hash => {
            using Linetype? customLinetype = attributes.GetCustomLinetype();
            using SectionStyle? customSection = attributes.GetCustomSectionStyle();
            using MeshingParameters? customMesh = attributes.CustomMeshingParameters;
            bool hasActive = attributes.GetActiveInViewportOverrides(out Guid[]? activeIds, out bool active);
            Plane frame = attributes.ObjectFrame();
            XxHash128 head = AppendText(AppendText(hash.Id(attributes.ObjectId), attributes.Name), attributes.Url)
                .Integer(attributes.LayerIndex).Integer(attributes.LinetypeIndex).Integer(attributes.MaterialIndex).Integer(attributes.SectionStyleIndex)
                .Integer(attributes.DisplayOrder).Integer(attributes.WireDensity).Id(attributes.ViewportId).Id(attributes.MarkupId)
                .Integer((int)attributes.Mode).Integer(Convert.ToInt32(attributes.Visible))
                .Integer(Convert.ToInt32(attributes.CastsShadows)).Integer(Convert.ToInt32(attributes.ReceivesShadows))
                .Integer((int)attributes.Space).Integer((int)attributes.ColorSource).Integer((int)attributes.PlotColorSource)
                .Integer((int)attributes.PlotWeightSource).Integer((int)attributes.MaterialSource).Integer((int)attributes.LinetypeSource)
                .Integer((int)attributes.SectionAttributesSource).Integer((int)attributes.ObjectDecoration).Integer((int)attributes.ClippingPlaneLabelStyle)
                .Integer(attributes.ObjectColor.ToArgb()).Integer(attributes.PlotColor.ToArgb()).Number(attributes.PlotWeight)
                .Number(attributes.LinetypePatternScale).Integer(attributes.HatchBackgroundFillColor.ToArgb()).Integer(attributes.HatchBackgroundFillPrintColor.ToArgb())
                .Integer(Convert.ToInt32(attributes.HatchBoundaryVisible)).Integer(attributes.HatchBoundaryColor.ToArgb()).Integer(attributes.HatchBoundaryPlotColor.ToArgb())
                .Integer((int)attributes.HatchBoundaryColorSource).Integer((int)attributes.HatchBoundaryPlotColorSource)
                .Number(attributes.HatchBoundaryPlotWeightMillimeters).Integer(Convert.ToInt32(attributes.DetailBackgroundVisible))
                .Rows((Seq(Guid.Empty) + OpenViewportIds()).Filter(attributes.HasDisplayModeOverride).Strict(),
                    (held, viewport) => held.Id(viewport).Id(attributes.GetDisplayModeOverride(viewport)))
                .Integer(Convert.ToInt32(attributes.EnableCustomMeshingParameters))
                .Integer(Convert.ToInt32(frame.IsValid))
                .Number(frame.Origin.X).Number(frame.Origin.Y).Number(frame.Origin.Z)
                .Number(frame.XAxis.X).Number(frame.XAxis.Y).Number(frame.XAxis.Z)
                .Number(frame.YAxis.X).Number(frame.YAxis.Y).Number(frame.YAxis.Z)
                .Rows(toSeq(attributes.GetGroupList() ?? []), static (held, group) => held.Integer(group))
                .Rows(toSeq((attributes.GetHideInDetailOverrides() ?? []).OrderBy(static id => id)), static (held, id) => held.Id(id))
                .Integer(Convert.ToInt32(hasActive))
                .Integer(Convert.ToInt32(hasActive && active))
                .Rows(hasActive ? toSeq((activeIds ?? []).OrderBy(static id => id)) : Seq<Guid>(), static (held, id) => held.Id(id))
                .Rows(DecalCrcs(attributes), static (held, crc) => held.Integer(crc))
                .Rows(MaterialRefRows(attributes), static (held, row) => held.Id(row.PlugIn).Id(row.Front).Id(row.Back)
                    .Integer((int)row.Source).Integer(row.FrontIndex).Integer(row.BackIndex));
            XxHash128 lined = customLinetype is null ? head.Integer(0) : AppendLinetype(head.Integer(1), customLinetype);
            XxHash128 sectioned = customSection is null ? lined.Integer(0) : AppendSectionStyle(lined.Integer(1), customSection);
            XxHash128 meshed = customMesh is null
                ? sectioned.Integer(0)
                : sectioned.Integer(1).Number(customMesh.Tolerance).Number(customMesh.RelativeTolerance).Number(customMesh.MinimumTolerance)
                    .Number(customMesh.MinimumEdgeLength).Number(customMesh.MaximumEdgeLength).Number(customMesh.GridAspectRatio)
                    .Number(customMesh.GridAngle).Number(customMesh.GridAmplification).Number(customMesh.RefineAngle)
                    .Integer(customMesh.GridMinCount).Integer(customMesh.GridMaxCount)
                    .Integer(Convert.ToInt32(customMesh.JaggedSeams)).Integer(Convert.ToInt32(customMesh.RefineGrid))
                    .Integer(Convert.ToInt32(customMesh.SimplePlanes)).Integer(Convert.ToInt32(customMesh.ComputeCurvature))
                    .Integer(Convert.ToInt32(customMesh.ClosedObjectPostProcess)).Integer(Convert.ToInt32(customMesh.DoublePrecision));
            return AppendUserData(AppendUserStrings(meshed, attributes.UserStringCount, attributes.GetUserStrings), attributes);
        });

    private static Seq<int> DecalCrcs(ObjectAttributes attributes)
        => toSeq(attributes.Decals).Map(static decal => {
            using Decal held = decal;
            return held.CRC;
        }).Strict();

    private static Seq<(Guid PlugIn, Guid Front, Guid Back, ObjectMaterialSource Source, int FrontIndex, int BackIndex)> MaterialRefRows(ObjectAttributes attributes)
        => toSeq(attributes.MaterialRefs.Select(static entry => {
            using MaterialRef held = entry.Value;
            return (PlugIn: held.PlugInId, Front: held.FrontFaceMaterialId, Back: held.BackFaceMaterialId,
                Source: held.MaterialSource, FrontIndex: held.FrontFaceMaterialIndex, BackIndex: held.BackFaceMaterialIndex);
        }).OrderBy(static row => row.PlugIn)).Strict();

    private static UInt128 DimensionStyleHashManaged(DimensionStyle style)
        => ContentKeys.Of(nameof(DimensionStyle), hash => AppendUserData(
            AppendUserStrings(
                AppendText(hash.Id(style.Id).Id(style.ParentId), style.Name).Integer(DimensionStyleContentHash(style)),
                style.UserStringCount, style.GetUserStrings),
            style));

    private static UInt128 DimensionStyleContentHash(DimensionStyle style)
        => ContentKeys.Of(nameof(DimensionStyle), hash => AppendText(
            AppendText(
                AppendText(
                    AppendText(
                        hash.Text(style.Font.FamilyName).Text(style.Font.PostScriptName).Text(style.Font.RichTextFontName)
                            .Integer((int)style.Font.Weight).Integer((int)style.Font.Style).Integer((int)style.Font.Stretch)
                            .Integer(Convert.ToInt32(style.Font.Underlined)).Integer(Convert.ToInt32(style.Font.Strikeout)).Number(style.Font.PointSize)
                            .Id(style.ArrowBlockId1).Id(style.ArrowBlockId2).Id(style.LeaderArrowBlockId)
                            .Integer(Convert.ToInt32(style.SuppressExtension1)).Integer(Convert.ToInt32(style.SuppressExtension2))
                            .Integer(Convert.ToInt32(style.SuppressArrow1)).Integer(Convert.ToInt32(style.SuppressArrow2))
                            .Integer(Convert.ToInt32(style.SuppressDimensionLine1)).Integer(Convert.ToInt32(style.SuppressDimensionLine2))
                            .Integer(Convert.ToInt32(style.AlternateUnitsDisplay)).Integer(Convert.ToInt32(style.AlternateBelowLine))
                            .Integer(Convert.ToInt32(style.DrawTextMask)).Integer(Convert.ToInt32(style.FixedExtensionOn))
                            .Integer(Convert.ToInt32(style.LeaderHasLanding)).Integer(Convert.ToInt32(style.DrawForward))
                            .Integer(Convert.ToInt32(style.TextUnderlined)).Integer(Convert.ToInt32(style.ForceDimensionLineBetweenExtensionLines))
                            .Number(style.MaskOffset).Number(style.ExtensionLineExtension).Number(style.ExtensionLineOffset)
                            .Number(style.ArrowLength).Number(style.LeaderArrowLength).Number(style.CentermarkSize)
                            .Number(style.TextGap).Number(style.TextHeight).Number(style.LengthFactor).Number(style.AlternateLengthFactor)
                            .Number(style.ToleranceUpperValue).Number(style.ToleranceLowerValue).Number(style.ToleranceHeightScale)
                            .Number(style.DimensionScale).Number(style.FixedExtensionLength).Number(style.StackHeightScale)
                            .Number(style.Roundoff).Number(style.AlternateRoundoff).Number(style.LeaderLandingLength)
                            .Number(style.LeaderTextRotationRadians)
                            .Integer((int)style.FitText).Integer((int)style.FitArrow)
                            .Integer((int)style.DimensionLengthDisplay).Integer((int)style.AlternateDimensionLengthDisplay)
                            .Integer((int)style.AngleFormat).Integer((int)style.ToleranceFormat)
                            .Integer((int)style.MaskColorSource).Integer((int)style.MaskFrameType).Integer((int)style.StackFractionFormat)
                            .Integer((int)style.ZeroSuppress).Integer((int)style.AlternateZeroSuppress)
                            .Integer((int)style.AngleZeroSuppress).Integer((int)style.ToleranceZeroSuppress)
                            .Integer((int)style.ArrowType1).Integer((int)style.ArrowType2).Integer((int)style.LeaderArrowType)
                            .Integer((int)style.CenterMarkType).Integer((int)style.LeaderContentAngleType)
                            .Integer((int)style.TextVerticalAlignment).Integer((int)style.TextHorizontalAlignment)
                            .Integer((int)style.LeaderTextVerticalAlignment).Integer((int)style.LeaderTextHorizontalAlignment)
                            .Integer((int)style.DimTextLocation).Integer((int)style.DimRadialTextLocation)
                            .Integer((int)style.LeaderCurveType).Integer((int)style.DimTextAngleType).Integer((int)style.DimRadialTextAngleType)
                            .Integer((int)style.TextOrientation).Integer((int)style.LeaderTextOrientation)
                            .Integer((int)style.DimTextOrientation).Integer((int)style.DimRadialTextOrientation)
                            .Integer(style.LengthResolution).Integer(style.AlternateLengthResolution).Integer(style.AngleResolution)
                            .Integer(style.ToleranceResolution).Integer(style.AlternateToleranceResolution)
                            .Integer(style.MaskColor.ToArgb()).Integer(style.DecimalSeparator),
                        style.Prefix),
                    style.Suffix),
                style.AlternatePrefix),
            style.AlternateSuffix));

    private static bool HatchPatternSameManaged(HatchPattern left, HatchPattern right)
        => SameId(left.Id, right.Id)
            && SameText(left.Name, right.Name)
            && SameText(left.Description, right.Description)
            && left.FillType == right.FillType
            && left.PatternUnitSystem == right.PatternUnitSystem
            && left.AlwaysModelDistances == right.AlwaysModelDistances
            && left.HatchLineCount == right.HatchLineCount
            && Enumerable.Range(0, left.HatchLineCount).All(index => {
                using HatchLine? a = left.HatchLineAt(index);
                using HatchLine? b = right.HatchLineAt(index);
                return (a is null && b is null) || (a is not null && b is not null
                    && SameDouble(a.Angle, b.Angle)
                    && SameDouble(a.BasePoint.X, b.BasePoint.X) && SameDouble(a.BasePoint.Y, b.BasePoint.Y)
                    && SameDouble(a.Offset.X, b.Offset.X) && SameDouble(a.Offset.Y, b.Offset.Y)
                    && a.DashCount == b.DashCount
                    && Enumerable.Range(0, a.DashCount).All(dash => SameDouble(a.DashAt(dash), b.DashAt(dash))));
            })
            && UserStringsSame(left.UserStringCount, right.UserStringCount, left.GetUserStrings, right.GetUserStrings)
            && UserDataSame(left, right);

    private static bool LinetypeSame(Linetype left, Linetype right) {
        Point2d[] leftTaper = left.GetTaperPoints() ?? [];
        Point2d[] rightTaper = right.GetTaperPoints() ?? [];
        return SameId(left.Id, right.Id)
            && SameText(left.Name, right.Name)
            && left.LineCapStyle == right.LineCapStyle
            && left.LineJoinStyle == right.LineJoinStyle
            && SameDouble(left.Width, right.Width)
            && left.WidthUnits == right.WidthUnits
            && left.AlwaysModelDistances == right.AlwaysModelDistances
            && left.SegmentCount == right.SegmentCount
            && Enumerable.Range(0, left.SegmentCount).All(index => {
                left.GetSegment(index, out double aLength, out bool aSolid);
                right.GetSegment(index, out double bLength, out bool bSolid);
                return aSolid == bSolid && SameDouble(aLength, bLength);
            })
            && leftTaper.Length == rightTaper.Length
            && Enumerable.Range(0, leftTaper.Length).All(index => SameDouble(leftTaper[index].X, rightTaper[index].X) && SameDouble(leftTaper[index].Y, rightTaper[index].Y))
            && left.HasShapes == right.HasShapes
            && (!left.HasShapes || (
                SameDouble(left.ShapeSpacing, right.ShapeSpacing)
                && SameDouble(left.ShapeGap, right.ShapeGap)
                && SameDouble(left.ShapeLocalOffset.X, right.ShapeLocalOffset.X)
                && SameDouble(left.ShapeLocalOffset.Y, right.ShapeLocalOffset.Y)
                && left.ShapeBounds.IsValid == right.ShapeBounds.IsValid
                && (!left.ShapeBounds.IsValid || (
                    SameDouble(left.ShapeBounds.Min.X, right.ShapeBounds.Min.X)
                    && SameDouble(left.ShapeBounds.Min.Y, right.ShapeBounds.Min.Y)
                    && SameDouble(left.ShapeBounds.Min.Z, right.ShapeBounds.Min.Z)
                    && SameDouble(left.ShapeBounds.Max.X, right.ShapeBounds.Max.X)
                    && SameDouble(left.ShapeBounds.Max.Y, right.ShapeBounds.Max.Y)
                    && SameDouble(left.ShapeBounds.Max.Z, right.ShapeBounds.Max.Z)))))
            && UserStringsSame(left.UserStringCount, right.UserStringCount, left.GetUserStrings, right.GetUserStrings)
            && UserDataSame(left, right);
    }

    private static XxHash128 AppendLinetype(XxHash128 hash, Linetype linetype) {
        XxHash128 head = AppendText(hash, linetype.Name)
            .Integer((int)linetype.LineCapStyle).Integer((int)linetype.LineJoinStyle)
            .Number(linetype.Width).Integer((int)linetype.WidthUnits)
            .Integer(Convert.ToInt32(linetype.AlwaysModelDistances))
            .Integer(linetype.SegmentCount);
        XxHash128 segmented = toSeq(Enumerable.Range(0, linetype.SegmentCount)).Fold(head, (held, index) => {
            linetype.GetSegment(index, out double length, out bool solid);
            return held.Number(length).Integer(Convert.ToInt32(solid));
        });
        XxHash128 tapered = segmented.Rows(toSeq(linetype.GetTaperPoints() ?? []), static (held, pt) => held.Number(pt.X).Number(pt.Y));
        XxHash128 shaped = !linetype.HasShapes
            ? tapered.Integer(0)
            : tapered.Integer(1).Number(linetype.ShapeSpacing).Number(linetype.ShapeGap)
                .Number(linetype.ShapeLocalOffset.X).Number(linetype.ShapeLocalOffset.Y)
                .Integer(Convert.ToInt32(linetype.ShapeBounds.IsValid))
                .Number(linetype.ShapeBounds.Min.X).Number(linetype.ShapeBounds.Min.Y).Number(linetype.ShapeBounds.Min.Z)
                .Number(linetype.ShapeBounds.Max.X).Number(linetype.ShapeBounds.Max.Y).Number(linetype.ShapeBounds.Max.Z);
        return AppendUserData(AppendUserStrings(shaped, linetype.UserStringCount, linetype.GetUserStrings), linetype);
    }

    private static bool SectionStyleSame(SectionStyle left, SectionStyle right) {
        using Linetype? leftBoundary = left.GetBoundaryLinetype();
        using Linetype? rightBoundary = right.GetBoundaryLinetype();
        return SameId(left.Id, right.Id)
            && SameText(left.Name, right.Name)
            && left.BackgroundFillMode == right.BackgroundFillMode
            && SameColor(left.BackgroundFillColor, right.BackgroundFillColor)
            && SameColor(left.BackgroundFillPrintColor, right.BackgroundFillPrintColor)
            && left.BoundaryVisible == right.BoundaryVisible
            && SameDouble(left.BoundaryWidthScale, right.BoundaryWidthScale)
            && SameDouble(left.BoundaryPlotWeightMillimeters, right.BoundaryPlotWeightMillimeters)
            && SameColor(left.BoundaryColor, right.BoundaryColor)
            && SameColor(left.BoundaryPrintColor, right.BoundaryPrintColor)
            && left.SectionFillRule == right.SectionFillRule
            && left.HatchIndex == right.HatchIndex
            && SameDouble(left.HatchScale, right.HatchScale)
            && SameDouble(left.HatchRotationRadians, right.HatchRotationRadians)
            && SameDouble(left.HatchPatternPlotWeightMillimeters, right.HatchPatternPlotWeightMillimeters)
            && SameColor(left.HatchPatternColor, right.HatchPatternColor)
            && SameColor(left.HatchPatternPrintColor, right.HatchPatternPrintColor)
            && left.BoundaryLinetypeIndex == right.BoundaryLinetypeIndex
            && ((leftBoundary is null && rightBoundary is null) || (leftBoundary is not null && rightBoundary is not null && LinetypeSame(leftBoundary, rightBoundary)))
            && UserDataSame(left, right);
    }

    private static XxHash128 AppendSectionStyle(XxHash128 hash, SectionStyle style) {
        using Linetype? boundary = style.GetBoundaryLinetype();
        XxHash128 head = AppendText(hash, style.Name)
            .Integer((int)style.BackgroundFillMode).Integer(style.BackgroundFillColor.ToArgb()).Integer(style.BackgroundFillPrintColor.ToArgb())
            .Integer(Convert.ToInt32(style.BoundaryVisible)).Number(style.BoundaryWidthScale).Number(style.BoundaryPlotWeightMillimeters)
            .Integer(style.BoundaryColor.ToArgb()).Integer(style.BoundaryPrintColor.ToArgb())
            .Integer((int)style.SectionFillRule).Integer(style.HatchIndex).Number(style.HatchScale).Number(style.HatchRotationRadians)
            .Number(style.HatchPatternPlotWeightMillimeters).Integer(style.HatchPatternColor.ToArgb()).Integer(style.HatchPatternPrintColor.ToArgb())
            .Integer(style.BoundaryLinetypeIndex);
        XxHash128 lined = boundary is null ? head.Integer(0) : AppendLinetype(head.Integer(1), boundary);
        return AppendUserData(lined, style);
    }

    // --- [METADATA]

    private static Seq<Guid> OpenViewportIds()
        => !RhinoApp.IsOnMainThread
            ? []
            : toSeq(Conversions.Rows(RhinoDoc.OpenDocuments(includeHeadless: true))
                .Bind(static doc => Conversions.Rows(doc.Views.GetViewList(ViewTypeFilter.All)))
                .Bind(static view => view is RhinoPageView page
                    ? Seq(view.MainViewport.Id) + Conversions.Rows(page.GetDetailViews()).Map(static detail => detail.Id)
                    : Seq(view.MainViewport.Id))
                .Distinct()
                .OrderBy(static id => id)).Strict();

    private static bool UserStringsSame(int leftCount, int rightCount, Func<NameValueCollection?> readLeft, Func<NameValueCollection?> readRight)
        => leftCount == rightCount && (leftCount is 0 || (readLeft(), readRight()) switch {
            (null, null) => true,
            ({ } left, { } right) when left.Count == right.Count =>
                left.AllKeys.All(key => key is not null && right.Get(key) is { } value && string.Equals(left.Get(key), value, StringComparison.Ordinal)),
            _ => false,
        });

    private static XxHash128 AppendUserStrings(XxHash128 hash, int count, Func<NameValueCollection?> read)
        => count is 0 || read() is not { Count: > 0 } strings
            ? hash.Integer(0)
            : toSeq(strings.AllKeys.OfType<string>().OrderBy(static key => key, StringComparer.Ordinal))
                .Fold(hash.Integer(strings.Count), (held, key) => AppendText(held.Text(key), strings.Get(key)));

    private static bool UserDataSame(CommonObject left, CommonObject right)
        => (!left.HasUserData && !right.HasUserData) || UserDataRows(left) == UserDataRows(right);

    private static XxHash128 AppendUserData(XxHash128 hash, CommonObject owner)
        => !owner.HasUserData
            ? hash.Integer(0)
            : UserDataRows(owner).Fold(hash.Integer(1), static (held, row) => held.Id(row.TypeId).Integer(row.DictCount).Integer(row.DictSerial)
                .Number(row.Xform.M00).Number(row.Xform.M01).Number(row.Xform.M02).Number(row.Xform.M03)
                .Number(row.Xform.M10).Number(row.Xform.M11).Number(row.Xform.M12).Number(row.Xform.M13)
                .Number(row.Xform.M20).Number(row.Xform.M21).Number(row.Xform.M22).Number(row.Xform.M23)
                .Number(row.Xform.M30).Number(row.Xform.M31).Number(row.Xform.M32).Number(row.Xform.M33));

    private static Seq<(Guid TypeId, int DictCount, uint DictSerial, Transform Xform)> UserDataRows(CommonObject owner)
        => !owner.HasUserData
            ? []
            : toSeq(owner.UserData.Where(static entry => entry is not null && entry.ShouldWrite)
                .Select(static entry => entry is UserDictionary dictionary
                    ? (TypeId: entry.GetType().GUID, DictCount: dictionary.Dictionary.Count, DictSerial: dictionary.Dictionary.ChangeSerialNumber, Xform: entry.Transform)
                    : (TypeId: entry.GetType().GUID, DictCount: -1, DictSerial: 0u, Xform: entry.Transform))
                .OrderBy(static row => row.TypeId)).Strict();

    private static XxHash128 AppendText(XxHash128 hash, string? value)
        => hash.Rows(Conversions.Present(value).ToSeq(), static (held, text) => held.Text(text));

    private static bool SameId(Guid left, Guid right) => left == right || left == Guid.Empty || right == Guid.Empty;

    private static bool SameText(string? left, string? right)
        => (string.IsNullOrEmpty(left) && string.IsNullOrEmpty(right)) || string.Equals(left, right, StringComparison.Ordinal);

    private static bool SameColor(Color left, Color right) => left.ToArgb() == right.ToArgb();

    private static bool SameDouble(double left, double right)
        => (double.IsNaN(left) && double.IsNaN(right))
            || BitConverter.DoubleToInt64Bits(left is 0d ? 0d : left) == BitConverter.DoubleToInt64Bits(right is 0d ? 0d : right);
}
