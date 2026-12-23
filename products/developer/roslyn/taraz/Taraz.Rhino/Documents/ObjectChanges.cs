using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

file sealed class StateSymbols(CompilationStart host, RhinoCommonSymbols sdk) {
    private readonly ConcurrentDictionary<IMethodSymbol, bool> _commits = new(DeclarationComparer.s_shared);

    private readonly ImmutableArray<ISymbol> _stateTypes = [.. sdk.ObjectStates.Select(MemberType).OfType<ISymbol>()];

    private readonly INamespaceSymbol? _lists = sdk.Edits.Components.FirstOrDefault()?.ContainingNamespace;

    internal INamedTypeSymbol? Texture { get; } = host.Type("T:Rhino.DocObjects.Texture");

    internal INamedTypeSymbol? Reference { get; } = host.Type("T:Rhino.DocObjects.ObjRef");

    internal INamedTypeSymbol? Id { get; } = host.Type(typeof(Guid));

    internal ImmutableArray<ISymbol> ObjectTables { get; } = [.. sdk.Objects.Select(MemberType).OfType<ISymbol>()];

    internal ImmutableArray<ISymbol> ObjectDocuments { get; } = host.Members("P:Rhino.DocObjects.RhinoObject.Document");

    internal ImmutableArray<ISymbol> ObjectLookups { get; } = host.Members(
        "M:Rhino.DocObjects.ObjRef.Object", "M:Rhino.DocObjects.RhinoObject.FromRuntimeSerialNumber(System.UInt32)");

    internal ImmutableArray<ISymbol> ObjectIds { get; } = host.Members("P:Rhino.DocObjects.RhinoObject.Id");

    internal ImmutableArray<ISymbol> ObjectFinds { get; } = host.Members(
        "M:Rhino.DocObjects.Tables.ObjectTable.FindId(System.Guid)", "M:Rhino.DocObjects.Tables.ObjectTable.Find(System.Guid)");

    internal ImmutableArray<ISymbol> PrivateCopies { get; } = host.Members("M:Rhino.Runtime.CommonObject.EnsurePrivateCopy");

    internal ImmutableDictionary<ISymbol, ISymbol> TextureStores { get; } = (
        from texture in host.Members("T:Rhino.DocObjects.Texture")
        from owner in host.Members(
            "T:Rhino.DocObjects.Material", "T:Rhino.DocObjects.PhysicallyBasedMaterial", "T:Rhino.Display.DisplayMaterial", "T:Rhino.Display.DisplayAttributeMaterial")
            .OfType<INamedTypeSymbol>()
        from read in owner.GetMembers().OfType<IMethodSymbol>()
        where read.Name.StartsWith("Get", StringComparison.Ordinal) && IsSame(read.ReturnType is IArrayTypeSymbol { ElementType: var element } ? element : read.ReturnType, texture)
        from write in owner.GetMembers($"Set{read.Name[3..].TrimEnd('s')}").OfType<IMethodSymbol>()
            .Where(candidate => candidate.Parameters is [{ Type: var stored }, ..] && IsSame(stored, texture)).Take(1)
        select (Read: (ISymbol)read, Write: (ISymbol)write)).ToImmutableDictionary(static pair => pair.Read, static pair => pair.Write, DeclarationComparer.s_shared);

    // --- [OBJECT_STATE]

    internal IOperation? Shape(IOperation value)
        => value is IPropertyReferenceOperation { Instance: { } owner } part && (IsList(part.Type) || IsList(owner.Type)) ? owner : RhinoCommonSymbols.SourceCollection(value);

    internal bool HoldsState(ITypeSymbol? type) => IsList(type) || BaseTypesAndSelf(type).Any(ancestor => IsOneOf(ancestor, _stateTypes) || IsSame(ancestor, Texture));

    private bool IsList(ITypeSymbol? type) => IsSame(type?.ContainingNamespace, _lists);

    // --- [COMMITS]

    internal bool Commits(IMethodSymbol method, CancellationToken token) {
        return _commits.GetOrAdd(method, entry => TraverseBreadthFirst<IMethodSymbol>([entry], body => IsInSource(body) ? Called(body) : [], DeclarationComparer.s_shared)
            .Any(body => (IsInSource(body) && !IsNonVirtual(body)) || OverriddenMembersAndSelf(body).Any(commit => IsOneOf(commit, sdk.Edits.Commits))));

        IEnumerable<IMethodSymbol> Called(IMethodSymbol body)
            => (body.PartialImplementationPart ?? body).DeclaringSyntaxReferences
                .SelectMany(declaration => host.Operation(declaration.GetSyntax(token), token)?
                    .Descendants(static step => step is not (IAnonymousFunctionOperation or ILocalFunctionOperation)) ?? [])
                .OfType<IInvocationOperation>().Select(static call => call.TargetMethod);
    }

    internal static bool IsSettledOutside(IOperation edit, DataFlow flow, Func<IOperation, bool> settles)
        => CallGraph.EnclosingFunction(edit) switch {
            ILocalFunctionOperation local when local.Parent is { } parent => ContainingBody(parent).Descendants(static step => step is not (IAnonymousFunctionOperation or ILocalFunctionOperation))
                .OfType<IInvocationOperation>().Where(call => IsSame(call.TargetMethod, local.Symbol)).ToImmutableArray() is { IsEmpty: false } calls
                && calls.All(call => !flow.Exits(call, settles)),
            IAnonymousFunctionOperation lambda when ExplicitParent(lambda) is IDelegateCreationOperation creation
                => !flow.Exits(creation, settles),
            _ => false,
        };
}

file sealed class StateEdit(
    IOperation edit, IOperation changed, ISymbol state, IOperation? value, StateSymbols symbols, RhinoCommonSymbols sdk, DataFlow flow, CancellationToken token) {
    private readonly ImmutableArray<IOperation> _origins = flow.ReachingDefinitions(changed, RhinoCommonSymbols.SourceCollection);

    private readonly ImmutableArray<object> _object = flow.Identity(changed);

    private readonly ImmutableArray<object> _value = value is null ? [] : flow.Identity(value);

    internal bool IsLost
        => !_origins.IsEmpty
        && _origins.All(origin => TargetSymbol(origin) is { } lookup
            && (IsOneOf(lookup, symbols.ObjectLookups) || IsOneOf(lookup, sdk.Objects) || IsOneOf(lookup.ContainingType, symbols.ObjectTables)))
        && !_object.IsEmpty && flow.Escapes(edit, Settles) && !StateSymbols.IsSettledOutside(edit, flow, Settles);

    // --- [IDENTITY]

    private IOperation? OriginDocument(IOperation origin)
        => origin is IPropertyReferenceOperation { Property: var direct, Instance: { } directSource } && IsOneOf(direct, sdk.Objects)
            ? directSource
            : CallGraph.Instance(origin) is { } table
                && flow.ReachingDefinitions(table) is [IPropertyReferenceOperation { Property: var objects, Instance: { } source }]
                && IsOneOf(objects, sdk.Objects) ? source : null;

    private bool IsObjectDocument(IOperation document)
        => (flow.ReachingDefinitions(document) is [IPropertyReferenceOperation { Property: var property, Instance: { } owner }]
            && IsOneOf(property, symbols.ObjectDocuments) && IsObject(owner))
        || (flow.Identity(document) is { IsEmpty: false } identity
            && _origins.All(origin => OriginDocument(origin) is { } source && DataFlow.SameIdentity(flow.Identity(source), identity)));

    private bool IsObject(IOperation candidate)
        => flow.ReachingDefinitions(candidate) is [var origin] && origin switch {
            IPropertyReferenceOperation { Property: var id, Instance: { } owner } when IsOneOf(id, symbols.ObjectIds) => IsObject(owner),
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
        && _origins.All(origin => origin is IInvocationOperation find && IsOneOf(find.TargetMethod, symbols.ObjectFinds)
            && Argument(find, 0) is { } searched && DataFlow.SameIdentity(flow.Identity(searched), identity));

    private bool IsObjectOrValue(IOperation operation) => IsObject(operation) || DataFlow.SameIdentity(flow.Identity(operation), _value);

    // --- [COMMITS]

    private bool IsHandedOver(IMethodSymbol method, ImmutableArray<IArgumentOperation> arguments)
        => !InAssemblyOf(method, sdk.RhinoObject)
        && (IsInSource(method)
            ? (method.MethodKind is MethodKind.LocalFunction || arguments.Any(argument => IsObjectOrValue(argument.Value))) && symbols.Commits(method, token)
            : arguments.Any(argument => InAssemblyOf(argument.Parameter?.Type, sdk.RhinoObject) && IsObjectOrValue(argument.Value)));

    private bool Settles(IOperation operation)
        => operation switch {
            IAnonymousFunctionOperation function => function.Body.Descendants().Any(Settles),
            IInvocationOperation { TargetMethod: var method, Instance: { } receiver } call when OverriddenMembersAndSelf(method).Any(commit => IsOneOf(commit, sdk.Edits.Commits))
                => method.Parameters.IsEmpty ? IsObject(receiver)
                    : flow.ReachingDefinitions(receiver) is [IPropertyReferenceOperation { Property: var objects, Instance: { } document }] && IsOneOf(objects, sdk.Objects)
                        && IsObjectDocument(document) && Argument(call, 0) is { } id && IsObject(id)
                        && Argument(call, 1) is { } replacement && MemberType(state) is INamedTypeSymbol type && InheritsFrom(method.Parameters[1].Type, type)
                        && DataFlow.SameIdentity(flow.Identity(replacement), _value),
            IInvocationOperation call => IsHandedOver(call.TargetMethod, call.Arguments),
            IObjectCreationOperation { Constructor: var constructor, Arguments: var arguments }
                => !InAssemblyOf(constructor, sdk.RhinoObject) && arguments.Any(argument => IsObjectOrValue(argument.Value)),
            _ => Variable(operation) is not null && ExplicitParent(operation) is not IArgumentOperation && IsPassedOn(operation, IsObjectOrValue),
        };
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UncommittedChangeRule() : CompilationStartAnalyzer(Descriptors.UncommittedChange) {
    private static readonly ImmutableArray<string> s_attributeEdits = [
        "Transform", "SetCustomSectionStyle", "RemoveCustomSectionStyle", "SetCustomLinetype", "RemoveCustomLinetype", "SetDisplayModeOverride",
        "RemoveDisplayModeOverride", "AddHideInDetailOverride", "RemoveHideInDetailOverride", "SetActiveInViewportOverrides", "AddActiveInViewportOverride",
        "RemoveActiveInViewportOverride", "SetObjectFrame", "ClearRenderingAttributes", "AddToGroup", "RemoveFromGroup", "RemoveFromAllGroups",
    ];

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static start => new RhinoCommonSymbols(start));
        if (sdk.ObjectStates.IsEmpty || sdk.Edits.Commits.IsEmpty) return [];

        StateSymbols symbols = host.Table(start => new StateSymbols(start, sdk));
        ImmutableArray<ISymbol> immediateEdits = host.Members(
            "O:Rhino.Geometry.GeometryBase.SetUserString", "O:Rhino.Geometry.GeometryBase.DeleteUserString", "O:Rhino.Geometry.GeometryBase.DeleteAllUserStrings");

        (IOperation Changed, ISymbol Commit)? LostTexture(IOperation edit, IOperation texture, DataFlow flow) {
            ImmutableArray<IOperation> origins = flow.ReachingDefinitions(texture, RhinoCommonSymbols.SourceCollection);
            ImmutableArray<ISymbol> stores = [
                .. origins.Select(origin => TargetSymbol(origin) is { } read && symbols.TextureStores.TryGetValue(read, out ISymbol? store) ? store : null).OfType<ISymbol>(),
            ];
            bool IsCopy(IOperation value)
                => (Variable(value) is not null || value is IArrayElementReferenceOperation)
                && flow.ReachingDefinitions(value, RhinoCommonSymbols.SourceCollection).Any(origin => origins.Any(source => source.Syntax == origin.Syntax));
            bool PassesCopy(IOperation operation) => IsPassedOn(operation, IsCopy);
            return stores is [var store, ..] && stores.Length == origins.Length && flow.Exits(edit, PassesCopy) && !StateSymbols.IsSettledOutside(edit, flow, PassesCopy)
                ? (texture, store) : null;
        }

        (IOperation Changed, ISymbol Commit)? LostState(IOperation edit, IOperation owner, ISymbol member, IOperation? assigned, DataFlow flow, CancellationToken cancellation) {
            bool IsPrivateCopy(IOperation state)
                => flow.Before(edit, step => step is IInvocationOperation { TargetMethod: var method, Instance: { } receiver }
                    && OverriddenMembersAndSelf(method).Any(overridden => IsOneOf(overridden, symbols.PrivateCopies))
                    && flow.ReachingDefinitions(receiver) is [var copy] && copy.Syntax == state.Syntax) is ( { IsEmpty: false }, false);
            return (IsOneOf(member, sdk.ObjectStates) ? (owner, member, assigned)
                    : flow.ReachingDefinitions(owner, symbols.Shape) is [IPropertyReferenceOperation { Property: var state, Instance: { } stateOwner } read]
                        && IsOneOf(state, sdk.ObjectStates) && !IsPrivateCopy(read)
                        ? (stateOwner, state, read) : default((IOperation, ISymbol, IOperation?)?)) is (var changed, var property, var value)
                && new StateEdit(edit, changed, property, value, symbols, sdk, flow, cancellation).IsLost ? (changed, sdk.Edits.Commits[0]) : null;
        }

        IEnumerable<Diagnostic> LostChanges(IOperation edit, OperationAnalysisContext analysis)
            => Target(edit) is ( { } owner, { } member, var assigned) && (IsOneOf(member, sdk.ObjectStates) || symbols.HoldsState(owner.Type))
                && host.Flow(edit, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                && (IsSame(owner.Type, symbols.Texture) ? LostTexture(edit, owner, flow) : LostState(edit, owner, member, assigned, flow, analysis.CancellationToken))
                    is (var changed, var commit)
                ? [Diagnostic.Create(Descriptors.UncommittedChange, edit.Syntax.GetLocation(), DisplayName(member), changed.Syntax, DisplayName(commit))]
                : [];

        return [
            new AnalyzerAction.MemberReference([
                .. sdk.Edits.Geometry.Where(member => !OverriddenMembersAndSelf(member).Any(overridden => IsOneOf(overridden, immediateEdits))),
                .. GetMethods(host.Type("T:Rhino.DocObjects.ObjectAttributes"), s_attributeEdits),
                .. host.Members("O:Rhino.DocObjects.Texture.SetAlphaBlendValues", "O:Rhino.DocObjects.Texture.SetRGBBlendValues"),
            ], LostChanges),
            new AnalyzerAction.Operation(
                [OperationKind.SimpleAssignment, OperationKind.CompoundAssignment, OperationKind.CoalesceAssignment, OperationKind.Increment, OperationKind.Decrement], LostChanges),
        ];
    }

    private static (IOperation? Owner, ISymbol? Member, IOperation? Value) Target(IOperation edit)
        => edit switch {
            IInvocationOperation call => (call.Instance, call.TargetMethod, null),
            IAssignmentOperation { Target: IMemberReferenceOperation target } assignment => (target.Instance, target.Member, assignment.Value),
            IIncrementOrDecrementOperation { Target: IMemberReferenceOperation target } => (target.Instance, target.Member, null),
            _ => (null, null, null),
        };
}
