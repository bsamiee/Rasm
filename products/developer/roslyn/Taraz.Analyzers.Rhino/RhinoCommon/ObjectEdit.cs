using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Rhino.RhinoCommon;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UncommittedChangeRule() : CompilationStartAnalyzer(Descriptors.UncommittedChange) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static held => new RhinoCommonSymbols(held));
        ImmutableArray<ISymbol> immediate = host.Members(
            "O:Rhino.Geometry.GeometryBase.SetUserString", "O:Rhino.Geometry.GeometryBase.DeleteUserString", "O:Rhino.Geometry.GeometryBase.DeleteAllUserStrings",
            "O:Rhino.DocObjects.ObjectAttributes.SetUserString", "O:Rhino.DocObjects.ObjectAttributes.DeleteUserString",
            "O:Rhino.DocObjects.ObjectAttributes.DeleteAllUserStrings");
        ImmutableArray<ITypeSymbol> holders = [.. sdk.ObjectStates.Select(Typed).OfType<ITypeSymbol>()];
        INamedTypeSymbol? table = sdk.Objects.Select(Typed).OfType<INamedTypeSymbol>().FirstOrDefault();
        INamedTypeSymbol? reference = host.Type("T:Rhino.DocObjects.ObjRef");
        INamedTypeSymbol? guid = host.Type(typeof(Guid));
        ISymbol? documentOf = host.Members("P:Rhino.DocObjects.RhinoObject.Document").FirstOrDefault();
        ISymbol? privateCopy = host.Members("M:Rhino.Runtime.CommonObject.EnsurePrivateCopy").FirstOrDefault();
        ImmutableArray<ISymbol> effects = [
            .. sdk.GeometryEdits.Concat(sdk.AttributeEdits).Where(member => !Overridden(member).Any(held => Among(held, immediate))),
        ];

        void Find(IOperation found, OperationAnalysisContext analysis) {
            (IOperation? edited, ISymbol? member, IOperation? assigned) = found switch {
                IInvocationOperation call => (call.Instance, call.TargetMethod, null),
                IAssignmentOperation { Target: IMemberReferenceOperation write } assignment => (write.Instance, write.Member, assignment.Value),
                IIncrementOrDecrementOperation { Target: IMemberReferenceOperation write } => (write.Instance, write.Member, null),
                _ => (null, null, null),
            };
            if (edited is null || member is null || (!Among(member, sdk.ObjectStates) && !Bases(edited.Type).Any(type => Among(type, holders)))) return;

            DataFlow flow = host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken);
            (IOperation? changed, ISymbol? state, IOperation? payload) = Among(member, sdk.ObjectStates) ? (edited, member, assigned)
                : flow.ReachingDefinitions(edited) is [IPropertyReferenceOperation { Property: var stateProperty, Instance: { } objectOwner } stateRead]
                    && Among(stateProperty, sdk.ObjectStates)
                    ? (objectOwner, stateProperty, stateRead) : default;
            if (changed is null || state is null
                || (!Among(member, sdk.ObjectStates) && payload is not null && privateCopy is not null
                    && !flow.Before(found, step => step is IInvocationOperation { TargetMethod: var method, Instance: { } receiver }
                        && Overridden(method).Any(held => Same(held, privateCopy))
                        && flow.ReachingDefinitions(receiver) is [var copy] && copy.Syntax == payload.Syntax).FromEntry)
                || flow.ReachingDefinitions(changed, static held => held switch {
                    IArrayElementReferenceOperation array => array.ArrayReference,
                    IVariableDeclaratorOperation { Parent: IForEachLoopOperation loop } => loop.Collection,
                    _ => null,
                }) is not { IsEmpty: false } origins
                || !origins.All(origin => Target(origin) is { } giver && (Among(giver, sdk.ObjectGivers) || Same(giver.ContainingType, table)))) return;

            ImmutableArray<object> identity = flow.Identity(changed);
            ImmutableArray<object> value = payload is null ? [] : flow.Identity(payload);
            bool Owns(IOperation document)
                => (flow.ReachingDefinitions(document) is [IPropertyReferenceOperation { Property: var property, Instance: { } owner }] && Same(property, documentOf) && Object(owner))
                || (flow.Identity(document) is { IsEmpty: false } documentIdentity
                && origins.All(origin => (origin switch {
                    IMemberReferenceOperation access => access.Instance,
                    IInvocationOperation call => call.Instance,
                    _ => null,
                }) is { } tableReceiver && flow.ReachingDefinitions(tableReceiver) is [IPropertyReferenceOperation { Property: var objects, Instance: { } source }]
                    && Among(objects, sdk.Objects) && DataFlow.SameIdentity(flow.Identity(source), documentIdentity)));
            bool Object(IOperation candidate)
                => flow.ReachingDefinitions(candidate) is [var origin] && origin switch {
                    IPropertyReferenceOperation { Property: var id, Instance: { } owner } when Among(id, sdk.ObjectIds) => Object(owner),
                    IObjectCreationOperation { Type: var made, Arguments: var arguments } when Same(made, reference)
                        => arguments.FirstOrDefault(argument => Same(argument.Parameter?.Type, sdk.RhinoObject) || Same(argument.Parameter?.Type, reference)) is { Value: var next }
                            ? Object(next)
                            : arguments.FirstOrDefault(argument => Same(argument.Parameter?.Type, sdk.Document)) is { Value: var document } && Owns(document)
                                && arguments.FirstOrDefault(argument => Same(argument.Parameter?.Type, guid)) is { Value: var key } && Object(key),
                    _ => DataFlow.SameIdentity(flow.Identity(origin), identity),
                };
            bool Persists(IOperation held)
                => held is IInvocationOperation { TargetMethod: var method, Instance: { } receiver } call && Overridden(method).Any(commit => Among(commit, sdk.Commits))
                && (method.Parameters.IsEmpty ? Object(receiver)
                    : flow.ReachingDefinitions(receiver) is [IPropertyReferenceOperation { Property: var objects, Instance: { } document }] && Among(objects, sdk.Objects)
                        && Owns(document) && Argument(call, 0) is { } key && Object(key)
                        && Argument(call, 1) is { } replacement && Typed(state) is INamedTypeSymbol type && Derives(method.Parameters[1].Type, type) && !value.IsEmpty
                        && DataFlow.SameIdentity(flow.Identity(replacement), value));
            if (!identity.IsEmpty && flow.Escapes(found, Persists))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.UncommittedChange, found.Syntax.GetLocation(), Label(member), changed.Syntax));
        }

        return sdk.ObjectStates.IsEmpty || sdk.Commits.IsEmpty ? [] : [
            new AnalyzerAction.MemberReference(effects, Find),
            new AnalyzerAction.Operation(
                [OperationKind.SimpleAssignment, OperationKind.CompoundAssignment, OperationKind.CoalesceAssignment, OperationKind.Increment, OperationKind.Decrement], Find),
        ];
    }
}
