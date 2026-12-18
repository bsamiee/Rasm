using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.RhinoCommon;

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class StateSymbols(CompilationStart host, RhinoCommonSymbols sdk) {
    private readonly ConcurrentDictionary<IMethodSymbol, bool> _commits = new(DeclarationComparer.s_shared);

    private readonly ImmutableArray<ISymbol> _stateTypes = [.. sdk.ObjectStates.Select(MemberType).OfType<ISymbol>()];

    private readonly INamespaceSymbol? _lists = host.Type("T:Rhino.Geometry.Collections.MeshVertexList")?.ContainingNamespace;

    internal INamedTypeSymbol? Texture { get; } = host.Type("T:Rhino.DocObjects.Texture");

    internal INamedTypeSymbol? Reference { get; } = host.Type("T:Rhino.DocObjects.ObjRef");

    internal INamedTypeSymbol? Id { get; } = host.Type(typeof(Guid));

    internal ImmutableArray<ISymbol> ObjectTables { get; } = [.. sdk.Objects.Select(MemberType).OfType<ISymbol>()];

    internal ImmutableArray<ISymbol> ObjectDocuments { get; } = host.Members("P:Rhino.DocObjects.RhinoObject.Document");

    internal ImmutableArray<ISymbol> PrivateCopies { get; } = host.Members("M:Rhino.Runtime.CommonObject.EnsurePrivateCopy");

    // --- [VALUES]

    internal static IOperation? Collection(IOperation value)
        => value switch {
            IArrayElementReferenceOperation element => element.ArrayReference,
            IVariableDeclaratorOperation { Parent: IForEachLoopOperation loop } => loop.Collection,
            _ => null,
        };

    internal IOperation? Shape(IOperation value) => value is IPropertyReferenceOperation { Instance: { } owner } part && (IsList(part.Type) || IsList(owner.Type)) ? owner : Collection(value);

    internal bool HoldsState(ITypeSymbol? type) => IsList(type) || BaseTypesAndSelf(type).Any(ancestor => IsOneOf(ancestor, _stateTypes) || IsSame(ancestor, Texture));

    private bool IsList(ITypeSymbol? type) => IsSame(type?.ContainingNamespace, _lists);

    // --- [COMMITS]

    internal bool Commits(IMethodSymbol method, CancellationToken token) {
        return _commits.GetOrAdd(method, entry => TraverseBreadthFirst<IMethodSymbol>([entry], body => Called(body).Where(IsInSource), DeclarationComparer.s_shared)
            .Any(body => body is { IsAbstract: true } or { IsVirtual: true } || Called(body).Any(call => OverriddenMembersAndSelf(call).Any(member => IsOneOf(member, sdk.Commits)))));

        IEnumerable<IMethodSymbol> Called(IMethodSymbol body)
            => (body.PartialImplementationPart ?? body).DeclaringSyntaxReferences
                .SelectMany(declaration => host.Operation(declaration.GetSyntax(token), token)?.Descendants() ?? [])
                .Select(TargetSymbol).OfType<IMethodSymbol>();
    }

    internal static bool IsSettledOutside(IOperation edit, Func<IOperation, bool> settles)
        => CallGraph.EnclosingFunction(edit) is { Syntax.Span: var function }
        && Root(edit).Descendants().Any(operation => !function.Contains(operation.Syntax.Span) && settles(operation));
}

file sealed class StateEdit(
    IOperation edit, IOperation changed, ISymbol state, IOperation? value, StateSymbols symbols, RhinoCommonSymbols sdk, DataFlow flow, CancellationToken token) {
    private readonly ImmutableArray<IOperation> _origins = flow.ReachingDefinitions(changed, StateSymbols.Collection);

    private readonly ImmutableArray<object> _object = flow.Identity(changed);

    private readonly ImmutableArray<object> _value = value is null ? [] : flow.Identity(value);

    internal bool IsLost
        => !_origins.IsEmpty && _origins.All(origin => TargetSymbol(origin) is { } lookup && (IsOneOf(lookup, sdk.ObjectLookups) || IsOneOf(lookup.ContainingType, symbols.ObjectTables)))
        && !_object.IsEmpty && flow.Escapes(edit, Settles) && !StateSymbols.IsSettledOutside(edit, Settles);

    // --- [IDENTITY]

    private bool IsObjectDocument(IOperation document)
        => (flow.ReachingDefinitions(document) is [IPropertyReferenceOperation { Property: var property, Instance: { } owner }]
            && IsOneOf(property, symbols.ObjectDocuments) && IsObject(owner))
        || (flow.Identity(document) is { IsEmpty: false } identity && _origins.All(origin => CallGraph.Instance(origin) is { } table
            && flow.ReachingDefinitions(table) is [IPropertyReferenceOperation { Property: var objects, Instance: { } source }]
            && IsOneOf(objects, sdk.Objects) && DataFlow.SameIdentity(flow.Identity(source), identity)));

    private bool IsObject(IOperation candidate)
        => flow.ReachingDefinitions(candidate) is [var origin] && origin switch {
            IPropertyReferenceOperation { Property: var id, Instance: { } owner } when IsOneOf(id, sdk.ObjectIds) => IsObject(owner),
            IObjectCreationOperation { Type: var type, Arguments: var arguments } when IsSame(type, symbols.Reference) => RefersToObject(arguments),
            _ => DataFlow.SameIdentity(flow.Identity(origin), _object) || IsSearchedId(origin),
        };

    private bool RefersToObject(ImmutableArray<IArgumentOperation> arguments) {
        IOperation? Value(ITypeSymbol? type) => arguments.FirstOrDefault(argument => IsSame(argument.Parameter?.Type, type))?.Value;
        return (Value(sdk.RhinoObject) ?? Value(symbols.Reference)) is { } source
            ? IsObject(source)
            : Value(sdk.Document) is { } document && IsObjectDocument(document) && Value(symbols.Id) is { } id && IsObject(id);
    }

    private bool IsSearchedId(IOperation id)
        => IsSame(id.Type, symbols.Id) && flow.Identity(id) is { IsEmpty: false } identity
        && _origins.All(origin => origin is IInvocationOperation find && IsOneOf(find.TargetMethod, sdk.ObjectFinds)
            && Argument(find, 0) is { } searched && DataFlow.SameIdentity(flow.Identity(searched), identity));

    private bool IsObjectOrValue(IOperation operation) => IsObject(operation) || DataFlow.SameIdentity(flow.Identity(operation), _value);

    // --- [COMMITS]

    private bool Persists(IInvocationOperation call)
        => call is { TargetMethod: var method, Instance: { } receiver } && OverriddenMembersAndSelf(method).Any(member => IsOneOf(member, sdk.Commits))
        && (method.Parameters.IsEmpty ? IsObject(receiver)
            : flow.ReachingDefinitions(receiver) is [IPropertyReferenceOperation { Property: var objects, Instance: { } document }] && IsOneOf(objects, sdk.Objects)
                && IsObjectDocument(document) && Argument(call, 0) is { } id && IsObject(id)
                && Argument(call, 1) is { } replacement && MemberType(state) is INamedTypeSymbol type && InheritsFrom(method.Parameters[1].Type, type)
                && DataFlow.SameIdentity(flow.Identity(replacement), _value));

    private bool IsHandedOver(IMethodSymbol method, ImmutableArray<IArgumentOperation> arguments)
        => !InAssemblyOf(method, sdk.RhinoObject)
        && (IsInSource(method)
            ? (method.MethodKind is MethodKind.LocalFunction || arguments.Any(argument => IsObjectOrValue(argument.Value))) && symbols.Commits(method, token)
            : arguments.Any(argument => InAssemblyOf(argument.Parameter?.Type, sdk.RhinoObject) && IsObjectOrValue(argument.Value)));

    private bool Settles(IOperation operation)
        => operation switch {
            IAnonymousFunctionOperation function => function.Body.Descendants().Any(Settles),
            IInvocationOperation call => Persists(call) || IsHandedOver(call.TargetMethod, call.Arguments),
            IObjectCreationOperation { Constructor: var constructor, Arguments: var arguments }
                => !InAssemblyOf(constructor, sdk.RhinoObject) && arguments.Any(argument => IsObjectOrValue(argument.Value)),
            _ => Variable(operation) is not null && ExplicitParent(operation) is not IArgumentOperation && IsPassedOn(operation, IsObjectOrValue),
        };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UncommittedChangeRule() : CompilationStartAnalyzer(Descriptors.UncommittedChange) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static start => new RhinoCommonSymbols(start));
        StateSymbols symbols = new(host, sdk);
        ImmutableArray<ISymbol> immediateEdits = host.Members(
            "O:Rhino.Geometry.GeometryBase.SetUserString", "O:Rhino.Geometry.GeometryBase.DeleteUserString", "O:Rhino.Geometry.GeometryBase.DeleteAllUserStrings",
            "O:Rhino.DocObjects.ObjectAttributes.SetUserString", "O:Rhino.DocObjects.ObjectAttributes.DeleteUserString",
            "O:Rhino.DocObjects.ObjectAttributes.DeleteAllUserStrings");

        static (IOperation? Owner, ISymbol? Member, IOperation? Value) Target(IOperation edit)
            => edit switch {
                IInvocationOperation call => (call.Instance, call.TargetMethod, null),
                IAssignmentOperation { Target: IMemberReferenceOperation target } assignment => (target.Instance, target.Member, assignment.Value),
                IIncrementOrDecrementOperation { Target: IMemberReferenceOperation target } => (target.Instance, target.Member, null),
                _ => (null, null, null),
            };

        (IOperation Changed, ISymbol Commit)? LostTexture(IOperation edit, IOperation texture, DataFlow flow) {
            ImmutableArray<IOperation> origins = flow.ReachingDefinitions(texture, StateSymbols.Collection);
            ImmutableArray<ISymbol> stores = [.. origins.Select(TargetSymbol).OfType<ISymbol>().SelectMany(read => sdk.TextureStores[OriginalDeclaration(read)].Take(1))];
            bool IsCopy(IOperation value)
                => (Variable(value) is not null || value is IArrayElementReferenceOperation)
                && flow.ReachingDefinitions(value, StateSymbols.Collection).Any(origin => origins.Any(source => source.Syntax == origin.Syntax));
            bool PassesCopy(IOperation operation) => IsPassedOn(operation, IsCopy);
            return stores is [var store, ..] && stores.Length == origins.Length && flow.Exits(edit, PassesCopy) && !StateSymbols.IsSettledOutside(edit, PassesCopy) ? (texture, store) : null;
        }

        (IOperation Changed, ISymbol Commit)? LostState(IOperation edit, IOperation owner, ISymbol member, IOperation? assigned, DataFlow flow, CancellationToken cancellation) {
            bool IsPrivateCopy(IOperation state)
                => !flow.Before(edit, step => step is IInvocationOperation { TargetMethod: var method, Instance: { } receiver }
                    && OverriddenMembersAndSelf(method).Any(overridden => IsOneOf(overridden, symbols.PrivateCopies))
                    && flow.ReachingDefinitions(receiver) is [var copy] && copy.Syntax == state.Syntax).FromEntry;
            return (IsOneOf(member, sdk.ObjectStates) ? (owner, member, assigned)
                    : flow.ReachingDefinitions(owner, symbols.Shape) is [IPropertyReferenceOperation { Property: var state, Instance: { } stateOwner } read]
                        && IsOneOf(state, sdk.ObjectStates) && !IsPrivateCopy(read)
                        ? (stateOwner, state, read) : default((IOperation, ISymbol, IOperation?)?)) is (var changed, var property, var value)
                && new StateEdit(edit, changed, property, value, symbols, sdk, flow, cancellation).IsLost ? (changed, sdk.Commits[0]) : null;
        }

        IEnumerable<Diagnostic> LostChanges(IOperation edit, OperationAnalysisContext analysis)
            => Target(edit) is ( { } owner, { } member, var assigned) && (IsOneOf(member, sdk.ObjectStates) || symbols.HoldsState(owner.Type))
                && host.Flow(edit, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                && (IsSame(owner.Type, symbols.Texture) ? LostTexture(edit, owner, flow) : LostState(edit, owner, member, assigned, flow, analysis.CancellationToken))
                    is (var changed, var commit)
                ? [Diagnostic.Create(Descriptors.UncommittedChange, edit.Syntax.GetLocation(), DisplayName(member), changed.Syntax, DisplayName(commit))]
                : [];

        return sdk.ObjectStates.IsEmpty || sdk.Commits.IsEmpty ? [] : [
            new AnalyzerAction.MemberReference([
                .. sdk.GeometryEdits.Concat(sdk.AttributeEdits).Where(member => !OverriddenMembersAndSelf(member).Any(overridden => IsOneOf(overridden, immediateEdits))),
                .. host.Members("O:Rhino.DocObjects.Texture.SetAlphaBlendValues", "O:Rhino.DocObjects.Texture.SetRGBBlendValues"),
            ], LostChanges),
            new AnalyzerAction.Operation(
                [OperationKind.SimpleAssignment, OperationKind.CompoundAssignment, OperationKind.CoalesceAssignment, OperationKind.Increment, OperationKind.Decrement], LostChanges),
        ];
    }
}
