using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.RhinoCommon;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class IgnoredArgumentRule() : CompilationStartAnalyzer(Descriptors.IgnoredArgument) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static held => new RhinoCommonSymbols(held));
        ImmutableArray<ISymbol> reduction = host.Members("M:Rhino.Geometry.Mesh.Reduce(Rhino.Geometry.ReduceMeshParameters,System.Boolean)");
        ImmutableArray<ISymbol> none = host.Members($"P:{typeof(CancellationToken).FullName}.{nameof(CancellationToken.None)}");
        ImmutableArray<ISymbol> overlapOnly = host.Members(
            "P:Rhino.Geometry.Intersect.IntersectionEvent.OverlapA", "P:Rhino.Geometry.Intersect.IntersectionEvent.OverlapB",
            "P:Rhino.Geometry.Intersect.IntersectionEvent.PointA2", "P:Rhino.Geometry.Intersect.IntersectionEvent.PointB2");
        ISymbol? point = host.Members("P:Rhino.Geometry.Intersect.IntersectionEvent.IsPoint").SingleOrDefault();
        ISymbol? overlap = host.Members("P:Rhino.Geometry.Intersect.IntersectionEvent.IsOverlap").SingleOrDefault();
        ImmutableArray<ISymbol> orientation = host.Members("M:Rhino.Geometry.Curve.ClosedCurveOrientation");
        ISymbol? project = host.Members("M:Rhino.Geometry.Curve.ProjectToPlane(Rhino.Geometry.Curve,Rhino.Geometry.Plane)").SingleOrDefault();
        ImmutableArray<ISymbol> perpendicular = host.Members("P:Rhino.Geometry.Plane.WorldYZ", "P:Rhino.Geometry.Plane.WorldZX");
        INamedTypeSymbol? singlePoint = host.Type("T:Rhino.Geometry.Point");
        INamedTypeSymbol? userData = host.Type("T:Rhino.DocObjects.Custom.UserData");
        ImmutableArray<ISymbol> typeId = host.Members($"P:{typeof(Type).FullName}.{nameof(Type.GUID)}");
        ImmutableArray<ISymbol> pointData = host.Members("P:Rhino.Runtime.CommonObject.UserDictionary", "P:Rhino.Runtime.CommonObject.UserData");
        ImmutableHashSet<ISymbol> rails = (
            from extended in sdk.RailSweeps.OfType<IMethodSymbol>()
            from ordinary in extended.ContainingType.GetMembers(extended.Name).OfType<IMethodSymbol>()
            where extended.Parameters.Length == ordinary.Parameters.Length + 2 && IsSame(extended.Parameters[2].Type, ordinary.Parameters[2].Type)
                && extended.Parameters.Skip(5).Select(static parameter => parameter.Type)
                    .SequenceEqual(ordinary.Parameters.Skip(3).Select(static parameter => parameter.Type), SymbolEqualityComparer.Default)
            from parameter in extended.Parameters.Skip(3).Take(2)
            select OriginalDeclaration(parameter)).ToImmutableHashSet(SymbolEqualityComparer.Default);
        ILookup<ISymbol, ISymbol> requests = (
            from row in sdk.Requested
            from output in row.Outputs
            from flag in row.Requests
            select (Output: OriginalDeclaration(output), Flag: flag)).ToLookup(static row => row.Output, static row => row.Flag, SymbolEqualityComparer.Default);

        ImmutableHashSet<ISymbol> producers = [
            with(SymbolEqualityComparer.Default),
            .. host.Members(
                "O:Rhino.Geometry.Mesh.Split", "O:Rhino.Geometry.Mesh.SelfSplit", "O:Rhino.Geometry.Mesh.CreateBooleanUnion",
                "O:Rhino.Geometry.Mesh.CreateBooleanDifference", "O:Rhino.Geometry.Mesh.CreateBooleanIntersection", "O:Rhino.Geometry.Mesh.CreateBooleanSplit"),
        ];

        ImmutableArray<IOperation> Values(DataFlow flow, IOperation site, IObjectCreationOperation creation, ISymbol property)
            => [
                .. flow.Before(site, candidate => candidate is ISimpleAssignmentOperation { Target: IPropertyReferenceOperation read } write
                    && IsSame(read.Property, property) && flow.Sets(write, creation)).Nearest.OfType<ISimpleAssignmentOperation>()
                    .SelectMany(write => flow.ReachingDefinitions(write.Value)),
            ];

        IEnumerable<IInvocationOperation> Scheduled(DataFlow flow, IInvocationOperation launch)
            => from argument in launch.Arguments
               where argument.Parameter?.Type.TypeKind is TypeKind.Delegate
               from task in flow.ReachingDefinitions(argument.Value).OfType<IAnonymousFunctionOperation>()
               from call in task.Body.Descendants(static child => child is not (IAnonymousFunctionOperation or ILocalFunctionOperation)).OfType<IInvocationOperation>()
               where producers.Contains(OriginalDeclaration(call.TargetMethod))
               select call;

        bool Competes(DataFlow flow, IInvocationOperation site, IObjectCreationOperation storage, ISymbol request) {
            bool Writes(IOperation held)
                => held is IInvocationOperation launch && IsOneOf(launch.TargetMethod, sdk.Backgrounds)
                    && Scheduled(flow, launch).Any(call => call.Arguments.Any(argument =>
                        flow.ReachingDefinitions(argument.Value) is [var source] && source.Syntax == storage.Syntax));
            bool Joined(IOperation held) => held is IAwaitOperation wait && flow.ReachingDefinitions(wait.Operation) is [var task] && Writes(task);
            return Values(flow, site, storage, request).Any(static value => value.ConstantValue is { HasValue: true, Value: true })
                && flow.Before(site, held => held.Syntax == storage.Syntax || Writes(held) || Joined(held)).Nearest.Any(Writes);
        }

        INamedTypeSymbol? definition = host.Type("T:Rhino.DocObjects.InstanceDefinition");
        ImmutableArray<ISymbol> position = host.Members("P:Rhino.DocObjects.InstanceDefinition.Index");
        ImmutableArray<ISymbol> removals = host.Members(
            "O:Rhino.DocObjects.Tables.InstanceDefinitionTable.Delete", "M:Rhino.DocObjects.Tables.InstanceDefinitionTable.Purge(System.Int32)");
        ImmutableArray<ISymbol> placed = host.Members("M:Rhino.DocObjects.InstanceDefinition.InUse(System.Int32)");
        ImmutableArray<ISymbol> containment = host.Members(
            "O:Rhino.DocObjects.InstanceDefinition.GetReferences", "O:Rhino.DocObjects.InstanceDefinition.GetContainers",
            "O:Rhino.DocObjects.InstanceDefinition.UsesDefinition", "O:Rhino.DocObjects.InstanceDefinition.UseCount");
        ImmutableArray<ISymbol> filters = host.Members($"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Where)}");
        ImmutableArray<ISymbol> passing = [
            .. filters, .. host.Members($"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.ToArray)}", $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.ToList)}"),
        ];

        bool Nests(IOperation held)
            => held switch {
                IInvocationOperation test when IsOneOf(test.TargetMethod, placed) => Argument(test, 0)?.ConstantValue is not { HasValue: true, Value: 0 },
                IInvocationOperation read => IsOneOf(read.TargetMethod, containment),
                IArgumentOperation { Parent: (IPropertyReferenceOperation or IInvocationOperation { Type.SpecialType: SpecialType.System_Boolean }) and var use, Value: var given }
                    => given.Type?.SpecialType is not SpecialType.System_String && !IsOneOf(TargetSymbol(use), removals)
                        && given.DescendantsAndSelf().Any(part => IsSame(part.Type, definition)),
                _ => false,
            };

        static bool Rejects(IOperation condition, IOperation test)
            => SkipConversions(condition) switch {
                IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var operand } => SkipConversions(operand) == test,
                IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalAnd, LeftOperand: var left, RightOperand: var right } => Rejects(left, test) || Rejects(right, test),
                _ => false,
            };

        bool Filtered(DataFlow flow, IOperation block, IInvocationOperation test)
            => flow.ReachingDefinitions(block) is [IVariableDeclaratorOperation { Parent: IForEachLoopOperation { Collection: var rows } }]
            && TraverseBreadthFirst(flow.ReachingDefinitions(rows), held => held is IInvocationOperation step && IsOneOf(step.TargetMethod, passing) && Receiver(step) is { } source
                    ? flow.ReachingDefinitions(source) : [])
                .OfType<IInvocationOperation>().Any(step => IsOneOf(step.TargetMethod, filters) && Argument(step, 1) is { } predicate && Lambda(predicate) is { } keep
                    && test.Instance is { } tested && IsSame(Variable(SkipConversions(tested)), keep.Symbol.Parameters[0]) && SingleOperation(keep.Body) is { } kept && Rejects(kept, test));

        ImmutableDictionary<ISymbol, ISymbol> prerequisites = (
            from row in new[] {
                (Check: "M:Rhino.Geometry.Brep.IsValidGeometry(System.String@)", Needs: "M:Rhino.Geometry.Brep.IsValidTopology(System.String@)"),
                (Check: "M:Rhino.Geometry.Brep.IsValidTolerancesAndFlags(System.String@)", Needs: "M:Rhino.Geometry.Brep.IsValidGeometry(System.String@)"),
            }
            from check in host.Members(row.Check)
            from needed in host.Members(row.Needs)
            select (Check: check, Needed: needed)).ToImmutableDictionary(static row => row.Check, static row => row.Needed, SymbolEqualityComparer.Default);
        ImmutableArray<ISymbol> valid = host.Members("P:Rhino.Runtime.CommonObject.IsValid", "O:Rhino.Runtime.CommonObject.IsValidWithLog");
        INamedTypeSymbol? constraint = host.Type("T:Rhino.Geometry.Brep.CurveConstraint");
        ImmutableArray<ISymbol> directed = host.Members(
            "F:Rhino.Geometry.Continuity.C1_continuous", "F:Rhino.Geometry.Continuity.C2_continuous", "F:Rhino.Geometry.Continuity.G1_continuous",
            "F:Rhino.Geometry.Continuity.G2_continuous", "F:Rhino.Geometry.Continuity.C1_locus_continuous", "F:Rhino.Geometry.Continuity.C2_locus_continuous",
            "F:Rhino.Geometry.Continuity.G1_locus_continuous", "F:Rhino.Geometry.Continuity.G2_locus_continuous");
        ImmutableArray<ISymbol> setters = host.Members("O:Rhino.Render.RenderContent.SetChildSlotParameter");

        ISymbol? lowest = host.Members("P:Rhino.Geometry.BoundingBox.Min").SingleOrDefault();
        ISymbol? highest = host.Members("P:Rhino.Geometry.BoundingBox.Max").SingleOrDefault();
        ImmutableArray<ISymbol> moved = host.Members("M:Rhino.Geometry.Transform.op_Multiply(Rhino.Geometry.Transform,Rhino.Geometry.Point3d)");
        ImmutableArray<ISymbol> turning = host.Members(
            "O:Rhino.Geometry.Transform.Rotation", "O:Rhino.Geometry.Transform.RotationZYX", "O:Rhino.Geometry.Transform.RotationZYZ",
            "O:Rhino.Geometry.Transform.PlaneToPlane", "O:Rhino.Geometry.Transform.ChangeBasis", "O:Rhino.Display.RhinoViewport.GetTransform");
        INamedTypeSymbol? frameType = host.Type("T:Rhino.Geometry.Plane");
        ImmutableArray<ISymbol> reframing = host.Members("M:Rhino.Geometry.Plane.Transform(Rhino.Geometry.Transform)");
        ImmutableArray<ISymbol> mirrors = host.Members("O:Rhino.Geometry.Transform.Mirror");
        ImmutableArray<ISymbol> distance = host.Members("M:Rhino.Geometry.Point3d.DistanceTo(Rhino.Geometry.Point3d)");
        ImmutableArray<ISymbol> placing = host.Members("M:Rhino.Geometry.Point3d.Transform(Rhino.Geometry.Transform)");
        ImmutableArray<INamedTypeSymbol> rigid = [
            .. host.Members("T:Rhino.Geometry.Curve", "T:Rhino.Geometry.ArcCurve", "T:Rhino.Geometry.PolyCurve", "T:Rhino.Geometry.Surface", "T:Rhino.Geometry.RevSurface")
                .OfType<INamedTypeSymbol>(),
        ];
        ImmutableArray<ISymbol> flattening = host.Members(
            "O:Rhino.Geometry.Transform.Shear", "O:Rhino.Geometry.Transform.PlanarProjection", "O:Rhino.Geometry.Transform.ProjectAlong");
        ImmutableArray<ISymbol> scaling = host.Members("M:Rhino.Geometry.Transform.Scale(Rhino.Geometry.Plane,System.Double,System.Double,System.Double)");
        ImmutableArray<ISymbol> deformable = host.Members("M:Rhino.Geometry.GeometryBase.MakeDeformable", "P:Rhino.Geometry.GeometryBase.IsDeformable");
        ImmutableArray<ISymbol> grouped = host.Members("M:Rhino.DocObjects.Tables.ViewUserInterfaceTable.RemoveByGroupId(System.Guid)");
        ImmutableArray<ISymbol> unique = host.Members($"M:{typeof(Guid).FullName}.{nameof(Guid.NewGuid)}");
        IFieldSymbol? missing = host.Members("F:Grasshopper2.Parameters.Requirement.MayBeMissing").OfType<IFieldSymbol>().SingleOrDefault();
        ImmutableArray<ISymbol> indexed = host.Members("P:Grasshopper2.Components.InputAdder.Item(System.Int32)");
        ImmutableArray<ISymbol> hidden = [
            .. host.Type("T:Grasshopper2.Components.ModularInputAdder")?.GetMembers().Where(static member
                => member is IMethodSymbol && member.Name.StartsWith("AddHidden", StringComparison.Ordinal)) ?? [],
        ];

        static ImmutableArray<IArgumentOperation> Given(IOperation found)
            => found switch {
                IInvocationOperation call => call.Arguments,
                IObjectCreationOperation creation => creation.Arguments,
                _ => [],
            };

        (IOperation Xform, IOperation Box)? Corner(DataFlow flow, IOperation value, ISymbol? corner)
            => flow.ReachingDefinitions(value) is [IBinaryOperation { OperatorMethod: { } product, LeftOperand: var xform, RightOperand: var point }] && IsOneOf(product, moved)
                && flow.ReachingDefinitions(point) is [IPropertyReferenceOperation { Property: var read, Instance: { } box }] && IsSame(read, corner) ? (xform, box) : null;

        bool Uneven(IOperation origin)
            => IsOneOf(TargetSymbol(origin), flattening)
                || (origin is IInvocationOperation scale && IsOneOf(scale.TargetMethod, scaling)
                    && Enumerable.Range(1, 3).Select(axis => Argument(scale, axis)?.ConstantValue).ToImmutableHashSet().Count > 1);

        INamedTypeSymbol? cancellation = host.Type(typeof(CancellationToken));
        bool Observed(IOperation value)
            => value switch {
                IDefaultValueOperation or { ConstantValue: { HasValue: true, Value: null } } => false,
                IObjectCreationOperation { Type: { } type, Arguments: [] or [{ Value.ConstantValue: { HasValue: true, Value: false } }] }
                    when IsSame(type, cancellation) => false,
                _ => !IsOneOf(TargetSymbol(value), none),
            };

        return [
            new AnalyzerAction.MemberReference(host.Members("O:Rhino.FileIO.File3dmObject.TryReadUserData"), (found, analysis) => {
                if (userData is not null && found is IInvocationOperation call && Argument(call, 0) is { } id
                    && SkipConversions(id) is IPropertyReferenceOperation { Instance: ITypeOfOperation { TypeOperand: var type } } read && IsOneOf(read.Property, typeId)
                    && InheritsFrom(type, userData) && IsSame(type.ContainingAssembly, analysis.ContainingSymbol.ContainingAssembly))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.IgnoredArgument, call.Syntax.GetLocation(), DisplayName(call.TargetMethod),
                        type.Name, "the data is opaque. Read registered classes through UserData.Find"));
            }),
            new AnalyzerAction.MemberReference(host.Members("M:Rhino.Geometry.GeometryBase.DataCRC(System.UInt32)"), (found, analysis) => {
                if (singlePoint is not null && found is IInvocationOperation { Instance: { } geometry } call && IsSame(SkipConversions(geometry).Type, singlePoint))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.IgnoredArgument, call.Syntax.GetLocation(), DisplayName(call.TargetMethod),
                        geometry.Syntax, "point locations are compared separately because the checksum omits them"));
            }),
            new AnalyzerAction.MemberReference(host.Members("M:Rhino.FileIO.File3dmObjectTable.Add(Rhino.Geometry.GeometryBase,Rhino.DocObjects.ObjectAttributes)"), (found, analysis) => {
                if (singlePoint is not null && found is IInvocationOperation call && Argument(call, 0) is { } item && IsSame(SkipConversions(item).Type, singlePoint)
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && !flow.Before(call, prior => prior is IInvocationOperation { Instance: IPropertyReferenceOperation { Instance: { } owner } read }
                        && IsOneOf(read.Property, pointData) && flow.SameOrigin(owner, item, static _ => false)).Nearest.IsEmpty)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.IgnoredArgument, call.Syntax.GetLocation(), DisplayName(call.TargetMethod),
                        item.Syntax, "point user data is attached to the stored geometry because Add copies only the location"));
            }),
            new AnalyzerAction.MemberReference([.. sdk.ModeOverrides, .. host.Members("M:Rhino.DocObjects.ObjectAttributes.AddHideInDetailOverride(System.Guid)")], static (found, analysis) => {
                if (found is IInvocationOperation call && ExplicitParent(call) is not (null or IExpressionStatementOperation or ISimpleAssignmentOperation { Target: IDiscardOperation }))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.IgnoredArgument, call.Syntax.GetLocation(), DisplayName(call.TargetMethod),
                        "the return value as a success condition", "the override is read back because a successful insertion returns false"));
            }),
            new AnalyzerAction.MemberReference(overlapOnly, (found, analysis) => {
                if (found is IPropertyReferenceOperation { Instance: { } intersection } read
                    && !IsInside<INameOfOperation>(read)
                    && host.Flow(read, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && flow.Guarded(read, (condition, outcome) => SkipConversions(condition) is IPropertyReferenceOperation { Instance: { } tested } kind
                        && IsSame(kind.Property, outcome ? point : overlap) && flow.SameOrigin(tested, intersection, static _ => false)))
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.IgnoredArgument, read.Syntax.GetLocation(), DisplayName(read.Property), read.Syntax, "the event is an overlap"));
            }),
            new AnalyzerAction.MemberReference(orientation, (found, analysis) => {
                if (found is IInvocationOperation { Instance: { } receiver } call
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && flow.ReachingDefinitions(receiver) is { IsEmpty: false } projections
                    && projections.All(origin => origin is IInvocationOperation projection && IsSame(projection.TargetMethod, project) && Argument(projection, 1) is { } plane
                        && flow.ReachingDefinitions(plane) is { IsEmpty: false } planes && planes.All(held => IsOneOf(TargetSymbol(held), perpendicular))
                        && (Variable(SkipConversions(plane)) is not { } stored
                            || References(plane, stored).All(static read => read.Parent is not (IInvocationOperation or IMemberReferenceOperation))))
                    && flow.Before(call, held => held is IInvocationOperation { Instance: { } edited } edit
                        && OverriddenMembersAndSelf(edit.TargetMethod).Any(member => IsOneOf(member, sdk.GeometryEdits))
                        && flow.ReachingDefinitions(edited).Any(origin => projections.Contains(origin))).Nearest.IsEmpty)
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.IgnoredArgument, call.Syntax.GetLocation(), DisplayName(call.TargetMethod), receiver.Syntax, "the projection plane is supplied"));
            }),
            new AnalyzerAction.MemberReference([.. producers, .. sdk.Backgrounds], (found, analysis) => {
                if (found is IInvocationOperation site && host.Flow(site, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow)
                    foreach (Diagnostic finding in
                        from call in producers.Contains(OriginalDeclaration(site.TargetMethod)) ? [site] : Scheduled(flow, site)
                        from argument in call.Arguments
                        from row in sdk.Requested
                        from request in row.Requests
                        where request.ContainingType is { } owner && InheritsFrom(argument.Parameter?.Type, owner)
                            && flow.ReachingDefinitions(argument.Value) is [IObjectCreationOperation storage]
                            && !site.Syntax.Span.Contains(storage.Syntax.Span) && Competes(flow, site, storage, request)
                        group argument by call into shared
                        select Diagnostic.Create(Descriptors.IgnoredArgument, shared.Key.Syntax.GetLocation(), DisplayName(shared.Key.TargetMethod),
                            shared.First().Value.Syntax, "each concurrent operation has its own report storage"))
                        analysis.ReportDiagnostic(finding);
            }),
            new AnalyzerAction.MemberReference(reduction, (found, analysis) => {
                if (found is IInvocationOperation call
                    && Argument(call, 1) is { ConstantValue: { HasValue: true, Value: true } }
                    && Argument(call, 0) is { } options
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && flow.ReachingDefinitions(options) is [IObjectCreationOperation made])
                    foreach (IPropertySymbol observer in sdk.ReductionObservers.OfType<IPropertySymbol>())
                        if (flow.Before(call, candidate => candidate is ISimpleAssignmentOperation { Target: IPropertyReferenceOperation read } write
                                && IsSame(read.Property, observer) && flow.Sets(write, made)) is ({ IsEmpty: false } writes, false)
                            && writes.OfType<ISimpleAssignmentOperation>().FirstOrDefault(write => flow.ReachingDefinitions(write.Value) is { IsEmpty: false } values
                                && values.All(Observed)) is { Target: var dropped })
                            analysis.ReportDiagnostic(Diagnostic.Create(
                                Descriptors.IgnoredArgument, call.Syntax.GetLocation(), DisplayName(call.TargetMethod), dropped.Syntax, "threaded: false"));
            }),
            new AnalyzerAction.MemberReference([.. rails.Select(static parameter => parameter.ContainingSymbol).Distinct(SymbolEqualityComparer.Default)], (found, analysis) => {
                if (found is IInvocationOperation { Instance: { } sweeper } call
                    && call.Arguments.FirstOrDefault(argument => argument.Parameter is { } parameter && rails.Contains(OriginalDeclaration(parameter))) is { } rail
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow && flow.ReachingDefinitions(sweeper) is [IObjectCreationOperation made]
                    && sdk.LegacySweeper is [var legacy]
                    && Values(flow, call, made, legacy).All(static value => value.ConstantValue is { HasValue: true, Value: false }))
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.IgnoredArgument, call.Syntax.GetLocation(), DisplayName(call.TargetMethod), rail.Syntax, $"{legacy.Name} = true"));
            }),
            new AnalyzerAction.MemberReference([.. requests.Select(static row => row.Key)], (found, analysis) => {
                if (found is IPropertyReferenceOperation { Instance: { } options, Property: var output } read
                    && (ExplicitParent(read) switch {
                        IMemberReferenceOperation { Instance: { } member } => SkipConversions(member) == read,
                        IInvocationOperation { Instance: { } receiver } => SkipConversions(receiver) == read,
                        IArrayElementReferenceOperation { ArrayReference: var array } => SkipConversions(array) == read,
                        IForEachLoopOperation { Collection: var collection } => SkipConversions(collection) == read,
                        _ => false,
                    })
                    && host.Flow(read, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow && flow.ReachingDefinitions(options) is [IObjectCreationOperation made]
                    && requests[OriginalDeclaration(output)].FirstOrDefault() is { } request
                    && flow.Before(read, candidate => candidate is IInvocationOperation call
                        && producers.Contains(OriginalDeclaration(call.TargetMethod))
                        && call.Arguments.Any(argument => IsSame(argument.Parameter?.Type, options.Type)
                            && flow.ReachingDefinitions(argument.Value) is [var source] && source.Syntax == made.Syntax)).Nearest is var operations
                    && operations.All(operation => Values(flow, operation, made, request).All(static value => value.ConstantValue is { HasValue: true, Value: false })))
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.IgnoredArgument, read.Syntax.GetLocation(), made.Syntax, read.Syntax,
                        operations.IsEmpty ? "the options are passed to a mesh operation with the report enabled" : $"{request.Name} = true"));
            }),
            new AnalyzerAction.MemberReference(removals, (found, analysis) => {
                if (found is IInvocationOperation call && Argument(call, 0) is { } given && Root(call).Descendants().ToImmutableArray() is var body && !body.Any(Nests)
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && (IsSame(SkipConversions(given).Type, definition) ? given
                        : flow.ReachingDefinitions(given) is [IPropertyReferenceOperation { Instance: { } owner } read] && IsOneOf(read.Property, position) ? owner
                        : null) is { } block
                    && body.OfType<IInvocationOperation>().FirstOrDefault(test => IsOneOf(test.TargetMethod, placed) && (Filtered(flow, block, test)
                        || (flow.SameOrigin(test.Instance, block, static _ => false)
                            && flow.Guarded(call, (condition, outcome) => !outcome && SkipConversions(condition).Syntax == test.Syntax)))) is { } placement)
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.IgnoredArgument, call.Syntax.GetLocation(), DisplayName(call.TargetMethod), placement.Syntax, "`InUse(2)` is also false"));
            }),
            new AnalyzerAction.MemberReference([.. prerequisites.Keys], (found, analysis) => {
                if (found is IInvocationOperation { Instance: { } brep } call && prerequisites.TryGetValue(OriginalDeclaration(call.TargetMethod), out ISymbol? needed)
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && Root(call).Descendants().OfType<IInvocationOperation>()
                        .Where(test => IsSame(test.TargetMethod, needed) && flow.SameOrigin(test.Instance, brep, static _ => false)).ToImmutableArray() is var tests
                    && !tests.Any(static test => ExplicitParent(test) is IArgumentOperation)
                    && (!tests.IsEmpty || (flow.ReachingDefinitions(brep) is { IsEmpty: false } origins
                        && origins.All(origin => origin is IInvocationOperation or IObjectCreationOperation
                            && IsSame(TargetSymbol(origin)?.ContainingAssembly, call.TargetMethod.ContainingAssembly))))
                    && !flow.Guarded(call, (condition, outcome) => outcome && SkipConversions(condition) is var test && (IsSame(TargetSymbol(test), needed) || IsOneOf(TargetSymbol(test), valid))
                        && flow.SameOrigin(test switch {
                            IInvocationOperation check => check.Instance,
                            IMemberReferenceOperation read => read.Instance,
                            _ => null,
                        }, brep, static _ => false)))
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.IgnoredArgument, call.Syntax.GetLocation(), DisplayName(call.TargetMethod), brep.Syntax, $"`{needed.Name}` returned true"));
            }),
            new AnalyzerAction.MemberReference(host.Members("O:Rhino.Geometry.Brep.CreateVariationalPatch"), (found, analysis) => {
                if (found is IInvocationOperation call && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow)
                    foreach (IOperation continuity in
                        from inner in call.Arguments
                            .Where(argument => argument.Parameter?.Type is INamedTypeSymbol { TypeArguments: [var item] } && IsSame(item, constraint))
                            .OrderBy(static argument => argument.Parameter?.Ordinal).Skip(1)
                        from source in flow.ReachingDefinitions(inner.Value)
                        from element in source switch {
                            ICollectionExpressionOperation list => list.Elements,
                            IArrayCreationOperation { Initializer.ElementValues: var values } => values,
                            _ => [],
                        }
                        from argument in (SkipConversions(element) as IObjectCreationOperation)?.Arguments ?? []
                        where IsOneOf(TargetSymbol(SkipConversions(argument.Value)), directed)
                        select argument.Value)
                        analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.IgnoredArgument, continuity.Syntax.GetLocation(), DisplayName(call.TargetMethod),
                            continuity.Syntax, "the curve is an edge constraint. Internal curves constrain position"));
            }),
            new AnalyzerAction.MemberReference([.. setters, .. host.Members("O:Rhino.Render.RenderContent.SetExtraRequirementParameter")], (found, analysis) => {
                if (found is IInvocationOperation { Instance: { } content } call
                    && !BaseTypesAndSelf(content.Type).SelectMany(static type => type.GetMembers()).Any(member => member.IsOverride
                        && OverriddenMembersAndSelf(member).Any(held => IsOneOf(held, setters)))
                    && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Type.SpecialType is SpecialType.System_Object)?.Value is { } value
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(value) is { IsEmpty: false } origins
                    && origins.All(static origin => origin.Type is { IsValueType: true } or { SpecialType: SpecialType.System_String }))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.IgnoredArgument, call.Syntax.GetLocation(), DisplayName(call.TargetMethod), value.Syntax,
                        "a render parameter reader returned the value, as the base member ignores every other type"));
            }),
            new AnalyzerAction.MemberReference(host.Members("M:Rhino.Geometry.BoundingBox.#ctor(Rhino.Geometry.Point3d,Rhino.Geometry.Point3d)"), (found, analysis) => {
                if (found is IObjectCreationOperation { Arguments: [{ Value: var low }, { Value: var high }] } made
                    && host.Flow(made, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && Corner(flow, low, lowest) is { } least && Corner(flow, high, highest) is { } greatest
                    && flow.SameOrigin(least.Xform, greatest.Xform, static _ => false) && flow.SameOrigin(least.Box, greatest.Box, static _ => false)
                    && flow.ReachingDefinitions(least.Xform).Any(origin => origin is IParameterReferenceOperation || IsOneOf(TargetSymbol(origin), turning)))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.IgnoredArgument, made.Syntax.GetLocation(), DisplayName(made.Constructor!),
                        low.Syntax, "the transform keeps the axes. `BoundingBox.Transform` bounds all eight corners"));
            }),
            new AnalyzerAction.MemberReference(
                host.Members("O:Rhino.DocObjects.Tables.ObjectTable.AddClippingPlane", "O:Rhino.FileIO.File3dmObjectTable.AddClippingPlane",
                    "O:Rhino.Geometry.HiddenLineDrawingParameters.AddClippingPlane", "M:Rhino.Geometry.ClippingPlaneSurface.#ctor(Rhino.Geometry.Plane)"), (found, analysis) => {
                if (Given(found).FirstOrDefault(argument => IsSame(argument.Parameter?.Type, frameType))?.Value is { } clip && Variable(SkipConversions(clip)) is { } frame
                    && host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && flow.Before(found, held => AssignedVariables(held).Contains(frame, SymbolEqualityComparer.Default) || held switch {
                        IInvocationOperation { Instance: { } edited } => IsSame(Variable(SkipConversions(edited)), frame),
                        ISimpleAssignmentOperation { Target: IMemberReferenceOperation { Instance: { } edited } } => IsSame(Variable(SkipConversions(edited)), frame),
                        _ => false,
                    }).Nearest is { IsEmpty: false } edits
                    && edits.All(edit => edit is IInvocationOperation move && IsOneOf(move.TargetMethod, reframing) && Argument(move, 0) is { } xform
                        && flow.ReachingDefinitions(xform) is { IsEmpty: false } origins && origins.All(origin => IsOneOf(TargetSymbol(origin), mirrors))))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.IgnoredArgument, clip.Syntax.GetLocation(), DisplayName(TargetSymbol(found)!), clip.Syntax,
                        "the mirrored plane is flipped, as `Plane.Transform` rebuilds its normal from the mirrored axes"));
            }),
            new AnalyzerAction.MemberReference(host.Members("M:Rhino.UI.RotationGripUserInterfaceObject.#ctor(Rhino.Geometry.Plane,System.Double)"), (found, analysis) => {
                if (Given(found).FirstOrDefault(static argument => argument.Parameter?.Ordinal is 1)?.Value is { } radius
                    && host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && flow.ReachingDefinitions(radius).OfType<IInvocationOperation>().Any(origin => IsOneOf(origin.TargetMethod, distance)
                        && new[] { origin.Instance, Argument(origin, 0) }.OfType<IOperation>().All(end => flow.ReachingDefinitions(end).All(static point => point is not IBinaryOperation)
                            && flow.Before(origin, held => held is IInvocationOperation { Instance: { } placed } step && IsOneOf(step.TargetMethod, placing)
                                && IsSame(Variable(SkipConversions(placed)), Variable(SkipConversions(end)))).Nearest.IsEmpty)))
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.IgnoredArgument, radius.Syntax.GetLocation(), DisplayName(TargetSymbol(found)!), radius.Syntax, "the distance is in pixels"));
            }),
            new AnalyzerAction.MemberReference(host.Members("M:Rhino.Geometry.GeometryBase.Transform(Rhino.Geometry.Transform)"), (found, analysis) => {
                if (found is IInvocationOperation { Instance: { } shape } call && IsOneOf(SkipConversions(shape).Type, rigid) && Argument(call, 0) is { } xform
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && flow.ReachingDefinitions(xform) is { IsEmpty: false } origins && origins.All(Uneven)
                    && flow.ReachingDefinitions(shape).All(origin => IsOneOf(origin.Type, rigid))
                    && flow.Before(call, held => IsOneOf(TargetSymbol(held), deformable) && flow.SameOrigin(held switch {
                        IInvocationOperation convert => convert.Instance,
                        IMemberReferenceOperation read => read.Instance,
                        _ => null,
                    }, shape, static _ => false)).Nearest.IsEmpty)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.IgnoredArgument, call.Syntax.GetLocation(), DisplayName(call.TargetMethod), xform.Syntax,
                        "the geometry is deformable. An arc or a revolution needs its NURBS form"));
            }),
            new AnalyzerAction.MemberReference(hidden, (found, analysis) => {
                if (missing is not null && found is IInvocationOperation call && IsResultDiscarded(call)
                    && call.Arguments.FirstOrDefault(argument => IsSame(argument.Parameter?.Type, missing.ContainingType)) is { Value.ConstantValue: { HasValue: true, Value: var stated } }
                    && !Equals(stated, missing.ConstantValue) && !Root(call).Descendants().Any(held => IsOneOf(TargetSymbol(held), indexed)))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.IgnoredArgument, call.Syntax.GetLocation(), DisplayName(call.TargetMethod),
                        (Argument(call, 0) ?? call).Syntax, "the returned parameter is given a value, as an empty required input stops the component from running"));
            }),
            new AnalyzerAction.SymbolStart(scope => {
                if (grouped.IsEmpty || scope.Symbol is not INamedTypeSymbol owner) return;

                ConcurrentBag<IFieldReferenceOperation> reads = [];
                scope.RegisterOperationAction(analysis => {
                    if (analysis.Operation is IFieldReferenceOperation { Field: { DeclaredAccessibility: Accessibility.Private, Type: var type } field } read
                        && IsSame(field.ContainingType, owner) && IsSame(type, unique.FirstOrDefault()?.ContainingType))
                        reads.Add(read);
                }, OperationKind.FieldReference);
                scope.RegisterSymbolEndAction(end => {
                    foreach (Diagnostic finding in
                        from row in reads.ToLookup(static ISymbol (read) => OriginalDeclaration(read.Field), SymbolEqualityComparer.Default)
                        where row.All(read => read.Parent is IArgumentOperation { Parent: IInvocationOperation removal } && IsOneOf(removal.TargetMethod, grouped))
                            && row.Key.DeclaringSyntaxReferences is [var declared]
                            && declared.GetSyntax(end.CancellationToken) is VariableDeclaratorSyntax { Initializer.Value: var initial }
                            && host.Operation(initial, end.CancellationToken) is IInvocationOperation made && IsOneOf(made.TargetMethod, unique)
                        from read in row
                        select Diagnostic.Create(Descriptors.IgnoredArgument, read.Syntax.GetLocation(), DisplayName(grouped[0]), read.Syntax,
                            "an item was added with that group, as `Add` without one stores an empty identifier"))
                        end.ReportDiagnostic(finding);
                });
            }),
        ];
    }
}
