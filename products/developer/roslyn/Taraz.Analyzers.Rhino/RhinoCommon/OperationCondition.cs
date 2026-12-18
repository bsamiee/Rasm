using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Rhino.RhinoCommon;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class IgnoredArgumentRule() : CompilationStartAnalyzer(Descriptors.IgnoredArgument) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static held => new RhinoCommonSymbols(held));
        ImmutableArray<ISymbol> inline = host.Members(
            "M:Rhino.Geometry.Mesh.Reduce(System.Int32,System.Boolean,System.Int32,System.Boolean," +
            "System.Threading.CancellationToken,System.IProgress{System.Double},System.String@,System.Boolean)");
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
            where extended.Parameters.Length == ordinary.Parameters.Length + 2 && Same(extended.Parameters[2].Type, ordinary.Parameters[2].Type)
                && extended.Parameters.Skip(5).Select(static parameter => parameter.Type)
                    .SequenceEqual(ordinary.Parameters.Skip(3).Select(static parameter => parameter.Type), SymbolEqualityComparer.Default)
            from parameter in extended.Parameters.Skip(3).Take(2)
            select Declaration(parameter)).ToImmutableHashSet(SymbolEqualityComparer.Default);
        ILookup<ISymbol, ISymbol> requests = (
            from row in sdk.Requested
            from output in row.Outputs
            from flag in row.Requests
            select (Output: Declaration(output), Flag: flag)).ToLookup(static row => row.Output, static row => row.Flag, SymbolEqualityComparer.Default);

        ImmutableHashSet<ISymbol> producers = [
            with(SymbolEqualityComparer.Default),
            .. host.Members(
                "O:Rhino.Geometry.Mesh.Split", "O:Rhino.Geometry.Mesh.SelfSplit", "O:Rhino.Geometry.Mesh.CreateBooleanUnion",
                "O:Rhino.Geometry.Mesh.CreateBooleanDifference", "O:Rhino.Geometry.Mesh.CreateBooleanIntersection", "O:Rhino.Geometry.Mesh.CreateBooleanSplit"),
        ];

        ImmutableArray<IOperation> Values(DataFlow flow, IOperation site, IObjectCreationOperation creation, ISymbol property)
            => [
                .. flow.Before(site, candidate => candidate is ISimpleAssignmentOperation { Target: IPropertyReferenceOperation read } write
                    && Same(read.Property, property) && flow.Sets(write, creation)).Nearest.OfType<ISimpleAssignmentOperation>()
                    .SelectMany(write => flow.ReachingDefinitions(write.Value)),
            ];

        IEnumerable<IInvocationOperation> Scheduled(DataFlow flow, IInvocationOperation launch)
            => from argument in launch.Arguments
               where argument.Parameter?.Type.TypeKind is TypeKind.Delegate
               from task in flow.ReachingDefinitions(argument.Value).OfType<IAnonymousFunctionOperation>()
               from call in task.Body.Descendants(static child => child is not (IAnonymousFunctionOperation or ILocalFunctionOperation)).OfType<IInvocationOperation>()
               where producers.Contains(Declaration(call.TargetMethod))
               select call;

        bool Competes(DataFlow flow, IInvocationOperation site, IObjectCreationOperation storage, ISymbol request) {
            bool Writes(IOperation held)
                => held is IInvocationOperation launch && Among(launch.TargetMethod, sdk.Backgrounds)
                    && Scheduled(flow, launch).Any(call => call.Arguments.Any(argument =>
                        flow.ReachingDefinitions(argument.Value) is [var source] && source.Syntax == storage.Syntax));
            bool Joined(IOperation held) => held is IAwaitOperation wait && flow.ReachingDefinitions(wait.Operation) is [var task] && Writes(task);
            return Values(flow, site, storage, request).Any(static value => value.ConstantValue is { HasValue: true, Value: true })
                && flow.Before(site, held => held.Syntax == storage.Syntax || Writes(held) || Joined(held)).Nearest.Any(Writes);
        }

        INamedTypeSymbol? cancellation = host.Type(typeof(CancellationToken));
        bool Observed(IOperation value)
            => value switch {
                IDefaultValueOperation or { ConstantValue: { HasValue: true, Value: null } } => false,
                IObjectCreationOperation { Type: { } type, Arguments: [] or [{ Value.ConstantValue: { HasValue: true, Value: false } }] }
                    when Same(type, cancellation) => false,
                _ => !Among(Target(value), none),
            };

        return [
            new AnalyzerAction.MemberReference(host.Members("O:Rhino.FileIO.File3dmObject.TryReadUserData"), (found, analysis) => {
                if (userData is not null && found is IInvocationOperation call && Argument(call, 0) is { } id
                    && Stripped(id) is IPropertyReferenceOperation { Instance: ITypeOfOperation { TypeOperand: var type } } read && Among(read.Property, typeId)
                    && Derives(type, userData) && Same(type.ContainingAssembly, analysis.ContainingSymbol.ContainingAssembly))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.IgnoredArgument, call.Syntax.GetLocation(), Label(call.TargetMethod),
                        type.Name, "the data is opaque. Read registered classes through UserData.Find"));
            }),
            new AnalyzerAction.MemberReference(host.Members("M:Rhino.Geometry.GeometryBase.DataCRC(System.UInt32)"), (found, analysis) => {
                if (singlePoint is not null && found is IInvocationOperation { Instance: { } geometry } call && Same(Stripped(geometry).Type, singlePoint))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.IgnoredArgument, call.Syntax.GetLocation(), Label(call.TargetMethod),
                        geometry.Syntax, "point locations are compared separately because the checksum omits them"));
            }),
            new AnalyzerAction.MemberReference(host.Members("M:Rhino.FileIO.File3dmObjectTable.Add(Rhino.Geometry.GeometryBase,Rhino.DocObjects.ObjectAttributes)"), (found, analysis) => {
                if (singlePoint is not null && found is IInvocationOperation call && Argument(call, 0) is { } item && Same(Stripped(item).Type, singlePoint)
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && !flow.Before(call, prior => prior is IInvocationOperation { Instance: IPropertyReferenceOperation { Instance: { } owner } read }
                        && Among(read.Property, pointData) && flow.SameOrigin(owner, item, static _ => false)).Nearest.IsEmpty)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.IgnoredArgument, call.Syntax.GetLocation(), Label(call.TargetMethod),
                        item.Syntax, "point user data is attached to the stored geometry because Add copies only the location"));
            }),
            new AnalyzerAction.MemberReference([.. sdk.ModeOverrides, .. host.Members("M:Rhino.DocObjects.ObjectAttributes.AddHideInDetailOverride(System.Guid)")], static (found, analysis) => {
                if (found is IInvocationOperation call && Consumer(call) is not (null or IExpressionStatementOperation or ISimpleAssignmentOperation { Target: IDiscardOperation }))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.IgnoredArgument, call.Syntax.GetLocation(), Label(call.TargetMethod),
                        "the return value as a success condition", "the override is read back because a successful insertion returns false"));
            }),
            new AnalyzerAction.MemberReference(overlapOnly, (found, analysis) => {
                if (found is IPropertyReferenceOperation { Instance: { } intersection } read
                    && !Inside<INameOfOperation>(read)
                    && host.Flow(read, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && flow.Guarded(read, (condition, outcome) => Stripped(condition) is IPropertyReferenceOperation { Instance: { } tested } kind
                        && Same(kind.Property, outcome ? point : overlap) && flow.SameOrigin(tested, intersection, static _ => false)))
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.IgnoredArgument, read.Syntax.GetLocation(), Label(read.Property), read.Syntax, "the event is an overlap"));
            }),
            new AnalyzerAction.MemberReference(orientation, (found, analysis) => {
                if (found is IInvocationOperation { Instance: { } receiver } call
                    && Stripped(receiver) is IInvocationOperation projection && Same(projection.TargetMethod, project)
                    && Argument(projection, 1) is { } plane && Among(Target(Stripped(plane)), perpendicular))
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.IgnoredArgument, call.Syntax.GetLocation(), Label(call.TargetMethod), receiver.Syntax, "the projection plane is supplied"));
            }),
            new AnalyzerAction.MemberReference([.. producers, .. sdk.Backgrounds], (found, analysis) => {
                if (found is IInvocationOperation site && host.Flow(site, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow)
                    foreach (Diagnostic finding in
                        from call in producers.Contains(Declaration(site.TargetMethod)) ? [site] : Scheduled(flow, site)
                        from argument in call.Arguments
                        from row in sdk.Requested
                        from request in row.Requests
                        where request.ContainingType is { } owner && Derives(argument.Parameter?.Type, owner)
                            && flow.ReachingDefinitions(argument.Value) is [IObjectCreationOperation storage]
                            && !site.Syntax.Span.Contains(storage.Syntax.Span) && Competes(flow, site, storage, request)
                        group argument by call into shared
                        select Diagnostic.Create(Descriptors.IgnoredArgument, shared.Key.Syntax.GetLocation(), Label(shared.Key.TargetMethod),
                            shared.First().Value.Syntax, "each concurrent operation has its own report storage"))
                        analysis.ReportDiagnostic(finding);
            }),
            new AnalyzerAction.MemberReference(inline, static (found, analysis) => {
                if (found is IInvocationOperation call && Argument(call, call.TargetMethod.Parameters.Length - 1) is {
                    ConstantValue: not { HasValue: true, Value: false },
                } threaded)
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.IgnoredArgument, threaded.Syntax.GetLocation(),
                            Label(call.TargetMethod), threaded.Syntax, "the overload without inline observers is called"));
            }),
            new AnalyzerAction.MemberReference(reduction, (found, analysis) => {
                if (found is IInvocationOperation call
                    && Argument(call, 1) is { ConstantValue: { HasValue: true, Value: true } }
                    && Argument(call, 0) is { } options
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && flow.ReachingDefinitions(options) is [IObjectCreationOperation made])
                    foreach (IPropertySymbol observer in sdk.ReductionObservers.OfType<IPropertySymbol>())
                        if (flow.Before(call, candidate => candidate is ISimpleAssignmentOperation { Target: IPropertyReferenceOperation read } write
                                && Same(read.Property, observer) && flow.Sets(write, made)) is ({ IsEmpty: false } writes, false)
                            && writes.OfType<ISimpleAssignmentOperation>().FirstOrDefault(write => flow.ReachingDefinitions(write.Value) is { IsEmpty: false } values
                                && values.All(Observed)) is { Target: var dropped })
                            analysis.ReportDiagnostic(Diagnostic.Create(
                                Descriptors.IgnoredArgument, call.Syntax.GetLocation(), Label(call.TargetMethod), dropped.Syntax, "threaded: false"));
            }),
            new AnalyzerAction.MemberReference([.. rails.Select(static parameter => parameter.ContainingSymbol).Distinct(SymbolEqualityComparer.Default)], (found, analysis) => {
                if (found is IInvocationOperation { Instance: { } sweeper } call
                    && call.Arguments.FirstOrDefault(argument => argument.Parameter is { } parameter && rails.Contains(Declaration(parameter))) is { } rail
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow && flow.ReachingDefinitions(sweeper) is [IObjectCreationOperation made]
                    && sdk.LegacySweeper is [var legacy]
                    && Values(flow, call, made, legacy).All(static value => value.ConstantValue is { HasValue: true, Value: false }))
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.IgnoredArgument, call.Syntax.GetLocation(), Label(call.TargetMethod), rail.Syntax, $"{legacy.Name} = true"));
            }),
            new AnalyzerAction.MemberReference([.. requests.Select(static row => row.Key)], (found, analysis) => {
                if (found is IPropertyReferenceOperation { Instance: { } options, Property: var output } read
                    && (Consumer(read) switch {
                        IMemberReferenceOperation { Instance: { } member } => Stripped(member) == read,
                        IInvocationOperation { Instance: { } receiver } => Stripped(receiver) == read,
                        IArrayElementReferenceOperation { ArrayReference: var array } => Stripped(array) == read,
                        IForEachLoopOperation { Collection: var collection } => Stripped(collection) == read,
                        _ => false,
                    })
                    && host.Flow(read, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow && flow.ReachingDefinitions(options) is [IObjectCreationOperation made]
                    && requests[Declaration(output)].FirstOrDefault() is { } request
                    && flow.Before(read, candidate => candidate is IInvocationOperation call
                        && producers.Contains(Declaration(call.TargetMethod))
                        && call.Arguments.Any(argument => Same(argument.Parameter?.Type, options.Type)
                            && flow.ReachingDefinitions(argument.Value) is [var source] && source.Syntax == made.Syntax)).Nearest is var operations
                    && operations.All(operation => Values(flow, operation, made, request).All(static value => value.ConstantValue is { HasValue: true, Value: false })))
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.IgnoredArgument, read.Syntax.GetLocation(), made.Syntax, read.Syntax,
                        operations.IsEmpty ? "the options are passed to a mesh operation with the report enabled" : $"{request.Name} = true"));
            }),
        ];
    }
}
