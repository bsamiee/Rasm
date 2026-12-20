using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Rhino.Interop;

namespace Taraz.Rhino.Geometry;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class GeometryArguments(CompilationStart start, RhinoCommonSymbols sdk) : ArgumentAnalysis(start) {
    private static readonly ImmutableArray<(string Check, string Prerequisite)> s_prerequisites = [
        ("M:Rhino.Geometry.Brep.IsValidGeometry(System.String@)", "M:Rhino.Geometry.Brep.IsValidTopology(System.String@)"),
        ("M:Rhino.Geometry.Brep.IsValidTolerancesAndFlags(System.String@)", "M:Rhino.Geometry.Brep.IsValidGeometry(System.String@)"),
    ];

    internal IEnumerable<AnalyzerAction> Actions() => [.. Shapes(), .. Transforms()];

    // --- [SHAPES]

    private IEnumerable<AnalyzerAction> Shapes() {
        ISymbol? isPoint = Host.Members("P:Rhino.Geometry.Intersect.IntersectionEvent.IsPoint").SingleOrDefault();
        ISymbol? isOverlap = Host.Members("P:Rhino.Geometry.Intersect.IntersectionEvent.IsOverlap").SingleOrDefault();
        ISymbol? planeProjection = Host.Members("M:Rhino.Geometry.Curve.ProjectToPlane(Rhino.Geometry.Curve,Rhino.Geometry.Plane)").SingleOrDefault();
        ImmutableArray<ISymbol> verticalPlanes = Host.Members("P:Rhino.Geometry.Plane.WorldYZ", "P:Rhino.Geometry.Plane.WorldZX");
        INamedTypeSymbol? curveConstraint = Host.Type("T:Rhino.Geometry.Brep.CurveConstraint");
        ISymbol? continuityField = Host.Members("F:Rhino.Geometry.Brep.CurveConstraint.Continuity").SingleOrDefault();
        ImmutableArray<ISymbol> higherContinuities = Host.Members(
            "F:Rhino.Geometry.Continuity.C1_continuous", "F:Rhino.Geometry.Continuity.C2_continuous", "F:Rhino.Geometry.Continuity.G1_continuous",
            "F:Rhino.Geometry.Continuity.G2_continuous", "F:Rhino.Geometry.Continuity.C1_locus_continuous", "F:Rhino.Geometry.Continuity.C2_locus_continuous",
            "F:Rhino.Geometry.Continuity.G1_locus_continuous", "F:Rhino.Geometry.Continuity.G2_locus_continuous");
        ImmutableArray<ISymbol> validityTests = Host.Members("P:Rhino.Runtime.CommonObject.IsValid", "O:Rhino.Runtime.CommonObject.IsValidWithLog");
        ImmutableArray<ISymbol> legacySweeper = Host.Members("P:Rhino.Geometry.SweepTwoRail.UseLegacySweeper");
        ImmutableDictionary<ISymbol, ISymbol> prerequisites = (
            from row in s_prerequisites
            from check in Host.Members(row.Check)
            from prerequisite in Host.Members(row.Prerequisite)
            select (Check: check, Prerequisite: prerequisite))
            .ToImmutableDictionary(static row => row.Check, static row => row.Prerequisite, SymbolEqualityComparer.Default);
        ImmutableArray<ISymbol> sweeps = [
            .. sdk.Sweeps.OfType<IMethodSymbol>().Where(method => legacySweeper.Any(flag => IsSame(flag.ContainingType, method.ContainingType))
                && method.Parameters is [_, _, _, var first, var second, ..] && SymbolEqualityComparer.Default.Equals(first.Type, second.Type)),
        ];

        bool IsHigherContinuity(DataFlow flow, IOperation value)
            => IsOneOf(TargetSymbol(SkipConversions(value)), higherContinuities)
            || (Variable(SkipConversions(value)) is not null && flow.ReachingDefinitions(value) is { IsEmpty: false } origins
                && origins.All(origin => IsOneOf(TargetSymbol(SkipConversions(origin)), higherContinuities)));

        bool SetsContinuity(DataFlow flow, IOperation step, IOperation creation)
            => step is ISimpleAssignmentOperation { Target: IFieldReferenceOperation { Field: var field, Instance: var instance } }
            && IsSame(field, continuityField)
            && (instance is IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ImplicitReceiver }
                ? FirstAncestor<IObjectCreationOperation>(step)?.Syntax == creation.Syntax
                : instance is not null && flow.ReachingDefinitions(instance).Any(origin => origin.Syntax == creation.Syntax));

        IOperation? HigherContinuity(DataFlow flow, IOperation call, IOperation item)
            => flow.ReachingDefinitions(item) is [IObjectCreationOperation creation]
                ? flow.Before(call, step => SetsContinuity(flow, step, creation)).Nearest.OfType<ISimpleAssignmentOperation>().Select(static write => write.Value).ToImmutableArray() switch {
                    { IsEmpty: false } writes => writes.FirstOrDefault(value => IsHigherContinuity(flow, value)),
                    _ => creation.Arguments.Select(static argument => argument.Value).FirstOrDefault(value => IsHigherContinuity(flow, value)),
                }
                : null;

        return [
            Check<IPropertyReferenceOperation>(Host.Members(
                "P:Rhino.Geometry.Intersect.IntersectionEvent.OverlapA", "P:Rhino.Geometry.Intersect.IntersectionEvent.OverlapB",
                "P:Rhino.Geometry.Intersect.IntersectionEvent.PointA2", "P:Rhino.Geometry.Intersect.IntersectionEvent.PointB2"), (operation, flow)
                => operation.Instance is { } intersection && flow() is var dataFlow
                    && dataFlow.Guarded(operation, (condition, outcome) => SkipConversions(condition) is IPropertyReferenceOperation { Instance: { } tested, Property: var kind }
                        && IsSame(kind, outcome ? isPoint : isOverlap) && dataFlow.SameOrigin(tested, intersection, static _ => true))
                    ? [Ignored(operation, operation.Syntax, "the event is an overlap")]
                    : []),
            Check<IInvocationOperation>(Host.Members("M:Rhino.Geometry.Curve.ClosedCurveOrientation"), (operation, flow)
                => operation.Instance is { } curve && flow() is var dataFlow
                    && dataFlow.ReachingDefinitions(curve) is { IsEmpty: false } projections
                    && projections.All(origin => origin is IInvocationOperation projection && IsSame(projection.TargetMethod, planeProjection) && Argument(projection, 1) is { } plane
                        && dataFlow.ReachingDefinitions(plane) is { IsEmpty: false } planes && planes.All(source => IsOneOf(TargetSymbol(source), verticalPlanes))
                        && (Variable(SkipConversions(plane)) is not { } variable
                            || References(plane, variable).All(static read => !IsWrite(read) && read.Parent is not IInvocationOperation
                                && !(read.Parent is IMemberReferenceOperation member && IsWrite(member)))))
                    && dataFlow.Before(operation, step => step is IInvocationOperation { Instance: { } edited, TargetMethod: var edit }
                        && OverriddenMembersAndSelf(edit).Any(sdk.Edits.Geometry.Contains)
                        && dataFlow.ReachingDefinitions(edited).Any(origin => projections.Contains(origin))).Nearest.IsEmpty
                    ? [Ignored(operation, curve.Syntax, "the projection plane is supplied")]
                    : []),
            Check<IInvocationOperation>(sweeps, (call, flow)
                => call.Instance is { } sweeper && legacySweeper is [var legacy]
                    && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 3 or 4) is { } rail
                    && flow() is var dataFlow && dataFlow.ReachingDefinitions(sweeper) is [IObjectCreationOperation creation]
                    && AssignedValues(dataFlow, call, creation, legacy).All(static value => value.ConstantValue is { HasValue: true, Value: false })
                    ? [Ignored(call, rail.Syntax, $"{legacy.Name} = true")]
                    : []),
            Check<IInvocationOperation>([.. prerequisites.Keys], (call, flow)
                => call.Instance is { } brep && prerequisites.TryGetValue(OriginalDeclaration(call.TargetMethod), out ISymbol? prerequisite)
                    && flow() is var dataFlow
                    && ContainingBody(call).Descendants().OfType<IInvocationOperation>()
                        .Where(test => IsSame(test.TargetMethod, prerequisite) && dataFlow.SameOrigin(test.Instance, brep, static _ => true)).ToImmutableArray() is var tests
                    && !tests.Any(static test => ExplicitParent(test) is IArgumentOperation) && (!tests.IsEmpty || (dataFlow.ReachingDefinitions(brep) is { IsEmpty: false } origins
                        && origins.All(origin => origin is IInvocationOperation or IObjectCreationOperation && InAssemblyOf(TargetSymbol(origin), call.TargetMethod.ContainingType))))
                    && !dataFlow.Guarded(call, (condition, outcome) => outcome && SkipConversions(condition) is var test
                        && (IsSame(TargetSymbol(test), prerequisite) || IsOneOf(TargetSymbol(test), validityTests))
                        && dataFlow.SameOrigin(CallGraph.Instance(test), brep, static _ => true))
                    ? [Ignored(call, brep.Syntax, $"`{prerequisite.Name}` returned true")]
                    : []),
            Check<IOperation>(Host.Members("O:Rhino.Geometry.Brep.CreateVariationalPatch"), (operation, flow)
                => CallGraph.Arguments(operation)
                    .Where(argument => argument.Parameter?.Type is INamedTypeSymbol { TypeArguments: [var item] } && IsSame(item, curveConstraint))
                    .OrderBy(static argument => argument.Parameter?.Ordinal).Skip(1).ToImmutableArray() is { IsEmpty: false } internalConstraints
                    && flow() is var dataFlow
                    ? from continuity in (
                          from curves in internalConstraints
                          from source in dataFlow.ReachingDefinitions(curves.Value)
                          from item in RhinoCommonSymbols.InitializedElements(source)
                          select HigherContinuity(dataFlow, operation, item)).OfType<IOperation>()
                      select Ignored(operation, continuity.Syntax, "the curve is an edge constraint. Internal curves constrain position", continuity)
                    : []),
        ];
    }

    // --- [TRANSFORMS]

    private IEnumerable<AnalyzerAction> Transforms() {
        ISymbol? lowCorner = Host.Members("P:Rhino.Geometry.BoundingBox.Min").SingleOrDefault();
        ISymbol? highCorner = Host.Members("P:Rhino.Geometry.BoundingBox.Max").SingleOrDefault();
        ImmutableArray<ISymbol> pointProducts = Host.Members("M:Rhino.Geometry.Transform.op_Multiply(Rhino.Geometry.Transform,Rhino.Geometry.Point3d)");
        ImmutableArray<ISymbol> axisChanges = Host.Members(
            "O:Rhino.Geometry.Transform.Rotation", "O:Rhino.Geometry.Transform.RotationZYX", "O:Rhino.Geometry.Transform.RotationZYZ",
            "O:Rhino.Geometry.Transform.PlaneToPlane", "O:Rhino.Geometry.Transform.ChangeBasis", "O:Rhino.Display.RhinoViewport.GetTransform",
            "O:Rhino.Geometry.Transform.Mirror", "O:Rhino.Geometry.Transform.Shear", "O:Rhino.Geometry.Transform.PlanarProjection", "O:Rhino.Geometry.Transform.ProjectAlong");
        INamedTypeSymbol? planeType = Host.Type("T:Rhino.Geometry.Plane");
        ImmutableArray<ISymbol> planeTransforms = Host.Members("M:Rhino.Geometry.Plane.Transform(Rhino.Geometry.Transform)");
        ImmutableArray<ISymbol> mirrors = Host.Members("O:Rhino.Geometry.Transform.Mirror");
        ImmutableArray<ISymbol> distances = Host.Members("M:Rhino.Geometry.Point3d.DistanceTo(Rhino.Geometry.Point3d)");
        ImmutableArray<ISymbol> pointTransforms = Host.Members("M:Rhino.Geometry.Point3d.Transform(Rhino.Geometry.Transform)");
        ImmutableArray<ISymbol> rigidTypes = Host.Members(
            "T:Rhino.Geometry.Curve", "T:Rhino.Geometry.ArcCurve", "T:Rhino.Geometry.PolyCurve", "T:Rhino.Geometry.Surface", "T:Rhino.Geometry.RevSurface");
        ImmutableArray<ISymbol> distortions = Host.Members(
            "O:Rhino.Geometry.Transform.Shear", "O:Rhino.Geometry.Transform.PlanarProjection", "O:Rhino.Geometry.Transform.ProjectAlong");
        ImmutableArray<ISymbol> planeScales = Host.Members("M:Rhino.Geometry.Transform.Scale(Rhino.Geometry.Plane,System.Double,System.Double,System.Double)");
        ImmutableArray<ISymbol> deformability = Host.Members("M:Rhino.Geometry.GeometryBase.MakeDeformable", "P:Rhino.Geometry.GeometryBase.IsDeformable");

        (IOperation Transform, IOperation Box)? TransformedCorner(DataFlow flow, IOperation value, ISymbol? corner)
            => flow.ReachingDefinitions(value) is [IBinaryOperation { OperatorMethod: { } product, LeftOperand: var transform, RightOperand: var point }] && IsOneOf(product, pointProducts)
                && flow.ReachingDefinitions(point) is [IPropertyReferenceOperation { Property: var read, Instance: { } box }] && IsSame(read, corner) ? (transform, box) : null;

        bool IsWorldDistance(IOperation origin, DataFlow flow) {
            bool IsMoved(IOperation end)
                => flow.ReachingDefinitions(end).Any(static point => point is IBinaryOperation)
                || !flow.Before(origin, step => step is IInvocationOperation { Instance: { } moved, TargetMethod: var method } && IsOneOf(method, pointTransforms)
                    && IsSame(Variable(SkipConversions(moved)), Variable(SkipConversions(end)))).Nearest.IsEmpty;
            return origin is IInvocationOperation { Instance: { } first } distance && IsOneOf(distance.TargetMethod, distances)
                && Argument(distance, 0) is { } second && !IsMoved(first) && !IsMoved(second);
        }

        static bool Uneven(DataFlow flow, IInvocationOperation scale)
            => scale.Arguments.Where(static argument => argument.Parameter?.Ordinal is > 0)
                .Select(argument => flow.ReachingDefinitions(argument.Value) is [var value] ? ConstantNumber(value) : null)
                .OfType<double>().Distinct().Skip(1).Any();

        return [
            Check<IOperation>(Host.Members("M:Rhino.Geometry.BoundingBox.#ctor(Rhino.Geometry.Point3d,Rhino.Geometry.Point3d)"), (operation, flow)
                => operation is IObjectCreationOperation box && box.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 0)?.Value is { } low
                    && box.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 1)?.Value is { } high && flow() is var dataFlow
                    && TransformedCorner(dataFlow, low, lowCorner) is { } minimum && TransformedCorner(dataFlow, high, highCorner) is { } maximum
                    && dataFlow.SameOrigin(minimum.Transform, maximum.Transform, static _ => true) && dataFlow.SameOrigin(minimum.Box, maximum.Box, static _ => true)
                    && dataFlow.ReachingDefinitions(minimum.Transform).Any(origin => origin is IParameterReferenceOperation || IsOneOf(TargetSymbol(origin), axisChanges))
                    ? [Ignored(operation, low.Syntax, "the transform keeps the axes. `BoundingBox.Transform` bounds all eight corners")]
                    : []),
            Check<IOperation>(Host.Members(
                "O:Rhino.DocObjects.Tables.ObjectTable.AddClippingPlane", "O:Rhino.FileIO.File3dmObjectTable.AddClippingPlane",
                "O:Rhino.Geometry.HiddenLineDrawingParameters.AddClippingPlane", "M:Rhino.Geometry.ClippingPlaneSurface.#ctor(Rhino.Geometry.Plane)"), (operation, flow)
                => CallGraph.Arguments(operation).FirstOrDefault(argument => IsSame(argument.Parameter?.Type, planeType))?.Value is { } clip
                    && Variable(SkipConversions(clip)) is { } plane && flow() is var dataFlow
                    && dataFlow.Before(operation, step => AssignedVariables(step).Contains(plane, SymbolEqualityComparer.Default)
                        || (step is IInvocationOperation or ISimpleAssignmentOperation
                            && CallGraph.Instance(step is ISimpleAssignmentOperation { Target: var target } ? target : step) is { } edited
                            && IsSame(Variable(SkipConversions(edited)), plane))).Nearest is { IsEmpty: false } edits
                    && edits.All(edit => edit is IInvocationOperation move && IsOneOf(move.TargetMethod, planeTransforms) && Argument(move, 0) is { } transform
                        && dataFlow.ReachingDefinitions(transform) is { IsEmpty: false } origins && origins.All(origin => IsOneOf(TargetSymbol(origin), mirrors)))
                    ? [Ignored(operation, clip.Syntax, "the mirrored plane is flipped, as `Plane.Transform` rebuilds its normal from the mirrored axes", clip)]
                    : []),
            Check<IOperation>(Host.Members("M:Rhino.UI.RotationGripUserInterfaceObject.#ctor(Rhino.Geometry.Plane,System.Double)"), (operation, flow)
                => CallGraph.Arguments(operation).FirstOrDefault(static argument => argument.Parameter?.Ordinal is 1)?.Value is { } radius
                    && SkipConversions(radius) is not ILiteralOperation && flow() is var dataFlow
                    && dataFlow.ReachingDefinitions(radius).Any(origin => IsWorldDistance(origin, dataFlow))
                    ? [Ignored(operation, radius.Syntax, "the distance is in pixels", radius)]
                    : []),
            Check<IInvocationOperation>(Host.Members("M:Rhino.Geometry.GeometryBase.Transform(Rhino.Geometry.Transform)"), (call, flow)
                => call.Instance is { } shape && IsOneOf(SkipConversions(shape).Type, rigidTypes) && Argument(call, 0) is { } transform
                    && flow() is var dataFlow
                    && dataFlow.ReachingDefinitions(transform) is { IsEmpty: false } origins
                    && origins.All(origin => IsOneOf(TargetSymbol(origin), distortions)
                        || (origin is IInvocationOperation scale && IsOneOf(scale.TargetMethod, planeScales) && Uneven(dataFlow, scale)))
                    && dataFlow.ReachingDefinitions(shape) is { IsEmpty: false } shapes && shapes.All(origin => IsOneOf(origin.Type, rigidTypes))
                    && dataFlow.Before(call, step => IsOneOf(TargetSymbol(step), deformability)
                        && dataFlow.SameOrigin(CallGraph.Instance(step), shape, static _ => true)).Nearest.IsEmpty
                    ? [Ignored(call, transform.Syntax, "the geometry is deformable. An arc or a revolution needs its NURBS form")]
                    : []),
        ];
    }
}
