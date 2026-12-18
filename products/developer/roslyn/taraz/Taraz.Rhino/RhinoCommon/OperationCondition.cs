using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.RhinoCommon;

// --- [MODELS] --------------------------------------------------------------------------

file sealed record IgnoredArgument(IOperation Site, object Argument, string Condition, object? Subject = null);

file sealed record ArgumentCondition(ImmutableArray<ISymbol> Members, Func<IOperation, DataFlow, IEnumerable<IgnoredArgument>> Find);

// --- [SERVICES] ------------------------------------------------------------------------

file abstract class ConditionTable {
    internal abstract IEnumerable<ArgumentCondition> Rows { get; }

    protected static ImmutableArray<IOperation> AssignedValues(DataFlow flow, IOperation use, IOperation creation, ISymbol property)
        => [
            .. flow.Before(use, step => step is ISimpleAssignmentOperation { Target: IPropertyReferenceOperation target } write
                && IsSame(target.Property, property) && flow.Sets(write, creation)).Nearest.OfType<ISimpleAssignmentOperation>()
                .SelectMany(write => flow.ReachingDefinitions(write.Value)),
        ];
}

// --- [STORED_DATA]

file sealed class StoredData(CompilationStart host, RhinoCommonSymbols sdk) : ConditionTable {
    private readonly INamedTypeSymbol? _userData = host.Type("T:Rhino.DocObjects.Custom.UserData");

    private readonly INamedTypeSymbol? _point = host.Type("T:Rhino.Geometry.Point");

    private readonly ImmutableArray<ISymbol> _typeIds = host.Members($"P:{typeof(Type).FullName}.{nameof(Type.GUID)}");

    private readonly ImmutableArray<ISymbol> _geometryData = host.Members("P:Rhino.Runtime.CommonObject.UserDictionary", "P:Rhino.Runtime.CommonObject.UserData");

    private readonly ImmutableArray<ISymbol> _slotSetters = host.Members("O:Rhino.Render.RenderContent.SetChildSlotParameter");

    private readonly IFieldSymbol? _optional = host.Members("F:Grasshopper2.Parameters.Requirement.MayBeMissing").OfType<IFieldSymbol>().SingleOrDefault();

    private readonly ImmutableArray<ISymbol> _addedInputs = host.Members("P:Grasshopper2.Components.InputAdder.Item(System.Int32)");

    private readonly ImmutableArray<ISymbol> _hiddenInputs = [
        .. host.Type("T:Grasshopper2.Components.ModularInputAdder")?.GetMembers().Where(static member
            => member is IMethodSymbol && member.Name.StartsWith("AddHidden", StringComparison.Ordinal)) ?? [],
    ];

    private bool IsPoint(IOperation geometry) => IsSame(SkipConversions(geometry).Type, _point);

    internal override IEnumerable<ArgumentCondition> Rows
        => [
            new(host.Members("O:Rhino.FileIO.File3dmObject.TryReadUserData"), (operation, _)
                => _userData is not null && operation is IInvocationOperation call && Argument(call, 0) is { } id
                    && SkipConversions(id) is IPropertyReferenceOperation { Instance: ITypeOfOperation { TypeOperand: var type }, Property: var property }
                    && IsOneOf(property, _typeIds) && InheritsFrom(type, _userData) && IsSame(type.ContainingAssembly, host.Compilation.Assembly)
                    ? [new(call, type.Name, "the data is opaque. Read registered classes through UserData.Find")]
                    : []),
            new(host.Members("M:Rhino.Geometry.GeometryBase.DataCRC(System.UInt32)"), (operation, _)
                => operation is IInvocationOperation { Instance: { } geometry } && IsPoint(geometry)
                    ? [new(operation, geometry.Syntax, "point locations are compared separately because the checksum omits them")]
                    : []),
            new(host.Members("M:Rhino.FileIO.File3dmObjectTable.Add(Rhino.Geometry.GeometryBase,Rhino.DocObjects.ObjectAttributes)"), (operation, flow)
                => operation is IInvocationOperation call && Argument(call, 0) is { } geometry && IsPoint(geometry)
                    && !flow.Before(call, step => step is IInvocationOperation { Instance: IPropertyReferenceOperation { Instance: { } owner, Property: var data } }
                        && IsOneOf(data, _geometryData) && flow.SameOrigin(owner, geometry, static _ => false)).Nearest.IsEmpty
                    ? [new(call, geometry.Syntax, "point user data is attached to the stored geometry because Add copies only the location")]
                    : []),
            new([.. sdk.ModeOverrides, .. host.Members("M:Rhino.DocObjects.ObjectAttributes.AddHideInDetailOverride(System.Guid)")], static (operation, _)
                => operation is IInvocationOperation
                    && ExplicitParent(operation) is not (null or IExpressionStatementOperation or ISimpleAssignmentOperation { Target: IDiscardOperation })
                    ? [new(operation, "the return value as a success condition", "the override is read back because a successful insertion returns false")]
                    : []),
            new([.. _slotSetters, .. host.Members("O:Rhino.Render.RenderContent.SetExtraRequirementParameter")], (operation, flow)
                => operation is IInvocationOperation { Instance: { } content } call
                    && !BaseTypesAndSelf(content.Type).SelectMany(static type => type.GetMembers())
                        .Any(member => member.IsOverride && OverriddenMembersAndSelf(member).Any(overridden => IsOneOf(overridden, _slotSetters)))
                    && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Type.SpecialType is SpecialType.System_Object)?.Value is { } value
                    && flow.ReachingDefinitions(value) is { IsEmpty: false } origins
                    && origins.All(static origin => origin.Type is { IsValueType: true } or { SpecialType: SpecialType.System_String })
                    ? [new(call, value.Syntax, "a render parameter reader returned the value, as the base member ignores every other type")]
                    : []),
            new(_hiddenInputs, (operation, _)
                => _optional is not null && operation is IInvocationOperation call && IsResultDiscarded(call)
                    && call.Arguments.FirstOrDefault(argument => IsSame(argument.Parameter?.Type, _optional.ContainingType))
                        is { Value.ConstantValue: { HasValue: true, Value: var requirement } }
                    && !Equals(requirement, _optional.ConstantValue) && !Root(call).Descendants().Any(step => IsOneOf(TargetSymbol(step), _addedInputs))
                    ? [new(call, (Argument(call, 0) ?? call).Syntax, "the returned parameter is given a value, as an empty required input stops the component from running")]
                    : []),
        ];
}

// --- [MESHES]

file sealed class MeshReports(CompilationStart host, RhinoCommonSymbols sdk) : ConditionTable {
    private readonly ImmutableArray<ISymbol> _operations = host.Members(
        "O:Rhino.Geometry.Mesh.Split", "O:Rhino.Geometry.Mesh.SelfSplit", "O:Rhino.Geometry.Mesh.CreateBooleanUnion",
        "O:Rhino.Geometry.Mesh.CreateBooleanDifference", "O:Rhino.Geometry.Mesh.CreateBooleanIntersection", "O:Rhino.Geometry.Mesh.CreateBooleanSplit");

    private readonly ILookup<ISymbol, ISymbol> _requests = (
        from row in sdk.MeshReports
        from output in row.Outputs
        from request in row.Requests
        select (Output: output, Request: request)).ToLookup(static row => row.Output, static row => row.Request, SymbolEqualityComparer.Default);

    private readonly INamedTypeSymbol? _token = host.Type(typeof(CancellationToken));

    private readonly ImmutableArray<ISymbol> _noToken = host.Members($"P:{typeof(CancellationToken).FullName}.{nameof(CancellationToken.None)}");

    // --- [STORAGE]

    private static bool IsOptions(DataFlow flow, IArgumentOperation argument, IOperation creation) => flow.ReachingDefinitions(argument.Value) is [var source] && source.Syntax == creation.Syntax;

    private IEnumerable<IInvocationOperation> ScheduledOperations(DataFlow flow, IInvocationOperation launch)
        => from argument in launch.Arguments
           where argument.Parameter?.Type.TypeKind is TypeKind.Delegate
           from task in flow.ReachingDefinitions(argument.Value).OfType<IAnonymousFunctionOperation>()
           from call in task.Body.Descendants(static child => child is not (IAnonymousFunctionOperation or ILocalFunctionOperation)).OfType<IInvocationOperation>()
           where IsOneOf(call.TargetMethod, _operations)
           select call;

    private bool IsSharedWithWorker(DataFlow flow, IInvocationOperation site, IOperation storage, ISymbol request) {
        bool StartsWorker(IOperation step)
            => step is IInvocationOperation launch && IsOneOf(launch.TargetMethod, sdk.Backgrounds)
            && ScheduledOperations(flow, launch).Any(call => call.Arguments.Any(argument => IsOptions(flow, argument, storage)));
        bool AwaitsWorker(IOperation step) => step is IAwaitOperation wait && flow.ReachingDefinitions(wait.Operation) is [var task] && StartsWorker(task);
        return AssignedValues(flow, site, storage, request).Any(static value => value.ConstantValue is { HasValue: true, Value: true })
            && flow.Before(site, step => step.Syntax == storage.Syntax || StartsWorker(step) || AwaitsWorker(step)).Nearest.Any(StartsWorker);
    }

    // --- [REDUCTION]

    private bool IsObserver(IOperation value)
        => value switch {
            IDefaultValueOperation or { ConstantValue: { HasValue: true, Value: null } } => false,
            IObjectCreationOperation { Type: { } type, Arguments: [] or [{ Value.ConstantValue: { HasValue: true, Value: false } }] } when IsSame(type, _token) => false,
            _ => !IsOneOf(TargetSymbol(value), _noToken),
        };

    private IOperation? SetObserver(DataFlow flow, IOperation call, IOperation options, ISymbol observer)
        => flow.Before(call, step => step is ISimpleAssignmentOperation { Target: IPropertyReferenceOperation target } write
            && IsSame(target.Property, observer) && flow.Sets(write, options)) is ( { IsEmpty: false } writes, false)
            ? writes.OfType<ISimpleAssignmentOperation>()
                .FirstOrDefault(write => flow.ReachingDefinitions(write.Value) is { IsEmpty: false } values && values.All(IsObserver))?.Target
            : null;

    // --- [CONDITIONS]

    internal override IEnumerable<ArgumentCondition> Rows
        => [
            new([.. _operations, .. sdk.Backgrounds], (operation, flow)
                => from site in new[] { operation }.OfType<IInvocationOperation>()
                   from call in IsOneOf(site.TargetMethod, _operations) ? [site] : ScheduledOperations(flow, site)
                   from options in (
                       from argument in call.Arguments
                       from request in sdk.MeshReports.SelectMany(static row => row.Requests)
                       where InheritsFrom(argument.Parameter?.Type, request.ContainingType)
                           && flow.ReachingDefinitions(argument.Value) is [IObjectCreationOperation storage]
                           && !site.Syntax.Span.Contains(storage.Syntax.Span) && IsSharedWithWorker(flow, site, storage, request)
                       select argument.Value).Take(1)
                   select new IgnoredArgument(call, options.Syntax, "each concurrent operation has its own report storage", DisplayName(call.TargetMethod))),
            new([.. _requests.Select(static row => row.Key)], (operation, flow)
                => operation is IPropertyReferenceOperation { Instance: { } options, Property: var output }
                    && (ExplicitParent(operation) switch {
                        IArrayElementReferenceOperation { ArrayReference: var array } => array,
                        IForEachLoopOperation { Collection: var collection } => collection,
                        { } use => CallGraph.Instance(use),
                        _ => null,
                    }) is { } content && SkipConversions(content) == operation
                    && flow.ReachingDefinitions(options) is [IObjectCreationOperation creation] && _requests[OriginalDeclaration(output)].FirstOrDefault() is { } request
                    && flow.Before(operation, step => step is IInvocationOperation call && IsOneOf(call.TargetMethod, _operations)
                        && call.Arguments.Any(argument => IsSame(argument.Parameter?.Type, options.Type) && IsOptions(flow, argument, creation))).Nearest is var calls
                    && calls.All(call => AssignedValues(flow, call, creation, request).All(static value => value.ConstantValue is { HasValue: true, Value: false }))
                    ? [new(operation, operation.Syntax,
                        calls.IsEmpty ? "the options are passed to a mesh operation with the report enabled" : $"{request.Name} = true", creation.Syntax)]
                    : []),
            new(host.Members("M:Rhino.Geometry.Mesh.Reduce(Rhino.Geometry.ReduceMeshParameters,System.Boolean)"), (operation, flow)
                => operation is IInvocationOperation call && Argument(call, 1) is { ConstantValue: { HasValue: true, Value: true } } && Argument(call, 0) is { } parameters
                    && flow.ReachingDefinitions(parameters) is [IObjectCreationOperation options]
                    ? from observer in sdk.ReductionObservers
                      from target in new[] { SetObserver(flow, call, options, observer) }.OfType<IOperation>()
                      select new IgnoredArgument(call, target.Syntax, "threaded: false")
                    : []),
        ];
}

// --- [BLOCKS]

file sealed class BlockRemovals(CompilationStart host) : ConditionTable {
    private readonly INamedTypeSymbol? _definition = host.Type("T:Rhino.DocObjects.InstanceDefinition");

    private readonly ImmutableArray<ISymbol> _indexes = host.Members("P:Rhino.DocObjects.InstanceDefinition.Index");

    private readonly ImmutableArray<ISymbol> _removals = host.Members(
        "O:Rhino.DocObjects.Tables.InstanceDefinitionTable.Delete", "M:Rhino.DocObjects.Tables.InstanceDefinitionTable.Purge(System.Int32)");

    private readonly ImmutableArray<ISymbol> _useTests = host.Members("M:Rhino.DocObjects.InstanceDefinition.InUse(System.Int32)");

    private readonly ImmutableArray<ISymbol> _nestingReads = host.Members(
        "O:Rhino.DocObjects.InstanceDefinition.GetReferences", "O:Rhino.DocObjects.InstanceDefinition.GetContainers",
        "O:Rhino.DocObjects.InstanceDefinition.UsesDefinition", "O:Rhino.DocObjects.InstanceDefinition.UseCount");

    private readonly ImmutableArray<ISymbol> _filters = host.Members($"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Where)}");

    private readonly ImmutableArray<ISymbol> _copies = host.Members(
        $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.ToArray)}", $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.ToList)}");

    private bool ChecksNesting(IOperation operation)
        => operation switch {
            IInvocationOperation test when IsOneOf(test.TargetMethod, _useTests) => Argument(test, 0)?.ConstantValue is not { HasValue: true, Value: 0 },
            IInvocationOperation read => IsOneOf(read.TargetMethod, _nestingReads),
            IArgumentOperation { Parent: (IPropertyReferenceOperation or IInvocationOperation { Type.SpecialType: SpecialType.System_Boolean }) and var use, Value: var value }
                => value.Type?.SpecialType is not SpecialType.System_String && !IsOneOf(TargetSymbol(use), _removals)
                    && value.DescendantsAndSelf().Any(part => IsSame(part.Type, _definition)),
            _ => false,
        };

    private static bool IsRejected(IOperation condition, IOperation test)
        => SkipConversions(condition) switch {
            IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var operand } => SkipConversions(operand) == test,
            IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalAnd, LeftOperand: var left, RightOperand: var right } => IsRejected(left, test) || IsRejected(right, test),
            _ => false,
        };

    private bool IsFiltered(DataFlow flow, IOperation block, IInvocationOperation test)
        => flow.ReachingDefinitions(block) is [IVariableDeclaratorOperation { Parent: IForEachLoopOperation { Collection: var rows } }]
        && TraverseBreadthFirst(flow.ReachingDefinitions(rows), step => step is IInvocationOperation call
                && (IsOneOf(call.TargetMethod, _filters) || IsOneOf(call.TargetMethod, _copies)) && Receiver(call) is { } source ? flow.ReachingDefinitions(source) : [])
            .OfType<IInvocationOperation>().Any(filter => IsOneOf(filter.TargetMethod, _filters) && Argument(filter, 1) is { } predicate && Lambda(predicate) is { } selector
                && test.Instance is { } tested && IsSame(Variable(SkipConversions(tested)), selector.Symbol.Parameters[0])
                && SingleOperation(selector.Body) is { } condition && IsRejected(condition, test));

    internal override IEnumerable<ArgumentCondition> Rows
        => [
            new(_removals, (operation, flow)
                => operation is IInvocationOperation call && Argument(call, 0) is { } value && Root(call).Descendants().ToImmutableArray() is var steps && !steps.Any(ChecksNesting)
                    && (IsSame(SkipConversions(value).Type, _definition) ? value
                        : flow.ReachingDefinitions(value) is [IPropertyReferenceOperation { Instance: { } owner, Property: var property }] && IsOneOf(property, _indexes) ? owner
                        : null) is { } block
                    && steps.OfType<IInvocationOperation>().FirstOrDefault(test => IsOneOf(test.TargetMethod, _useTests) && (IsFiltered(flow, block, test)
                        || (flow.SameOrigin(test.Instance, block, static _ => false)
                            && flow.Guarded(call, (condition, outcome) => !outcome && SkipConversions(condition).Syntax == test.Syntax)))) is { } useTest
                    ? [new(call, useTest.Syntax, "`InUse(2)` is also false")]
                    : []),
        ];
}

// --- [CURVES_AND_SURFACES]

file sealed class ShapeInputs(CompilationStart host, RhinoCommonSymbols sdk) : ConditionTable {
    private readonly ISymbol? _isPoint = host.Members("P:Rhino.Geometry.Intersect.IntersectionEvent.IsPoint").SingleOrDefault();

    private readonly ISymbol? _isOverlap = host.Members("P:Rhino.Geometry.Intersect.IntersectionEvent.IsOverlap").SingleOrDefault();

    private readonly ISymbol? _planeProjection = host.Members("M:Rhino.Geometry.Curve.ProjectToPlane(Rhino.Geometry.Curve,Rhino.Geometry.Plane)").SingleOrDefault();

    private readonly ImmutableArray<ISymbol> _verticalPlanes = host.Members("P:Rhino.Geometry.Plane.WorldYZ", "P:Rhino.Geometry.Plane.WorldZX");

    private readonly INamedTypeSymbol? _curveConstraint = host.Type("T:Rhino.Geometry.Brep.CurveConstraint");

    private readonly ImmutableArray<ISymbol> _higherContinuities = host.Members(
        "F:Rhino.Geometry.Continuity.C1_continuous", "F:Rhino.Geometry.Continuity.C2_continuous", "F:Rhino.Geometry.Continuity.G1_continuous",
        "F:Rhino.Geometry.Continuity.G2_continuous", "F:Rhino.Geometry.Continuity.C1_locus_continuous", "F:Rhino.Geometry.Continuity.C2_locus_continuous",
        "F:Rhino.Geometry.Continuity.G1_locus_continuous", "F:Rhino.Geometry.Continuity.G2_locus_continuous");

    private readonly ImmutableArray<ISymbol> _validityTests = host.Members("P:Rhino.Runtime.CommonObject.IsValid", "O:Rhino.Runtime.CommonObject.IsValidWithLog");

    private readonly ImmutableDictionary<ISymbol, ISymbol> _prerequisites = (
        from row in new[] {
            (Check: "M:Rhino.Geometry.Brep.IsValidGeometry(System.String@)", Prerequisite: "M:Rhino.Geometry.Brep.IsValidTopology(System.String@)"),
            (Check: "M:Rhino.Geometry.Brep.IsValidTolerancesAndFlags(System.String@)", Prerequisite: "M:Rhino.Geometry.Brep.IsValidGeometry(System.String@)"),
        }
        from check in host.Members(row.Check)
        from prerequisite in host.Members(row.Prerequisite)
        select (Check: check, Prerequisite: prerequisite))
        .ToImmutableDictionary(static row => row.Check, static row => row.Prerequisite, SymbolEqualityComparer.Default);

    private readonly ImmutableArray<IParameterSymbol> _railParameters = [
        .. from extended in sdk.RailSweeps.OfType<IMethodSymbol>()
           from ordinary in extended.ContainingType.GetMembers(extended.Name).OfType<IMethodSymbol>()
           where extended.Parameters.Length == ordinary.Parameters.Length + 2 && IsSame(extended.Parameters[2].Type, ordinary.Parameters[2].Type)
               && extended.Parameters.Skip(5).Select(static parameter => parameter.Type)
                   .SequenceEqual(ordinary.Parameters.Skip(3).Select(static parameter => parameter.Type), SymbolEqualityComparer.Default)
           from parameter in extended.Parameters.Skip(3).Take(2)
           select parameter,
    ];

    internal override IEnumerable<ArgumentCondition> Rows
        => [
            new(host.Members(
                    "P:Rhino.Geometry.Intersect.IntersectionEvent.OverlapA", "P:Rhino.Geometry.Intersect.IntersectionEvent.OverlapB",
                    "P:Rhino.Geometry.Intersect.IntersectionEvent.PointA2", "P:Rhino.Geometry.Intersect.IntersectionEvent.PointB2"), (operation, flow)
                => operation is IPropertyReferenceOperation { Instance: { } intersection }
                    && flow.Guarded(operation, (condition, outcome) => SkipConversions(condition) is IPropertyReferenceOperation { Instance: { } tested, Property: var kind }
                        && IsSame(kind, outcome ? _isPoint : _isOverlap) && flow.SameOrigin(tested, intersection, static _ => false))
                    ? [new(operation, operation.Syntax, "the event is an overlap")]
                    : []),
            new(host.Members("M:Rhino.Geometry.Curve.ClosedCurveOrientation"), (operation, flow)
                => operation is IInvocationOperation { Instance: { } curve } && flow.ReachingDefinitions(curve) is { IsEmpty: false } projections
                    && projections.All(origin => origin is IInvocationOperation projection && IsSame(projection.TargetMethod, _planeProjection) && Argument(projection, 1) is { } plane
                        && flow.ReachingDefinitions(plane) is { IsEmpty: false } planes && planes.All(source => IsOneOf(TargetSymbol(source), _verticalPlanes))
                        && (Variable(SkipConversions(plane)) is not { } variable
                            || References(plane, variable).All(static read => read.Parent is not (IInvocationOperation or IMemberReferenceOperation))))
                    && flow.Before(operation, step => step is IInvocationOperation { Instance: { } edited, TargetMethod: var edit }
                        && OverriddenMembersAndSelf(edit).Any(member => IsOneOf(member, sdk.GeometryEdits))
                        && flow.ReachingDefinitions(edited).Any(origin => projections.Contains(origin))).Nearest.IsEmpty
                    ? [new(operation, curve.Syntax, "the projection plane is supplied")]
                    : []),
            new([.. _railParameters.Select(static parameter => parameter.ContainingSymbol).Distinct(SymbolEqualityComparer.Default)], (operation, flow)
                => operation is IInvocationOperation { Instance: { } sweeper } call && sdk.LegacySweeper is [var legacy]
                    && call.Arguments.FirstOrDefault(argument => IsOneOf(argument.Parameter, _railParameters)) is { } rail
                    && flow.ReachingDefinitions(sweeper) is [IObjectCreationOperation creation]
                    && AssignedValues(flow, call, creation, legacy).All(static value => value.ConstantValue is { HasValue: true, Value: false })
                    ? [new(call, rail.Syntax, $"{legacy.Name} = true")]
                    : []),
            new([.. _prerequisites.Keys], (operation, flow)
                => operation is IInvocationOperation { Instance: { } brep } call && _prerequisites.TryGetValue(OriginalDeclaration(call.TargetMethod), out ISymbol? prerequisite)
                    && Root(call).Descendants().OfType<IInvocationOperation>()
                        .Where(test => IsSame(test.TargetMethod, prerequisite) && flow.SameOrigin(test.Instance, brep, static _ => false)).ToImmutableArray() is var tests
                    && !tests.Any(static test => ExplicitParent(test) is IArgumentOperation) && (!tests.IsEmpty || (flow.ReachingDefinitions(brep) is { IsEmpty: false } origins
                        && origins.All(origin => origin is IInvocationOperation or IObjectCreationOperation && InAssemblyOf(TargetSymbol(origin), call.TargetMethod.ContainingType))))
                    && !flow.Guarded(call, (condition, outcome) => outcome && SkipConversions(condition) is var test
                        && (IsSame(TargetSymbol(test), prerequisite) || IsOneOf(TargetSymbol(test), _validityTests))
                        && flow.SameOrigin(CallGraph.Instance(test), brep, static _ => false))
                    ? [new(call, brep.Syntax, $"`{prerequisite.Name}` returned true")]
                    : []),
            new(host.Members("O:Rhino.Geometry.Brep.CreateVariationalPatch"), (operation, flow)
                => from curves in CallGraph.Arguments(operation)
                       .Where(argument => argument.Parameter?.Type is INamedTypeSymbol { TypeArguments: [var item] } && IsSame(item, _curveConstraint))
                       .OrderBy(static argument => argument.Parameter?.Ordinal).Skip(1)
                   from source in flow.ReachingDefinitions(curves.Value)
                   from item in source switch {
                       ICollectionExpressionOperation list => list.Elements,
                       IArrayCreationOperation { Initializer.ElementValues: var values } => values,
                       _ => [],
                   }
                   from argument in CallGraph.Arguments(SkipConversions(item))
                   where IsOneOf(TargetSymbol(SkipConversions(argument.Value)), _higherContinuities)
                   select new IgnoredArgument(argument.Value, argument.Value.Syntax, "the curve is an edge constraint. Internal curves constrain position")),
        ];
}

// --- [TRANSFORMS]

file sealed class TransformInputs(CompilationStart host) : ConditionTable {
    private readonly ISymbol? _minimum = host.Members("P:Rhino.Geometry.BoundingBox.Min").SingleOrDefault();

    private readonly ISymbol? _maximum = host.Members("P:Rhino.Geometry.BoundingBox.Max").SingleOrDefault();

    private readonly ImmutableArray<ISymbol> _pointProducts = host.Members("M:Rhino.Geometry.Transform.op_Multiply(Rhino.Geometry.Transform,Rhino.Geometry.Point3d)");

    private readonly ImmutableArray<ISymbol> _rotations = host.Members(
        "O:Rhino.Geometry.Transform.Rotation", "O:Rhino.Geometry.Transform.RotationZYX", "O:Rhino.Geometry.Transform.RotationZYZ",
        "O:Rhino.Geometry.Transform.PlaneToPlane", "O:Rhino.Geometry.Transform.ChangeBasis", "O:Rhino.Display.RhinoViewport.GetTransform");

    private readonly INamedTypeSymbol? _plane = host.Type("T:Rhino.Geometry.Plane");

    private readonly ImmutableArray<ISymbol> _planeTransforms = host.Members("M:Rhino.Geometry.Plane.Transform(Rhino.Geometry.Transform)");

    private readonly ImmutableArray<ISymbol> _mirrors = host.Members("O:Rhino.Geometry.Transform.Mirror");

    private readonly ImmutableArray<ISymbol> _distances = host.Members("M:Rhino.Geometry.Point3d.DistanceTo(Rhino.Geometry.Point3d)");

    private readonly ImmutableArray<ISymbol> _pointTransforms = host.Members("M:Rhino.Geometry.Point3d.Transform(Rhino.Geometry.Transform)");

    private readonly ImmutableArray<ISymbol> _rigidTypes = host.Members(
        "T:Rhino.Geometry.Curve", "T:Rhino.Geometry.ArcCurve", "T:Rhino.Geometry.PolyCurve", "T:Rhino.Geometry.Surface", "T:Rhino.Geometry.RevSurface");

    private readonly ImmutableArray<ISymbol> _distortions = host.Members(
        "O:Rhino.Geometry.Transform.Shear", "O:Rhino.Geometry.Transform.PlanarProjection", "O:Rhino.Geometry.Transform.ProjectAlong");

    private readonly ImmutableArray<ISymbol> _planeScales = host.Members("M:Rhino.Geometry.Transform.Scale(Rhino.Geometry.Plane,System.Double,System.Double,System.Double)");

    private readonly ImmutableArray<ISymbol> _deformability = host.Members("M:Rhino.Geometry.GeometryBase.MakeDeformable", "P:Rhino.Geometry.GeometryBase.IsDeformable");

    private (IOperation Transform, IOperation Box)? TransformedCorner(DataFlow flow, IOperation value, ISymbol? corner)
        => flow.ReachingDefinitions(value) is [IBinaryOperation { OperatorMethod: { } product, LeftOperand: var transform, RightOperand: var point }] && IsOneOf(product, _pointProducts)
            && flow.ReachingDefinitions(point) is [IPropertyReferenceOperation { Property: var read, Instance: { } box }] && IsSame(read, corner) ? (transform, box) : null;

    private bool IsWorldDistance(IOperation origin, DataFlow flow) {
        bool IsMoved(IOperation end)
            => flow.ReachingDefinitions(end).Any(static point => point is IBinaryOperation)
            || !flow.Before(origin, step => step is IInvocationOperation { Instance: { } moved, TargetMethod: var method } && IsOneOf(method, _pointTransforms)
                && IsSame(Variable(SkipConversions(moved)), Variable(SkipConversions(end)))).Nearest.IsEmpty;
        return origin is IInvocationOperation distance && IsOneOf(distance.TargetMethod, _distances)
            && !new[] { distance.Instance, Argument(distance, 0) }.OfType<IOperation>().Any(IsMoved);
    }

    internal override IEnumerable<ArgumentCondition> Rows
        => [
            new(host.Members("M:Rhino.Geometry.BoundingBox.#ctor(Rhino.Geometry.Point3d,Rhino.Geometry.Point3d)"), (operation, flow)
                => operation is IObjectCreationOperation { Arguments: [{ Value: var low }, { Value: var high }] }
                    && TransformedCorner(flow, low, _minimum) is { } minimum && TransformedCorner(flow, high, _maximum) is { } maximum
                    && flow.SameOrigin(minimum.Transform, maximum.Transform, static _ => false) && flow.SameOrigin(minimum.Box, maximum.Box, static _ => false)
                    && flow.ReachingDefinitions(minimum.Transform).Any(origin => origin is IParameterReferenceOperation || IsOneOf(TargetSymbol(origin), _rotations))
                    ? [new(operation, low.Syntax, "the transform keeps the axes. `BoundingBox.Transform` bounds all eight corners")]
                    : []),
            new(host.Members(
                    "O:Rhino.DocObjects.Tables.ObjectTable.AddClippingPlane", "O:Rhino.FileIO.File3dmObjectTable.AddClippingPlane",
                    "O:Rhino.Geometry.HiddenLineDrawingParameters.AddClippingPlane", "M:Rhino.Geometry.ClippingPlaneSurface.#ctor(Rhino.Geometry.Plane)"), (operation, flow)
                => CallGraph.Arguments(operation).FirstOrDefault(argument => IsSame(argument.Parameter?.Type, _plane))?.Value is { } clip
                    && Variable(SkipConversions(clip)) is { } plane
                    && flow.Before(operation, step => AssignedVariables(step).Contains(plane, SymbolEqualityComparer.Default)
                        || (step is IInvocationOperation or ISimpleAssignmentOperation
                            && CallGraph.Instance(step is ISimpleAssignmentOperation { Target: var target } ? target : step) is { } edited
                            && IsSame(Variable(SkipConversions(edited)), plane))).Nearest is { IsEmpty: false } edits
                    && edits.All(edit => edit is IInvocationOperation move && IsOneOf(move.TargetMethod, _planeTransforms) && Argument(move, 0) is { } transform
                        && flow.ReachingDefinitions(transform) is { IsEmpty: false } origins && origins.All(origin => IsOneOf(TargetSymbol(origin), _mirrors)))
                    ? [new(clip, clip.Syntax, "the mirrored plane is flipped, as `Plane.Transform` rebuilds its normal from the mirrored axes")]
                    : []),
            new(host.Members("M:Rhino.UI.RotationGripUserInterfaceObject.#ctor(Rhino.Geometry.Plane,System.Double)"), (operation, flow)
                => CallGraph.Arguments(operation).FirstOrDefault(static argument => argument.Parameter?.Ordinal is 1)?.Value is { } radius
                    && flow.ReachingDefinitions(radius).Any(origin => IsWorldDistance(origin, flow))
                    ? [new(radius, radius.Syntax, "the distance is in pixels")]
                    : []),
            new(host.Members("M:Rhino.Geometry.GeometryBase.Transform(Rhino.Geometry.Transform)"), (operation, flow)
                => operation is IInvocationOperation { Instance: { } shape } call && IsOneOf(SkipConversions(shape).Type, _rigidTypes) && Argument(call, 0) is { } transform
                    && flow.ReachingDefinitions(transform) is { IsEmpty: false } origins && origins.All(origin => IsOneOf(TargetSymbol(origin), _distortions)
                        || (origin is IInvocationOperation scale && IsOneOf(scale.TargetMethod, _planeScales)
                            && Enumerable.Range(1, 3).Select(axis => Argument(scale, axis)?.ConstantValue).ToImmutableHashSet().Count > 1))
                    && flow.ReachingDefinitions(shape).All(origin => IsOneOf(origin.Type, _rigidTypes))
                    && flow.Before(call, step => IsOneOf(TargetSymbol(step), _deformability)
                        && flow.SameOrigin(CallGraph.Instance(step), shape, static _ => false)).Nearest.IsEmpty
                    ? [new(call, transform.Syntax, "the geometry is deformable. An arc or a revolution needs its NURBS form")]
                    : []),
        ];
}

// --- [VIEW_OBJECTS]

file sealed class UnusedGroups(CompilationStart host, INamedTypeSymbol owner, ISymbol removal) : ScopeAnalyzer<IFieldReferenceOperation, SymbolAnalysisContext> {
    private readonly ImmutableArray<ISymbol> _newIds = host.Members($"M:{typeof(Guid).FullName}.{nameof(Guid.NewGuid)}");

    internal override ImmutableArray<OperationKind> Kinds => [OperationKind.FieldReference];

    protected override IEnumerable<IFieldReferenceOperation> Facts(IOperation operation, OperationAnalysisContext analysis)
        => operation is IFieldReferenceOperation { Field: { DeclaredAccessibility: Accessibility.Private, Type: var type } field } read
            && IsSame(field.ContainingType, owner) && _newIds.Any(factory => IsSame(factory.ContainingType, type)) ? [read] : [];

    protected override IEnumerable<Diagnostic> Find(ImmutableArray<IFieldReferenceOperation> facts, SymbolAnalysisContext end)
        => from reads in facts.ToLookup(static read => OriginalDeclaration(read.Field), SymbolEqualityComparer.Default)
           where reads.All(read => read.Parent is IArgumentOperation { Parent: IInvocationOperation call } && IsSame(call.TargetMethod, removal))
               && reads.Key.DeclaringSyntaxReferences is [var declaration]
               && declaration.GetSyntax(end.CancellationToken) is VariableDeclaratorSyntax { Initializer.Value: var value }
               && host.Operation(value, end.CancellationToken) is IInvocationOperation creation && IsOneOf(creation.TargetMethod, _newIds)
           from read in reads
           select Diagnostic.Create(Descriptors.IgnoredArgument, read.Syntax.GetLocation(), DisplayName(removal), read.Syntax,
               "an item was added with that group, as `Add` without one stores an empty identifier");
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class IgnoredArgumentRule() : CompilationStartAnalyzer(Descriptors.IgnoredArgument) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static start => new RhinoCommonSymbols(start));
        ImmutableArray<ISymbol> groupRemovals = host.Members("M:Rhino.DocObjects.Tables.ViewUserInterfaceTable.RemoveByGroupId(System.Guid)");
        ConditionTable[] tables = [new StoredData(host, sdk), new MeshReports(host, sdk), new BlockRemovals(host), new ShapeInputs(host, sdk), new TransformInputs(host)];

        return [
            .. from table in tables
               from row in table.Rows
               select new AnalyzerAction.MemberReference(row.Members, (operation, analysis)
                   => row.Find(operation, host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken)).Select(finding => Diagnostic.Create(
                       Descriptors.IgnoredArgument, finding.Site.Syntax.GetLocation(), finding.Subject ?? DisplayName(TargetSymbol(operation)!), finding.Argument, finding.Condition))),
            new AnalyzerAction.NamedType(type => groupRemovals is [var removal] ? new UnusedGroups(host, type, removal) : null),
        ];
    }
}
