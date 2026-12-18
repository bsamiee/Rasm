using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.RhinoCommon;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UncommittedChangeRule() : CompilationStartAnalyzer(Descriptors.UncommittedChange) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static held => new RhinoCommonSymbols(held));
        ImmutableArray<ISymbol> immediate = host.Members(
            "O:Rhino.Geometry.GeometryBase.SetUserString", "O:Rhino.Geometry.GeometryBase.DeleteUserString", "O:Rhino.Geometry.GeometryBase.DeleteAllUserStrings",
            "O:Rhino.DocObjects.ObjectAttributes.SetUserString", "O:Rhino.DocObjects.ObjectAttributes.DeleteUserString",
            "O:Rhino.DocObjects.ObjectAttributes.DeleteAllUserStrings");
        ImmutableArray<ITypeSymbol> holders = [.. sdk.ObjectStates.Select(MemberType).OfType<ITypeSymbol>()];
        INamedTypeSymbol? table = sdk.Objects.Select(MemberType).OfType<INamedTypeSymbol>().FirstOrDefault();
        INamedTypeSymbol? reference = host.Type("T:Rhino.DocObjects.ObjRef");
        INamedTypeSymbol? guid = host.Type(typeof(Guid));
        ISymbol? documentOf = host.Members("P:Rhino.DocObjects.RhinoObject.Document").FirstOrDefault();
        ISymbol? privateCopy = host.Members("M:Rhino.Runtime.CommonObject.EnsurePrivateCopy").FirstOrDefault();
        INamedTypeSymbol? texture = host.Type("T:Rhino.DocObjects.Texture");
        INamespaceSymbol? lists = host.Type("T:Rhino.Geometry.Collections.MeshVertexList")?.ContainingNamespace;
        ImmutableArray<ISymbol> effects = [
            .. sdk.GeometryEdits.Concat(sdk.AttributeEdits).Where(member => !OverriddenMembersAndSelf(member).Any(held => IsOneOf(held, immediate))),
            .. host.Members("O:Rhino.DocObjects.Texture.SetAlphaBlendValues", "O:Rhino.DocObjects.Texture.SetRGBBlendValues"),
        ];
        ConcurrentDictionary<IMethodSymbol, bool> commits = new(DeclarationComparer.s_shared);

        static IOperation? Element(IOperation held)
            => held switch {
                IArrayElementReferenceOperation array => array.ArrayReference,
                IVariableDeclaratorOperation { Parent: IForEachLoopOperation loop } => loop.Collection,
                _ => null,
            };

        bool Listed(ITypeSymbol? type) => IsSame(type?.ContainingNamespace, lists);

        IOperation? Shape(IOperation held) => held is IPropertyReferenceOperation { Instance: { } owner } part && (Listed(part.Type) || Listed(owner.Type)) ? owner : Element(held);

        bool Commits(IMethodSymbol method, CancellationToken cancellation) {
            return commits.GetOrAdd(method, held => TraverseBreadthFirst<IMethodSymbol>([held], called => Called(called).Where(IsInSource), DeclarationComparer.s_shared)
                .Any(called => called is { IsAbstract: true } or { IsVirtual: true } || Called(called).Any(next => OverriddenMembersAndSelf(next).Any(commit => IsOneOf(commit, sdk.Commits)))));

            IEnumerable<IMethodSymbol> Called(IMethodSymbol held)
                => (held.PartialImplementationPart ?? held).DeclaringSyntaxReferences
                    .SelectMany(declared => host.Operation(declared.GetSyntax(cancellation), cancellation)?.Descendants() ?? [])
                    .Select(TargetSymbol).OfType<IMethodSymbol>();
        }

        static bool Elsewhere(IOperation found, Func<IOperation, bool> settles)
            => FirstAncestor<IOperation>(found, static held => held is IAnonymousFunctionOperation or ILocalFunctionOperation) is { Syntax.Span: var function }
            && Root(found).Descendants().Any(held => !function.Contains(held.Syntax.Span) && settles(held));

        Diagnostic? Copied(DataFlow flow, IOperation found, ISymbol member, IOperation edited) {
            ImmutableArray<IOperation> origins = flow.ReachingDefinitions(edited, Element);
            ImmutableArray<ISymbol> stores = [
                .. from origin in origins
                   from store in TargetSymbol(origin) is { } giver && sdk.TextureStores.TryGetValue(OriginalDeclaration(giver), out ImmutableArray<ISymbol> writes) ? writes.Take(1) : []
                   select store,
            ];
            bool Read(IOperation held)
                => (Variable(held) is not null || held is IArrayElementReferenceOperation)
                && flow.ReachingDefinitions(held, Element).Any(origin => origins.Any(source => source.Syntax == origin.Syntax));
            bool Leaves(IOperation held) => IsPassedOn(held, Read);
            return stores is [var remedy, ..] && stores.Length == origins.Length && flow.Exits(found, Leaves) && !Elsewhere(found, Leaves)
                ? Diagnostic.Create(Descriptors.UncommittedChange, found.Syntax.GetLocation(), DisplayName(member), edited.Syntax, DisplayName(remedy)) : null;
        }

        void Find(IOperation found, OperationAnalysisContext analysis) {
            (IOperation? edited, ISymbol? member, IOperation? assigned) = found switch {
                IInvocationOperation call => (call.Instance, call.TargetMethod, null),
                IAssignmentOperation { Target: IMemberReferenceOperation write } assignment => (write.Instance, write.Member, assignment.Value),
                IIncrementOrDecrementOperation { Target: IMemberReferenceOperation write } => (write.Instance, write.Member, null),
                _ => (null, null, null),
            };
            if (edited is null || member is null
                || (!IsOneOf(member, sdk.ObjectStates) && !Listed(edited.Type) && !BaseTypesAndSelf(edited.Type).Any(type => IsOneOf(type, holders) || IsSame(type, texture)))) return;

            DataFlow flow = host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken);
            if (IsSame(edited.Type, texture)) {
                if (Copied(flow, found, member, edited) is { } lost) analysis.ReportDiagnostic(lost);
                return;
            }

            (IOperation? changed, ISymbol? state, IOperation? payload) = IsOneOf(member, sdk.ObjectStates) ? (edited, member, assigned)
                : flow.ReachingDefinitions(edited, Shape) is [IPropertyReferenceOperation { Property: var stateProperty, Instance: { } objectOwner } stateRead]
                    && IsOneOf(stateProperty, sdk.ObjectStates)
                    ? (objectOwner, stateProperty, stateRead) : default;
            if (changed is null || state is null
                || (!IsOneOf(member, sdk.ObjectStates) && payload is not null && privateCopy is not null
                    && !flow.Before(found, step => step is IInvocationOperation { TargetMethod: var method, Instance: { } receiver }
                        && OverriddenMembersAndSelf(method).Any(held => IsSame(held, privateCopy))
                        && flow.ReachingDefinitions(receiver) is [var copy] && copy.Syntax == payload.Syntax).FromEntry)
                || flow.ReachingDefinitions(changed, Element) is not { IsEmpty: false } origins
                || !origins.All(origin => TargetSymbol(origin) is { } giver && (IsOneOf(giver, sdk.ObjectGivers) || IsSame(giver.ContainingType, table)))) return;

            ImmutableArray<object> identity = flow.Identity(changed);
            ImmutableArray<object> value = payload is null ? [] : flow.Identity(payload);
            bool Owns(IOperation document)
                => (flow.ReachingDefinitions(document) is [IPropertyReferenceOperation { Property: var property, Instance: { } owner }] && IsSame(property, documentOf) && Object(owner))
                || (flow.Identity(document) is { IsEmpty: false } documentIdentity
                && origins.All(origin => (origin switch {
                    IMemberReferenceOperation access => access.Instance,
                    IInvocationOperation call => call.Instance,
                    _ => null,
                }) is { } tableReceiver && flow.ReachingDefinitions(tableReceiver) is [IPropertyReferenceOperation { Property: var objects, Instance: { } source }]
                    && IsOneOf(objects, sdk.Objects) && DataFlow.SameIdentity(flow.Identity(source), documentIdentity)));
            bool Object(IOperation candidate)
                => flow.ReachingDefinitions(candidate) is [var origin] && origin switch {
                    IPropertyReferenceOperation { Property: var id, Instance: { } owner } when IsOneOf(id, sdk.ObjectIds) => Object(owner),
                    IObjectCreationOperation { Type: var made, Arguments: var arguments } when IsSame(made, reference)
                        => arguments.FirstOrDefault(argument => IsSame(argument.Parameter?.Type, sdk.RhinoObject) || IsSame(argument.Parameter?.Type, reference)) is { Value: var next }
                            ? Object(next)
                            : arguments.FirstOrDefault(argument => IsSame(argument.Parameter?.Type, sdk.Document)) is { Value: var document } && Owns(document)
                                && arguments.FirstOrDefault(argument => IsSame(argument.Parameter?.Type, guid)) is { Value: var key } && Object(key),
                    _ => DataFlow.SameIdentity(flow.Identity(origin), identity) || Keyed(origin),
                };
            bool Keyed(IOperation key)
                => IsSame(key.Type, guid) && flow.Identity(key) is { IsEmpty: false } sought
                && origins.All(origin => origin is IInvocationOperation find && IsOneOf(find.TargetMethod, sdk.ObjectFinds)
                    && Argument(find, 0) is { } finding && DataFlow.SameIdentity(flow.Identity(finding), sought));
            bool Persists(IOperation held)
                => held is IInvocationOperation { TargetMethod: var method, Instance: { } receiver } call && OverriddenMembersAndSelf(method).Any(commit => IsOneOf(commit, sdk.Commits))
                && (method.Parameters.IsEmpty ? Object(receiver)
                    : flow.ReachingDefinitions(receiver) is [IPropertyReferenceOperation { Property: var objects, Instance: { } document }] && IsOneOf(objects, sdk.Objects)
                        && Owns(document) && Argument(call, 0) is { } key && Object(key)
                        && Argument(call, 1) is { } replacement && MemberType(state) is INamedTypeSymbol type && InheritsFrom(method.Parameters[1].Type, type) && !value.IsEmpty
                        && DataFlow.SameIdentity(flow.Identity(replacement), value));
            bool Ours(IOperation held) => Object(held) || DataFlow.SameIdentity(flow.Identity(held), value);
            bool Given(IMethodSymbol method, ImmutableArray<IArgumentOperation> arguments)
                => !InAssemblyOf(method, sdk.RhinoObject)
                && (IsInSource(method)
                    ? (method.MethodKind is MethodKind.LocalFunction || arguments.Any(argument => Ours(argument.Value))) && Commits(method, analysis.CancellationToken)
                    : arguments.Any(argument => InAssemblyOf(argument.Parameter?.Type, sdk.RhinoObject) && Ours(argument.Value)));
            bool Settles(IOperation held)
                => held switch {
                    IAnonymousFunctionOperation function => function.Body.Descendants().Any(Settles),
                    IInvocationOperation call => Persists(call) || Given(call.TargetMethod, call.Arguments),
                    IObjectCreationOperation { Constructor: { } made, Arguments: var arguments }
                        => !InAssemblyOf(made, sdk.RhinoObject) && arguments.Any(argument => Ours(argument.Value)),
                    _ => Variable(held) is not null && ExplicitParent(held) is not IArgumentOperation && IsPassedOn(held, Ours),
                };
            if (!identity.IsEmpty && flow.Escapes(found, Settles) && !Elsewhere(found, Settles))
                analysis.ReportDiagnostic(Diagnostic.Create(
                    Descriptors.UncommittedChange, found.Syntax.GetLocation(), DisplayName(member), changed.Syntax, DisplayName(sdk.Commits[0])));
        }

        return sdk.ObjectStates.IsEmpty || sdk.Commits.IsEmpty ? [] : [
            new AnalyzerAction.MemberReference(effects, Find),
            new AnalyzerAction.Operation(
                [OperationKind.SimpleAssignment, OperationKind.CompoundAssignment, OperationKind.CoalesceAssignment, OperationKind.Increment, OperationKind.Decrement], Find),
        ];
    }
}
