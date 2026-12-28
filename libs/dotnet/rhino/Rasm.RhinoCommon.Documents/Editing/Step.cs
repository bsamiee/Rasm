using System.Collections.Concurrent;
using System.Linq.Expressions;
using System.Reflection;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Step<T>(Func<T, IO<T>> Run, object Subject) where T : class {
    public Option<Func<T, bool>> Holds { get; init; }
}

public sealed record EditStage<T>(Func<T, IO<T>> Copy, Func<T, T, bool> Unchanged, Func<T, T, IO<T>> Commit) where T : class {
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
    private static class Accessors<T, TValue> where T : class {
        private static readonly ConcurrentDictionary<Seq<MemberInfo>, (Func<T, TValue> Read, Action<T, TValue> Write)> s_known = new();

        internal static Option<(Func<T, TValue> Read, Action<T, TValue> Write)> Of(Expression<Func<T, TValue>> property) {
            return Path(property.Body).Bind(path => s_known.TryGetValue(path, out (Func<T, TValue> Read, Action<T, TValue> Write) known) ? Some(known) : Compiled(path));

            static Option<Seq<MemberInfo>> Path(Expression body)
                => body switch {
                    ParameterExpression => Seq<MemberInfo>(),
                    MemberExpression { Expression: { } owner, Member: var member } => Path(owner).Map(path => path.Add(member)),
                    UnaryExpression { NodeType: ExpressionType.Convert, Operand: var operand } => Path(operand),
                    _ => None,
                };

            Option<(Func<T, TValue> Read, Action<T, TValue> Write)> Compiled(Seq<MemberInfo> path) {
                ParameterExpression value = Expression.Parameter(typeof(TValue));
                return Assigned(property.Body, value)
                    .Map(body => s_known.GetOrAdd(path, (property.Compile(), Expression.Lambda<Action<T, TValue>>(body, property.Parameters[0], value).Compile())));
            }

            static Option<Expression> Assigned(Expression target, Expression value) {
                return target switch {
                    MemberExpression { Member: PropertyInfo { SetMethod.IsPublic: true } or FieldInfo { IsInitOnly: false, IsLiteral: false }, Expression: { } owner } member =>
                        owner.Type.IsValueType ? Within(owner, member) : Some<Expression>(Expression.Assign(member, value)),
                    _ => None,
                };

                Option<Expression> Within(Expression owner, MemberExpression member) {
                    ParameterExpression held = Expression.Variable(owner.Type);
                    return Assigned(owner, held).Map<Expression>(back => Expression.Block(
                        [held], Expression.Assign(held, owner), Expression.Assign(member.Update(held), value), back));
                }
            }
        }
    }

    private static readonly Option<Func<int, bool>> s_nonNegative = Some<Func<int, bool>>(static index => index >= 0);

    // --- [CONSTRUCTION]

    public static Step<T> Of<T>(Func<T, bool> call, [CallerArgumentExpression(nameof(call))] string expression = "") where T : class
        => Write<T>(target => Calls.Accepted(() => call(target), expression), expression);

    public static Step<T> Then<T>(Func<T, IO<T>> derive, [CallerArgumentExpression(nameof(derive))] string expression = "") where T : class => new(derive, new HostCall(expression));

    public static Step<T> Set<T, TValue>(
        Expression<Func<T, TValue>> property, TValue value, [CallerArgumentExpression(nameof(property))] string expression = "") where T : class {
        HostCall member = new(expression);
        bool listed = !typeof(TValue).IsEnum || typeof(TValue).IsDefined(typeof(FlagsAttribute), inherit: false) || (value is { } named && Enum.IsDefined(typeof(TValue), named));
        return Fault.Unless(listed, RhinoReason.Unsupported, (member, value))
            .Bind(_ => Accessors<T, TValue>.Of(property).ToFin(Fault.Of(RhinoReason.Unwritable, member)))
            .Match(
                Succ: access => Write<T>(target => IO.lift(() => {
                    access.Write(target, value);
                    return Fault.Unless(Took(access.Read(target)), RhinoReason.Declined, (member, value));
                }), expression) with { Holds = Some<Func<T, bool>>(target => Conversions.Same(access.Read(target), value)) },
                Fail: error => Write<T>(_ => IO.fail<Unit>(error), expression));

        bool Took(TValue held)
            => Conversions.Same(held, value) || (held, value) switch {
                (double left, double right) => double.Abs(left - right) <= (float.BitIncrement(1f) - 1f) * double.Abs(right),
                (string left, string right) => left.AsSpan().Trim().SequenceEqual(right.AsSpan().Trim()),
                _ => false,
            };
    }

    public static Step<T> Set<T, TValue>(
        Func<T, TValue> read, Action<T, TValue> write, TValue value, [CallerArgumentExpression(nameof(write))] string expression = "") where T : class
        => Write<T>(target => IO.lift(() => write(target, value)), expression) with { Holds = Some<Func<T, bool>>(target => Conversions.Same(read(target), value)) };

    public static Step<T> Write<T>(Func<T, IO<Unit>> write, [CallerArgumentExpression(nameof(write))] string expression = "") where T : class
        => Then<T>(target => write(target).Map(_ => target), expression);

    public static Step<T> Count<T>(Func<T, long> call, Func<long, bool> accepts, [CallerArgumentExpression(nameof(call))] string expression = "") where T : class
        => Write<T>(target => IO.lift(() => call(target)).Bind(count => IO.lift(Fault.Unless(accepts(count), RhinoReason.Declined, count))), expression);

    public static Step<T> At<T>(ComponentIndexType kind, Seq<int> indices, Func<T, Seq<int>, bool> call, [CallerArgumentExpression(nameof(call))] string expression = "")
        where T : GeometryBase
        => Write<T>(target => IO.lift(() => target.Within(kind, indices).Bind(held => Fault.Unless(call(target, held), RhinoReason.Declined, new HostCall(expression)))), expression);

    // --- [TRANSFORMS]

    public static Step<T> Transformed<T>(Transform xform) where T : GeometryBase
        => new(copy =>
            from shape in copy is Curve or Surface or Extrusion && xform.SimilarityType is TransformSimilarityType.NotSimilarity && !copy.IsDeformable ? Deformed(copy, None) : IO.pure(copy)
            let reversed = xform.Determinant < 0d && shape switch {
                Brep brep => brep.SolidOrientation is BrepSolidOrientation.Outward,
                Mesh mesh => mesh.SolidOrientation() > 0,
                SubD subdivision => subdivision.IsSolid,
                _ => false,
            }
            from oriented in Calls.Accepted(() => shape.Transform(xform)).Bind(_ => shape switch {
                Brep brep when reversed && brep.SolidOrientation is BrepSolidOrientation.Inward => IO.lift(brep.Flip),
                Mesh mesh when reversed => IO.lift(() => mesh.Flip(vertexNormals: true, faceNormals: true, faceOrientation: true, ngonsBoundaryDirection: true)),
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
            return components.Head.Match(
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
                ? Native.Value<int>(hatch.ObjectType, count => DocumentNative.rhino_hatch_loop_count((ON_Geometry*)Interop.NativeGeometryConstPointer(hatch), count), hatch)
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

public static class EditStage {
    public static EditStage<T> InPlace<T>() where T : class => new(Copy: IO.pure, Unchanged: ReferenceEquals, Commit: static (_, staged) => IO.pure(staged));

    public static EditStage<T> Geometry<T>() where T : GeometryBase
        => new(
            Copy: static live => live is SubD original
                ? Calls.Copied(live, copy => Optional(copy as SubD).Iter(edited => edited.CopyEvaluationCache(in original)))
                : Calls.Copied(live),
            Unchanged: ReferenceEquals,
            Commit: static (_, staged) =>
                IO.lift(() => Optional(staged as SubD).Iter(static subd => {
                    subd.UpdateAllTagsAndSectorCoefficients();
                    subd.ClearEvaluationCache();
                })) >> IO.lift(() => staged.IsValidWithLog(out string log) ? Fin.Succ(staged) : Fault.Of(RhinoReason.Invalid, staged.ObjectType, inner: Error.New(log))));

    public static bool Held<T>(T live, Seq<Step<T>> steps) where T : class => steps.ForAll(step => step.Holds.Exists(holds => holds(live)));
}
