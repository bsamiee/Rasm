using System.Collections.Immutable;
using System.Data.Common;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Xml;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.ControlFlow;
using Taraz.CSharp.LanguageExt;
using Taraz.CSharp.Semantics;

namespace Taraz.CSharp.Resources;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class Ownership(CompilationStart host) {
    private readonly Disposal _runtime = host.Table(static start => new Disposal(start));
    private readonly LanguageExtSymbols _package = LanguageExtSymbols.For(host);
    private readonly ImmutableArray<ISymbol> _newResources = host.Members(MemberRole.NewResource);
    private readonly ImmutableArray<ISymbol> _ownedOutputs = host.Members(MemberRole.OwnedOutput);
    private readonly ImmutableArray<ISymbol> _conditionalOwners = host.Members(MemberRole.ConditionalOwner);
    private readonly ImmutableArray<ISymbol> _completions = host.Members("O:System.Threading.Tasks.TaskCompletionSource`1.TrySetResult");
    private readonly ImmutableArray<ISymbol> _leases = host.Members("O:BitFaster.Caching.IScopedAsyncCache`2.ScopedGetOrAddAsync",
        "O:BitFaster.Caching.IScopedAsyncAlternateLookup`3.ScopedGetOrAddAsync");
    private readonly TaskFacts _taskFacts = host.Table(static start => new TaskFacts(start));
    private readonly ImmutableArray<ISymbol> _nativeWrappers = host.Members("O:ObjCRuntime.Runtime.GetINativeObject");
    private readonly ImmutableArray<ISymbol> _files = host.Members("T:System.IO.File", "T:System.IO.FileInfo");
    private readonly ImmutableArray<ISymbol> _ignores = host.Members("O:LanguageExt.Prelude.ignore");

    private readonly ImmutableArray<ISymbol> _closeMethods = host.Members([
        .. new[] {
            typeof(Stream), typeof(TextReader), typeof(TextWriter), typeof(BinaryReader), typeof(BinaryWriter), typeof(WaitHandle), typeof(SafeHandle),
            typeof(Socket), typeof(TcpClient), typeof(DbConnection), typeof(DbDataReader), typeof(XmlReader), typeof(XmlWriter),
        }.Select(static type => $"O:{type.FullName}.{nameof(Stream.Close)}"),
        "O:System.Diagnostics.Process.Close",
    ]);

    private readonly ImmutableArray<ISymbol> _optionalDisposals = [
        .. host.Members(MemberRole.OptionalDisposal),
        .. host.Members(
            $"T:{typeof(MemoryStream).FullName}", $"T:{typeof(StringReader).FullName}", $"T:{typeof(StringWriter).FullName}", "T:System.Windows.Forms.Form"),
    ];

    private readonly ImmutableArray<ISymbol> _tasks = host.Members(
        $"T:{typeof(Task).FullName}", $"T:{typeof(Task<>).FullName}", "T:System.Threading.Tasks.ValueTask", "T:System.Threading.Tasks.ValueTask`1");

    private readonly ImmutableArray<ISymbol> _wrappers = host.Members(
        "T:LanguageExt.Option`1", "T:LanguageExt.Fin`1", "T:LanguageExt.Either`2", "T:LanguageExt.Validation`2");

    internal bool TracksArguments => !_ownedOutputs.IsEmpty || !_conditionalOwners.IsEmpty || !_leases.IsEmpty;

    // --- [CREATION]

    internal bool IsNewResource(IOperation value)
        => value switch {
            IPropertyReferenceOperation { Property: var property } => IsOneOf(property, _newResources) && !IsWriteOnly(value),
            IInvocationOperation { TargetMethod: var method } => IsOneOf(method, _newResources)
                || (IsOneOf(method, _nativeWrappers) && method.TypeArguments is [{ TypeKind: TypeKind.Interface }]),
            _ => false,
        };

    internal bool IsCreation(IOperation value)
        => value switch {
            IObjectCreationOperation { Type: var type } => _runtime.IsDisposable(type),
            IInvocationOperation { TargetMethod: { ContainingType: var owner, ReturnType: var result } } => IsOneOf(owner, _files) && _runtime.IsDisposable(result),
            _ => false,
        };

    internal bool HasOptionalDisposal(ITypeSymbol? type) => BaseTypesAndSelf(type).Any(ancestor => IsOneOf(ancestor, _optionalDisposals));

    internal bool IsNewInstance(IOperation value, CancellationToken token)
        => TraverseBreadthFirst([value], result => result is IInvocationOperation { TargetMethod: var factory } && IsNonVirtual(factory) && _runtime.IsDisposable(factory.ReturnType)
                && host.ReturnedValue(factory, token) is { } returned ? [returned] : [])
            .Any(result => IsCreation(result) || IsNewResource(result));

    // --- [RELEASE]

    internal bool IsRelease(IMethodSymbol method) => _runtime.IsDispose(method) || OverridesOrImplements(method, contract => IsOneOf(contract, _closeMethods));

    internal bool IsUnreleased(IOperation value, CancellationToken token)
        => TraverseBreadthFirst<IOperation?>([value], use => (use is null ? null : ExplicitParent(use)) switch {
            _ when use is null => [],
            IInvocationOperation call when IsWrapper(use.Type) => CallbackUses(call, token),
            IInvocationOperation call when IsPlainResult(call.Type) && !IsRelease(call.TargetMethod) => [],
            IMemberReferenceOperation read when IsWriteOnly(read) || IsPlainResult(read.Type) => [],
            IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, OperatorMethod: null } or INameOfOperation => [],
            IExpressionStatementOperation when use is IAssignmentOperation || IsNewResource(use) => [],
            ISimpleAssignmentOperation { Target: IDiscardOperation } when IsNewResource(use) => [],
            IConditionalAccessOperation access when SkipConversions(access.Operation) == use
                => access.WhenNotNull.DescendantsAndSelf().OfType<IConditionalAccessInstanceOperation>().Take(1),
            (IConditionalAccessOperation or ICoalesceOperation or IConditionalOperation) and var choice => [choice],
            ISwitchExpressionArmOperation { Parent: ISwitchExpressionOperation choice } => [choice],
            IConversionOperation cast when IsWrapper(cast.Type) || _runtime.IsDisposable(cast.Type) => [cast],
            (IIsPatternOperation or ISwitchExpressionOperation or ISwitchOperation) and var match => PatternUses(use, match),
            IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol: { IsUsing: false, RefKind: RefKind.None } local } } => VariableUses(use, local).DefaultIfEmpty(),
            ISimpleAssignmentOperation { Target: IPropertyReferenceOperation { Property: var copy } } assignment when IsOneOf(copy, _newResources) => [assignment],
            IArgumentOperation { Parameter: { } parameter, Parent: var call } => ArgumentUses(use, parameter, call, token),
            _ => [null],
        }).All(static use => use is not null);

    internal bool IsStored(IOperation value, CancellationToken token)
        => ExplicitParent(value) switch {
            ISimpleAssignmentOperation { Target: IMemberReferenceOperation { Member: var target } } => !IsOneOf(target, _newResources),
            ISimpleAssignmentOperation { Target: IArrayElementReferenceOperation } or ICollectionExpressionOperation or IArrayInitializerOperation => true,
            IArgumentOperation => !IsUnreleased(value, token),
            _ => false,
        };

    internal bool IsAbandonedOutput(IArgumentOperation output, OperationAnalysisContext analysis)
        => output is { Parameter: { RefKind: RefKind.Out, Type: var type }, Parent: IInvocationOperation { TargetMethod: var method } call }
        && IsOneOf(method, _ownedOutputs) && _runtime.IsDisposable(type) && (output.Value is IDeclarationExpressionOperation { Expression: var declaration } ? declaration : output.Value) switch {
            IDiscardOperation => true,
            ILocalReferenceOperation { Local: var local } => Transfers(call, local, output.Value, analysis.CancellationToken) is var transfers
                && transfers.All(read => ContainingBody(read) == ContainingBody(call))
                && host.Flow(analysis, output)
                    .Exits(call, transfers.Contains, rejected: (condition, outcome) => IsSame(TypePatterns.NonNullSymbol(condition, !outcome), local)),
            _ => false,
        };

    internal IOperation? RejectedResource(IArgumentOperation argument, OperationAnalysisContext analysis) {
        if (argument is not { Value: var value, Parent: IInvocationOperation { TargetMethod: var method } call }
            || (!IsOneOf(method, _conditionalOwners) && !IsOneOf(method, _completions))) return null;
        DataFlow flow = host.Flow(analysis, argument);
        if (flow.ReachingDefinitions(value) is not [var resource]) return null;

        IOperation? acquisition = resource switch {
            IAwaitOperation awaited when IsOneOf(method, _completions) && flow.ReachingDefinitions(awaited.Operation, _taskFacts.ConfiguredTask)
                is [IInvocationOperation created] && OverridesOrImplements(created.TargetMethod, target => IsOneOf(target, _leases)) => created,
            _ when IsOneOf(method, _conditionalOwners) && (resource is not IObjectCreationOperation || IsInside<IAnonymousFunctionOperation>(resource))
                && IsNewInstance(resource, analysis.CancellationToken) => resource,
            _ => null,
        };
        if (acquisition is null || (IsOneOf(method, _completions) && call.Instance is { } promise
            && flow.ReachingDefinitions(promise) is [IObjectCreationOperation createdPromise]
            && flow.Copies(createdPromise).All(copy => copy == promise || copy == createdPromise
                || ExplicitParent(copy) is IVariableInitializerOperation || !flow.Reaches(copy, call, static _ => false)))) return null;

        IOperation source = SkipConversions(value);
        if (source is not ILocalReferenceOperation { Local: var local }) return source == resource ? acquisition : null;

        ImmutableArray<IOperation> transfers = Transfers(call, local, source, analysis.CancellationToken);
        return !local.IsUsing && transfers.All(read => ContainingBody(read) == ContainingBody(call))
            && !flow.Copies(resource).Any(copy => copy != resource && copy != source && Variable(copy) is ILocalSymbol other && !IsSame(other, local)
                && (other.IsUsing || !IsUnreleased(copy, analysis.CancellationToken)))
            && flow.Before(call, transfers.Contains).Nearest.IsEmpty
            && flow.Exits(call, transfers.Contains, rejected: (condition, outcome) => outcome && condition == call) ? acquisition : null;
    }

    internal IOperation? RejectedResource(IConditionalOperation choice, OperationAnalysisContext analysis)
        => ExplicitParent(choice) is IReturnOperation
        && choice is {
            Condition: IIsPatternOperation { Value: var tested, Pattern: IDeclarationPatternOperation { DeclaredSymbol: { } accepted, MatchedType: { } matched } } pattern,
            WhenTrue: var success, WhenFalse: { } refusal,
        }
        && (IsNullConstant(refusal) || _package.IsRefusal(refusal))
        && SkipConversions(success) is var result
        && IsSame(Variable(result is IInvocationOperation some && IsOneOf(some.TargetMethod, _package.Somes)
            && Argument(some, 0) is { } value ? SkipConversions(value) : result), accepted)
        && host.Flow(analysis, choice) is var flow
        && flow.ReachingDefinitions(tested) is [IOperation { Type: { IsReferenceType: true } source } resource]
        && !host.Compilation.ClassifyConversion(source, matched).IsImplicit && host.Compilation.ClassifyConversion(matched, source) is { IsReference: true, IsImplicit: true }
        && IsNewInstance(resource, analysis.CancellationToken)
        && (SkipConversions(tested) is ILocalReferenceOperation { Local: { IsUsing: false, RefKind: RefKind.None } local }
            ? Transfers(choice, local, SkipConversions(tested), analysis.CancellationToken) is var transfers
                && transfers.All(use => ContainingBody(use) == ContainingBody(choice))
                && flow.Before(pattern, transfers.Contains).Nearest.IsEmpty
                && flow.Exits(pattern, transfers.Contains, rejected: (condition, outcome) => outcome && condition.Syntax == pattern.Syntax)
            : SkipConversions(tested) == resource) ? resource : null;

    private ImmutableArray<IOperation> Transfers(IOperation call, ISymbol local, IOperation argument, CancellationToken token)
        => [.. References(call, local).Where(read => read != argument && !IsWrite(read) && !IsUnreleased(read, token))];

    // --- [USES]

    private IEnumerable<IOperation?> PatternUses(IOperation value, IOperation match)
        => from pattern in match is IIsPatternOperation test ? [test.Pattern] : SwitchArms(match)?.Arms.Select(static arm => arm.Test).OfType<IPatternOperation>() ?? []
           from part in pattern.DescendantsAndSelf()
           from local in AssignedVariables(part)
           where !IsPlainResult(MemberType(local))
           from use in VariableUses(value, local)
           select use;

    private static IEnumerable<IOperation?> VariableUses(IOperation within, ISymbol variable) => References(within, variable).Select(static use => IsWrite(use) ? null : use);

    private IEnumerable<IOperation?> ArgumentUses(IOperation value, IParameterSymbol parameter, IOperation? target, CancellationToken token)
        => target switch {
            IInvocationOperation { TargetMethod: var method } when IsOneOf(method, _ignores) => [],
            IInvocationOperation call when IsWrapper(value.Type) && InAssemblyOf(call.TargetMethod, _package.Option) => CallbackUses(call, token),
            IInvocationOperation call
                when IsWrapper(call.Type) && InAssemblyOf(call.TargetMethod, _package.Option) && parameter.OriginalDefinition.Type is ITypeParameterSymbol => [call],
            _ => ParameterUses(parameter.OriginalDefinition, token),
        };

    private IEnumerable<IOperation?> ParameterUses(IParameterSymbol parameter, CancellationToken token)
        => parameter is { RefKind: RefKind.None, ContainingSymbol: IMethodSymbol method } && IsNonVirtual(method) && host.Declaration(method, token) is { } body
            ? VariableUses(body, parameter)
            : [null];

    private IEnumerable<IOperation?> CallbackUses(IInvocationOperation call, CancellationToken token)
        => call.Arguments.Where(static argument => argument.Parameter?.Type.TypeKind is TypeKind.Delegate).SelectMany(argument => SkipConversions(argument.Value) switch {
            IDelegateCreationOperation { Target: (IAnonymousFunctionOperation or IMethodReferenceOperation) and var target }
                => (target is IAnonymousFunctionOperation lambda ? lambda.Symbol : ((IMethodReferenceOperation)target).Method).Parameters
                    .Where(parameter => ContainsDisposable(parameter.Type)).SelectMany(parameter => ParameterUses(parameter.OriginalDefinition, token)),
            _ => [null],
        }).Concat(IsWrapper(call.Type) || _runtime.IsDisposable(call.Type) ? [call] : ContainsDisposable(call.Type) ? [null] : []);

    // --- [RESULT_TYPES]

    internal bool ContainsDisposable(ITypeSymbol? type)
        => type switch {
            null => false,
            ITypeParameterSymbol or IDynamicTypeSymbol or { SpecialType: SpecialType.System_Object } => true,
            IArrayTypeSymbol array => ContainsDisposable(array.ElementType),
            INamedTypeSymbol named => _runtime.IsDisposable(named) || named.TypeArguments.Any(ContainsDisposable),
            _ => false,
        };

    private bool IsWrapper(ITypeSymbol? type) => IsOneOf(type, _wrappers) && ContainsDisposable(type);
    private bool IsPlainResult(ITypeSymbol? type) => IsPlainValue(type) || (type is INamedTypeSymbol task && IsOneOf(task, _tasks) && task.TypeArguments.All(IsPlainValue));

    private static bool IsPlainValue(ITypeSymbol? type)
        => type is { SpecialType: SpecialType.System_Void or SpecialType.System_String } or { IsUnmanagedType: true } or { IsValueType: true, SpecialType: not SpecialType.None };
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DisposablePropertyRule() : CompilationStartAnalyzer(Descriptors.DisposableProperty) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        Disposal runtime = host.Table(static start => new Disposal(start));
        Ownership ownership = host.Table(static start => new Ownership(start));
        return [
            new AnalyzerAction.Operation([OperationKind.Return], (operation, analysis)
                => operation is IReturnOperation { ReturnedValue: { } value }
                    && analysis.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.PropertyGet, AssociatedSymbol: IPropertySymbol property }
                    && (runtime.IsDisposable(property.Type)
                        || property.Type is { IsValueType: false, IsSealed: false, SpecialType: not SpecialType.System_String, TypeKind: not TypeKind.Delegate })
                    && !IsInside<IAnonymousFunctionOperation>(value) && !IsInside<ILocalFunctionOperation>(value)
                    && host.Flow(analysis, value) is var flow
                        ? from resource in flow.ReachingDefinitions(value)
                          where ownership.IsNewInstance(resource, analysis.CancellationToken) && IsReturnedOwner(resource)
                              && !flow.Copies(resource).Any(copy => ownership.IsStored(copy, analysis.CancellationToken))
                          select Diagnostic.Create(
                              Descriptors.DisposableProperty, resource.Syntax.GetLocation(), DisplayName(property), resource.Type?.ToDisplayString(s_displayFormat))
                        : []),
        ];
    }

    private static bool IsReturnedOwner(IOperation creation)
        => !Iterate(creation.Parent, static ancestor => ancestor.Parent).Any(static ancestor => ancestor is
            IAssignmentOperation { Target: IMemberReferenceOperation or IArrayElementReferenceOperation }
            or IVariableDeclaratorOperation { Symbol.IsUsing: true });
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnownedTemporaryRule() : CompilationStartAnalyzer(Descriptors.UnownedTemporary) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        Ownership ownership = host.Table(static start => new Ownership(start));
        return [
            new AnalyzerAction.Operation([OperationKind.ObjectCreation, OperationKind.Invocation, OperationKind.PropertyReference], (operation, analysis)
                => (ownership.IsNewResource(operation)
                        || (IsInside<IAnonymousFunctionOperation>(operation) && ownership.IsCreation(operation) && !ownership.HasOptionalDisposal(operation.Type)))
                    && TargetSymbol(operation) is { } member && !IsCapturedAsSyntax(operation, host) && !IsInside<INameOfOperation>(operation)
                    && ownership.IsUnreleased(operation, analysis.CancellationToken)
                        ? [Diagnostic.Create(Descriptors.UnownedTemporary, operation.Syntax.GetLocation(), DisplayName(member), operation.Type?.ToDisplayString(s_displayFormat))]
                        : []),
            new AnalyzerAction.Operation([OperationKind.Conditional], (operation, analysis)
                => operation is IConditionalOperation { WhenFalse: { } refusal } choice
                    && ownership.RejectedResource(choice, analysis) is { } resource && TargetSymbol(resource) is { } creator
                    ? [Diagnostic.Create(Descriptors.UnownedTemporary, resource.Syntax.GetLocation(), [refusal.Syntax.GetLocation()],
                        DisplayName(creator), resource.Type?.ToDisplayString(s_displayFormat))]
                    : []),
            .. ownership.TracksArguments
                ? [
                    new AnalyzerAction.Operation([OperationKind.Argument], (operation, analysis) => operation switch {
                        IArgumentOperation { Parameter.Type: var type, Parent: IInvocationOperation { TargetMethod: var method } } output when ownership.IsAbandonedOutput(output, analysis)
                            => [Diagnostic.Create(Descriptors.UnownedTemporary, output.Syntax.GetLocation(), DisplayName(method), type.ToDisplayString(s_displayFormat))],
                        IArgumentOperation argument when ownership.RejectedResource(argument, analysis) is { } resource && TargetSymbol(resource) is { } creator
                            => [Diagnostic.Create(Descriptors.UnownedTemporary, resource.Syntax.GetLocation(), DisplayName(creator),
                                SkipConversions(argument.Value).Type?.ToDisplayString(s_displayFormat))],
                        _ => [],
                    }),
                ]
                : ImmutableArray<AnalyzerAction>.Empty,
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SharedInstanceReleaseRule() : CompilationStartAnalyzer(Descriptors.SharedInstanceRelease) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        Disposal runtime = host.Table(static start => new Disposal(start));
        LanguageExtSymbols package = LanguageExtSymbols.For(host);
        TaskFacts tasks = host.Table(static start => new TaskFacts(start));
        ImmutableArray<ISymbol> completed = host.Members("O:System.Threading.Tasks.Task.FromResult", "O:System.Threading.Tasks.ValueTask.FromResult");
        ImmutableArray<ISymbol> shared = [.. host.Members(MemberRole.SharedInstance).SelectMany(Expand)];
        ImmutableArray<(ISymbol Member, INamedTypeSymbol Owner)> conditional = [
            .. from row in host.Rows("MemberRoles")
               where row is [_, nameof(MemberRole.SharedInstance), _]
               from owner in host.Members(row[2]).OfType<INamedTypeSymbol>()
               from member in host.Members(row[0]).SelectMany(Expand)
               where MayOverlap(MemberType(member), owner)
               select (member, owner),
        ];
        return shared.IsEmpty && conditional.IsEmpty ? [] : [
            new AnalyzerAction.MemberReference([.. runtime.DisposeMethods], (operation, analysis)
                => CallGraph.Instance(operation) is { } receiver ? Releases(operation, [receiver], isWrapped: false, analysis) : []),
            new AnalyzerAction.MemberReference(
                [.. package.Acquisitions.Concat(host.Members("O:LanguageExt.Prelude.useMaybe")).Where(static acquisition => acquisition is IMethodSymbol { Parameters.Length: 1 })],
                (operation, analysis) => operation is IInvocationOperation call ? Releases(call, call.Arguments.Select(static argument => argument.Value), isWrapped: true, analysis) : []),
            new AnalyzerAction.Operation([OperationKind.Using, OperationKind.UsingDeclaration], (operation, analysis)
                => Releases(operation, DeclaredOperations.UsingResources(operation).Select(static item => item.Resource), isWrapped: false, analysis)),
        ];

        IEnumerable<ISymbol> Expand(ISymbol symbol)
            => symbol is INamedTypeSymbol container
                ? from member in container.GetMembers()
                  where member is IMethodSymbol { MethodKind: MethodKind.Ordinary } or IPropertySymbol
                  let type = MemberType(member)
                  where runtime.IsDisposable(type) || (type is ITypeParameterSymbol parameter && parameter.ConstraintTypes.Any(runtime.IsDisposable))
                  select member
                : [symbol];

        static ITypeSymbol? OperationType(IOperation operation)
            => operation is IPatternOperation pattern ? TypePatterns.MatchedType(pattern) : operation.Type;

        static bool MayOverlap(ITypeSymbol? candidate, INamedTypeSymbol owner)
            => owner.TypeKind is not TypeKind.Class || candidate switch {
                INamedTypeSymbol { TypeKind: TypeKind.Class or TypeKind.Struct } concrete => InheritsFrom(concrete, owner) || InheritsFrom(owner, concrete),
                ITypeParameterSymbol parameter => parameter.ConstraintTypes.All(constraint => MayOverlap(constraint, owner)),
                _ => true,
            };

        IEnumerable<IOperation> Sources(IOperation origin, bool wrapped, DataFlow flow, CancellationToken cancellation)
            => origin switch {
                IInvocationOperation { Arguments: [{ Value: var input }] } call when wrapped
                    && (IsOneOf(call.TargetMethod, package.Pures) || IsOneOf(call.TargetMethod, package.Lifts)) => [input],
                IInvocationOperation { TargetMethod: var method } call when IsNonVirtual(method)
                    && host.ReturnedValue(method, cancellation) is IParameterReferenceOperation { Parameter: { RefKind: RefKind.None } parameter }
                    && SymbolEqualityComparer.Default.Equals(method.OriginalDefinition.ReturnType, parameter.Type) && IsSame(parameter.ContainingSymbol, method) && Argument(call, parameter.Ordinal) is { } passed => [passed],
                IAwaitOperation { Operation: var awaited } => flow.ReachingDefinitions(awaited, tasks.ConfiguredTask)
                    .Select(task => task is IInvocationOperation { Arguments: [{ Value: var result }] } completedTask && IsOneOf(completedTask.TargetMethod, completed)
                        ? result : task),
                IAnonymousFunctionOperation { Body: var body } when wrapped => body.Descendants(InSameFunction)
                    .OfType<IReturnOperation>().Select(static exit => exit.ReturnedValue).OfType<IOperation>(),
                _ => [],
            };

        IEnumerable<IOperation> Origins(IOperation resource, bool isWrapped, DataFlow flow, CancellationToken cancellation, INamedTypeSymbol? owner = null) {
            IEnumerable<IOperation> Definitions(IOperation source, bool wrapped)
                => owner is null || wrapped
                    ? flow.ReachingDefinitions(source)
                    : flow.ReachingDefinitions(source, stop: value => !MayOverlap(OperationType(value), owner))
                        .Where(value => MayOverlap(OperationType(value), owner));

            IEnumerable<(IOperation Value, bool Wrapped, bool Terminal)> Next((IOperation Value, bool Wrapped, bool Terminal) row) {
                bool wrapped = row.Wrapped && row.Value is IInvocationOperation call && !IsOneOf(call.TargetMethod, package.Pures);
                return row.Terminal ? [] : Sources(row.Value, row.Wrapped, flow, cancellation)
                    .SelectMany(source => owner is null || wrapped ? Definitions(source, wrapped).DefaultIfEmpty(source) : Definitions(source, wrapped))
                    .Select(value => (value, wrapped, false))
                    .DefaultIfEmpty((row.Value, row.Wrapped, true));
            }

            return TraverseBreadthFirst(Definitions(resource, isWrapped).Select(value => (Value: value, Wrapped: isWrapped, Terminal: false)), Next)
                .Where(static row => row.Terminal).Select(static row => row.Value);
        }

        IEnumerable<ISymbol> SharedOwners(IOperation resource, bool isWrapped, ImmutableArray<IOperation> origins, DataFlow flow, CancellationToken cancellation)
            => origins.Select(TargetSymbol).OfType<ISymbol>().Where(member => IsOneOf(member, shared))
                .Concat(
                    from target in (
                        from reached in origins
                        let symbol = TargetSymbol(reached)
                        from entry in conditional
                        where IsSame(entry.Member, symbol)
                        select entry.Owner).Distinct<INamedTypeSymbol>(SymbolEqualityComparer.Default)
                    from member in Origins(resource, isWrapped, flow, cancellation, target).Where(origins.Contains).Select(TargetSymbol).OfType<ISymbol>()
                    where MayOverlap(MemberType(member), target)
                        && conditional.Any(entry => IsSame(entry.Member, member) && IsSame(entry.Owner, target))
                    select member);

        IEnumerable<Diagnostic> Releases(IOperation release, IEnumerable<IOperation> resources, bool isWrapped, OperationAnalysisContext analysis)
            => release.SemanticModel is not { } model || IsQuoted(release, host) ? [] :
               from resource in resources
               let flow = host.Flow(analysis, resource)
               let origins = Origins(resource, isWrapped, flow, analysis.CancellationToken).ToImmutableArray()
               from owner in SharedOwners(resource, isWrapped, origins, flow, analysis.CancellationToken).Take(1)
               let edits = release switch {
                   _ when !origins.All(origin => IsOneOf(TargetSymbol(origin), shared)) => ImmutableArray<Edit>.Empty,
                   IUsingDeclarationOperation { Syntax: LocalDeclarationStatementSyntax { AwaitKeyword.RawKind: 0, Declaration: { Variables.Count: 1 } declaration } statement }
                       when statement.UsingKeyword.TrailingTrivia.All(static trivia => trivia.IsKind(SyntaxKind.WhitespaceTrivia))
                       => [Edits.Replace(statement, $"{declaration}{statement.SemicolonToken}")],
                   IInvocationOperation when SkipConversions(resource) is ILocalReferenceOperation or IParameterReferenceOperation
                       && resource is not IConversionOperation { IsImplicit: false }
                       && ExplicitParent(release) is IExpressionStatementOperation { Parent: IBlockOperation, Syntax: ExpressionStatementSyntax statement }
                       => [Edits.Remove(statement, analysis.CancellationToken)],
                   _ => [],
               }
               select Descriptors.SharedInstanceRelease.With(resource.Syntax.GetLocation(), model, edits, analysis.CancellationToken, resource.Syntax, DisplayName(owner));
    }
}
