using System.Collections.Immutable;
using System.Data.Common;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Xml;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.LanguageExt;

namespace Taraz.CSharp;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class Ownership(CompilationStart host, RuntimeSymbols runtime) {
    private readonly LanguageExtSymbols _package = host.Table(static start => new LanguageExtSymbols(start));
    private readonly ImmutableArray<ISymbol> _newResources = host.Members(MemberRole.NewResource);
    private readonly ImmutableArray<ISymbol> _ownedOutputs = host.Members(MemberRole.OwnedOutput);
    private readonly ImmutableArray<ISymbol> _conditionalOwners = host.Members(MemberRole.ConditionalOwner);
    private readonly ImmutableArray<ISymbol> _nativeWrappers = host.Members("O:ObjCRuntime.Runtime.GetINativeObject");
    private readonly ImmutableArray<IMethodSymbol> _fileOpeners = [
        .. (host.Type("T:System.IO.File")?.GetMembers() ?? []).OfType<IMethodSymbol>()
            .Where(method => method.IsStatic && runtime.IsDisposable(method.ReturnType)),
    ];
    private readonly ImmutableArray<ISymbol> _closeMethods = host.Members([
        .. new[] {
            typeof(Stream), typeof(TextReader), typeof(TextWriter), typeof(BinaryReader), typeof(BinaryWriter), typeof(WaitHandle), typeof(SafeHandle),
            typeof(Socket), typeof(TcpClient), typeof(DbConnection), typeof(DbDataReader), typeof(XmlReader), typeof(XmlWriter),
        }.Select(static type => $"O:{type.FullName}.{nameof(Stream.Close)}"),
        "O:System.Diagnostics.Process.Close",
    ]);
    private readonly ImmutableArray<ISymbol> _ignores = host.Members("O:LanguageExt.Prelude.ignore");
    private readonly ImmutableArray<ISymbol> _optionalDisposals = [
        .. host.Members(MemberRole.OptionalDisposal),
        .. host.Members(
            $"T:{typeof(MemoryStream).FullName}", $"T:{typeof(StringReader).FullName}", $"T:{typeof(StringWriter).FullName}", "T:System.Windows.Forms.Form"),
    ];
    private readonly ImmutableArray<ISymbol> _tasks = host.Members(
        $"T:{typeof(Task).FullName}", $"T:{typeof(Task<>).FullName}", "T:System.Threading.Tasks.ValueTask", "T:System.Threading.Tasks.ValueTask`1");
    private readonly ImmutableArray<ISymbol> _wrappers = host.Members(
        "T:LanguageExt.Option`1", "T:LanguageExt.Fin`1", "T:LanguageExt.Either`2", "T:LanguageExt.Validation`2");

    internal Ownership(CompilationStart host) : this(host, host.Table(static start => new RuntimeSymbols(start))) { }

    internal bool TracksArguments => !_ownedOutputs.IsEmpty || !_conditionalOwners.IsEmpty;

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
            IObjectCreationOperation { Type: var type } => runtime.IsDisposable(type),
            IInvocationOperation { TargetMethod: var method } => IsOneOf(method, _fileOpeners),
            _ => false,
        };

    internal bool HasOptionalDisposal(ITypeSymbol? type) => BaseTypesAndSelf(type).Any(ancestor => IsOneOf(ancestor, _optionalDisposals));

    internal bool IsNewInstance(IOperation value, CancellationToken token)
        => TraverseBreadthFirst([value], result => result is IInvocationOperation { TargetMethod: var factory } && IsNonVirtual(factory) && runtime.IsDisposable(factory.ReturnType)
                && Block(Body(factory, token)) is { } block && SingleOperation(block) is { } returned ? [returned] : [])
            .Any(result => IsCreation(result) || IsNewResource(result));

    internal IOperation? Body(IMethodSymbol method, CancellationToken token)
        => SymbolEqualityComparer.Default.Equals(method.ContainingAssembly, host.Compilation.Assembly) && method.OriginalDefinition.DeclaringSyntaxReferences is [var declaration]
            ? host.Operation(declaration.GetSyntax(token), token) : null;

    internal static IBlockOperation? Block(IOperation? body)
        => body switch {
            IMethodBodyBaseOperation { BlockBody: var block, ExpressionBody: var expression } => block ?? expression,
            ILocalFunctionOperation { Body: var block } => block,
            _ => body as IBlockOperation,
        };

    // --- [RELEASE]

    internal bool IsRelease(IMethodSymbol method) => runtime.IsDispose(method) || OverridesOrImplements(method, contract => IsOneOf(contract, _closeMethods));

    internal bool IsUnreleased(IOperation value, CancellationToken token)
        => TraverseBreadthFirst<IOperation?>([value], use => (use is null ? null : ExplicitParent(use)) switch {
            _ when use is null => [],
            IInvocationOperation call when IsWrapper(use.Type) => CallbackUses(call, token),
            IInvocationOperation call when IsPlainResult(call.Type) && !IsRelease(call.TargetMethod) => [],
            IMemberReferenceOperation read when IsWriteOnly(read) || IsPlainResult(read.Type) => [],
            IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, OperatorMethod: null } or INameOfOperation => [],
            IExpressionStatementOperation when use is IAssignmentOperation || IsNewResource(use) => [],
            IConditionalAccessOperation access when SkipConversions(access.Operation) == use
                => access.WhenNotNull.DescendantsAndSelf().OfType<IConditionalAccessInstanceOperation>().Take(1),
            (IConditionalAccessOperation or ICoalesceOperation or IConditionalOperation) and var choice => [choice],
            ISwitchExpressionArmOperation { Parent: ISwitchExpressionOperation choice } => [choice],
            IConversionOperation cast when IsWrapper(cast.Type) || runtime.IsDisposable(cast.Type) => [cast],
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
        && IsOneOf(method, _ownedOutputs) && runtime.IsDisposable(type) && (output.Value is IDeclarationExpressionOperation { Expression: var declaration } ? declaration : output.Value) switch {
            IDiscardOperation => true,
            ILocalReferenceOperation { Local: var local } => Transfers(call, local, output.Value, analysis.CancellationToken) is var transfers
                && transfers.All(read => ContainingBody(read) == ContainingBody(call))
                && host.Flow(output, analysis.GetControlFlowGraph(), analysis.CancellationToken)
                    .Exits(call, transfers.Contains, rejected: (condition, outcome) => IsSame(NonNullSymbol(condition, !outcome), local)),
            _ => false,
        };

    internal IOperation? RejectedResource(IArgumentOperation argument, OperationAnalysisContext analysis)
        => argument is { Value: var value, Parent: IInvocationOperation { TargetMethod: var method } call } && IsOneOf(method, _conditionalOwners)
        && host.Flow(argument, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
        && flow.ReachingDefinitions(value) is [var resource] && IsNewInstance(resource, analysis.CancellationToken)
        && (resource is not IObjectCreationOperation || IsInside<IAnonymousFunctionOperation>(resource))
        && SkipConversions(value) is var source && (source is not ILocalReferenceOperation { Local: { IsUsing: var isUsing } local }
            ? source == resource
            : !isUsing && Transfers(call, local, source, analysis.CancellationToken) is var transfers
                && transfers.All(read => ContainingBody(read) == ContainingBody(call)) && flow.Before(call, transfers.Contains).Nearest.IsEmpty
                && flow.Exits(call, transfers.Contains, rejected: (condition, outcome) => outcome && condition == call)) ? resource : null;

    private ImmutableArray<IOperation> Transfers(IInvocationOperation call, ISymbol local, IOperation argument, CancellationToken token)
        => [.. References(call, local).Where(read => read != argument && !IsWrite(read) && !IsUnreleased(read, token))];

    internal static ISymbol? NonNullSymbol(IOperation condition, bool outcome)
        => SkipConversions(condition) switch {
            IIsPatternOperation { Value: var value, Pattern: var pattern } when outcome && !MatchesNull(pattern) => ReferencedSymbol(value),
            IIsPatternOperation { Value: var value, Pattern: IConstantPatternOperation { Value: var constant } } when !outcome && IsNull(constant) => ReferencedSymbol(value),
            IBinaryOperation { OperatorKind: var kind and (BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals), LeftOperand: var left, RightOperand: var right }
                when outcome == (kind is BinaryOperatorKind.NotEquals) && (IsNull(left) || IsNull(right)) => ReferencedSymbol(IsNull(right) ? left : right),
            _ => null,
        };

    private static bool MatchesNull(IPatternOperation pattern)
        => pattern switch {
            IConstantPatternOperation { Value: var constant } => IsNull(constant),
            INegatedPatternOperation { Pattern: var inner } => !MatchesNull(inner),
            IDeclarationPatternOperation { MatchesNull: var matches } => matches,
            ITypePatternOperation or IRecursivePatternOperation => false,
            _ => true,
        };

    private static bool IsNull(IOperation value) => IsNullConstant(SkipConversions(value));

    // --- [USES]

    private IEnumerable<IOperation?> PatternUses(IOperation value, IOperation match)
        => from pattern in (SwitchArms(match)?.Arms.Select(static arm => arm.Test) ?? [(match as IIsPatternOperation)?.Pattern]).OfType<IPatternOperation>()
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
        => parameter is { RefKind: RefKind.None, ContainingSymbol: IMethodSymbol method } && IsNonVirtual(method) && Body(method, token) is { } body
            ? VariableUses(body, parameter)
            : [null];

    private IEnumerable<IOperation?> CallbackUses(IInvocationOperation call, CancellationToken token)
        => call.Arguments.Where(static argument => argument.Parameter?.Type.TypeKind is TypeKind.Delegate).SelectMany(argument => SkipConversions(argument.Value) switch {
            IDelegateCreationOperation { Target: (IAnonymousFunctionOperation or IMethodReferenceOperation) and var target }
                => ((target as IAnonymousFunctionOperation)?.Symbol ?? (target as IMethodReferenceOperation)?.Method)!.Parameters
                    .Where(parameter => ContainsDisposable(parameter.Type)).SelectMany(parameter => ParameterUses(parameter.OriginalDefinition, token)),
            _ => [null],
        }).Concat(IsWrapper(call.Type) || runtime.IsDisposable(call.Type) ? [call] : ContainsDisposable(call.Type) ? [null] : []);

    // --- [TYPES]

    private bool IsWrapper(ITypeSymbol? type) => IsOneOf(type, _wrappers) && ContainsDisposable(type);

    internal bool ContainsDisposable(ITypeSymbol? type)
        => type switch {
            null => false,
            ITypeParameterSymbol or IDynamicTypeSymbol or { SpecialType: SpecialType.System_Object } => true,
            IArrayTypeSymbol array => ContainsDisposable(array.ElementType),
            INamedTypeSymbol named => runtime.IsDisposable(named) || named.TypeArguments.Any(ContainsDisposable),
            _ => false,
        };

    private bool IsPlainResult(ITypeSymbol? type) => IsPlainValue(type) || (type is INamedTypeSymbol task && IsOneOf(task, _tasks) && task.TypeArguments.All(IsPlainValue));

    private static bool IsPlainValue(ITypeSymbol? type)
        => type is { SpecialType: SpecialType.System_Void or SpecialType.System_String } or { IsUnmanagedType: true } or { IsValueType: true, SpecialType: not SpecialType.None };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class RetriedEffectRule() : CompilationStartAnalyzer(Descriptors.RetriedEffect) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        Effects effects = host.Table(static start => new Effects(start));
        return [
            new AnalyzerAction.Operation([OperationKind.Invocation, OperationKind.ObjectCreation], effects.EagerCreations),
            new AnalyzerAction.CompilationEnd(() => new Retries(host, effects)),
        ];
    }

    // --- [MODELS]

    private closed record RetryFact {
        internal sealed record Call(CallGraph.Edge Edge) : RetryFact;

        internal sealed record Callback(Location Site, string Method, ImmutableArray<IMethodSymbol> Targets) : RetryFact;

        internal sealed record Effect(ISymbol Caller, Location Site, ImmutableArray<ISymbol> Variables, bool IsLocalByAny) : RetryFact {
            internal bool Leaves(ISymbol body, ISymbol root)
                => !(IsLocalByAny ? Variables.Any(variable => IsLocalTo(variable, body, root)) : Variables.All(variable => IsLocalTo(variable, body, root)));

            private static bool IsLocalTo(ISymbol variable, ISymbol body, ISymbol root)
                => variable is ILocalSymbol { RefKind: RefKind.None } or IParameterSymbol
                && variable.ContainingSymbol is { } owner
                && (IsSame(owner, body) || IsSame(owner, root)
                    || (owner is IMethodSymbol && ContainingSymbols(body).Any(scope => IsSame(scope, owner))
                        && !ContainingSymbols(root).Skip(1).Any(scope => IsSame(scope, owner))));
        }
    }

    // --- [TABLES]

    private sealed class Effects(CompilationStart host) {
        private readonly RuntimeSymbols _runtime = host.Table(static start => new RuntimeSymbols(start));
        private readonly INamedTypeSymbol? _unit = host.Table(static start => new LanguageExtSymbols(start)).Unit;
        private readonly INamedTypeSymbol? _exception = host.Type(typeof(Exception));
        private readonly INamedTypeSymbol? _doesNotReturn = host.Type("T:System.Diagnostics.CodeAnalysis.DoesNotReturnAttribute");
        private readonly INamedTypeSymbol? _doesNotReturnIf = host.Type("T:System.Diagnostics.CodeAnalysis.DoesNotReturnIfAttribute");
        private readonly ImmutableArray<ISymbol> _checks = host.Members(
            $"O:{typeof(GC).FullName}.{nameof(GC.KeepAlive)}", "O:System.Threading.CancellationToken.ThrowIfCancellationRequested");
        private readonly ImmutableArray<ISymbol> _weakCaches = host.Members(
            "O:System.Runtime.CompilerServices.ConditionalWeakTable`2.GetValue",
            "O:System.Runtime.CompilerServices.ConditionalWeakTable`2.GetOrCreateValue",
            "O:System.Runtime.CompilerServices.ConditionalWeakTable`2.GetOrAdd",
            "O:System.Runtime.CompilerServices.ConditionalWeakTable`2.TryAdd");

        internal Mutations Mutations { get; } = host.Table(static start => new Mutations(start));

        internal IEnumerable<Diagnostic> EagerCreations(IOperation operation, OperationAnalysisContext _)
            => from argument in Mutations.RetriedArguments(operation)
               where argument.Parameter?.Type.TypeKind is not TypeKind.Delegate
                   && argument is { Parent: IInvocationOperation { TargetMethod: var method } }
                   && (method.ReturnType.SpecialType is SpecialType.System_Boolean || SymbolEqualityComparer.Default.Equals(method.ReturnType, argument.Parameter?.Type)
                       || Mutations.TakesDelegate(method))
               from creation in TraverseBreadthFirst(
                   [argument.Value], static value => value.ChildOperations.Where(static child => child is not (IAnonymousFunctionOperation or ILocalFunctionOperation)))
                   .Where(IsCreation).OrderBy(static value => value.Syntax.SpanStart).Take(1)
               select Diagnostic.Create(Descriptors.RetriedEffect, argument.Syntax.GetLocation(), DisplayName(TargetSymbol(operation)!), creation.Syntax);

        internal RetryFact.Effect? EffectOf(IOperation operation, OperationAnalysisContext analysis)
            => operation switch {
                _ when ((operation as IExpressionStatementOperation)?.Operation ?? operation) is var step
                    && (step is ICoalesceAssignmentOperation
                        || (step is ISimpleAssignmentOperation { Target: IFieldReferenceOperation { Field: var cached } }
                            && ExplicitParent(step) is IConditionalOperation { Condition: var condition }
                            && (SkipConversions(condition) is IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, Operand: var operand }
                                ? SkipConversions(operand) : SkipConversions(condition))
                                is IPropertyReferenceOperation { Property.Name: nameof(ImmutableArray<>.IsDefault), Instance: IFieldReferenceOperation { Field: var tested } }
                            && IsSame(tested, cached))
                        || (step is IInvocationOperation { TargetMethod: var insertion } && (Mutations.IsInsertion(insertion) || IsOneOf(insertion, _weakCaches)))) => null,
                _ when IsCreation(operation) && ExplicitParent(operation) is not (IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol.IsUsing: true } }
                    or IUsingOperation) => SharedEffect(operation, analysis),
                IInvocationOperation { TargetMethod: { ReturnsByRef: false, ReturnsByRefReadonly: false } } call
                    when call.Arguments.Where(static argument => argument.Parameter?.RefKind is RefKind.Ref or RefKind.Out).ToImmutableArray() is { IsEmpty: false } outputs
                    => AssignmentEffect(operation, outputs.Select(static argument => argument.Value), analysis),
                IExpressionStatementOperation { Operation: IInvocationOperation { TargetMethod: var method } }
                    when IsOneOf(method, _checks) || FindAttribute(method, _doesNotReturn) is not null
                        || method.Parameters.Any(parameter => FindAttribute(parameter, _doesNotReturnIf) is not null) || InheritsFrom(method.ContainingType, _exception)
                        || (!method.IsExtensionMethod && !method.IsStatic && IsFollowed(method))
                    => null,
                IExpressionStatementOperation { Operation: IInvocationOperation { TargetMethod: var mutator } call }
                    when Mutations.IsMutator(mutator) && IsCreatedPerInstance(mutator.IsExtensionMethod ? Receiver(call) : call.Instance, analysis.CancellationToken) => null,
                IExpressionStatementOperation { Operation: IInvocationOperation call } when (call.TargetMethod.IsExtensionMethod ? Receiver(call) : call.Instance) is { } receiver
                    => LocalVariables(receiver, analysis) is { IsEmpty: false } variables
                        ? new(CallGraph.Caller(operation, analysis), operation.Syntax.GetLocation(), variables, IsLocalByAny: false)
                        : SharedEffect(operation, analysis),
                IExpressionStatementOperation { Operation: IInvocationOperation { TargetMethod: { IsStatic: true } method } } when IsFollowed(method) => null,
                IExpressionStatementOperation { Operation: IInvocationOperation call } => new(
                    CallGraph.Caller(operation, analysis), operation.Syntax.GetLocation(), [
                        .. call.Arguments.Where(static argument => argument.Parameter is { RefKind: RefKind.Ref or RefKind.Out } or { Type.TypeKind: TypeKind.Array })
                            .SelectMany(argument => LocalVariables(argument.Value, analysis).Take(1)),
                    ], IsLocalByAny: true),
                IExpressionStatementOperation { Operation: IAssignmentOperation { Target: var target } } => AssignmentEffect(operation, [target], analysis),
                IExpressionStatementOperation { Operation: IIncrementOrDecrementOperation { Target: var target } } => AssignmentEffect(operation, [target], analysis),
                IAssignmentOperation {
                    Parent: not (IExpressionStatementOperation or IObjectOrCollectionInitializerOperation or IAnonymousObjectCreationOperation), Target: var target,
                } => AssignmentEffect(operation, [target], analysis),
                IVariableDeclaratorOperation { Initializer.Value: var value, Symbol: var variable }
                    when SkipConversions(value) is IInvocationOperation or IAwaitOperation && (variable.Name is "_" || IsSame(variable.Type, _unit)) => SharedEffect(operation, analysis),
                _ => null,
            };

        private static bool IsFollowed(IMethodSymbol method)
            => IsInSource(method) && IsNonVirtual(method) && !method.IsExtern && method is not { IsPartialDefinition: true, PartialImplementationPart: null };

        private static RetryFact.Effect SharedEffect(IOperation operation, OperationAnalysisContext analysis)
            => new(CallGraph.Caller(operation, analysis), operation.Syntax.GetLocation(), [], IsLocalByAny: true);

        private RetryFact.Effect AssignmentEffect(IOperation operation, IEnumerable<IOperation> targets, OperationAnalysisContext analysis)
            => targets.SelectMany(target => AssignedSymbols(target, analysis.CancellationToken)).ToImmutableArray() is var symbols && symbols.Any(static symbol => symbol is null)
                ? SharedEffect(operation, analysis)
                : new(CallGraph.Caller(operation, analysis), operation.Syntax.GetLocation(), [.. symbols.OfType<ISymbol>()], IsLocalByAny: false);

        private IEnumerable<ISymbol?> AssignedSymbols(IOperation target, CancellationToken token)
            => SkipConversions(target) switch {
                IDeclarationExpressionOperation { Expression: var declaration } => AssignedSymbols(declaration, token),
                ITupleOperation { Elements: var elements } => elements.SelectMany(element => AssignedSymbols(element, token)),
                IDiscardOperation or IInterpolatedStringHandlerCreationOperation => [],
                IMemberReferenceOperation { Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } } member
                    when ContainingBody(member) is IConstructorBodyOperation
                        or IMethodBodyOperation { Syntax: AccessorDeclarationSyntax { RawKind: (int)SyntaxKind.InitAccessorDeclaration } } => [],
                IPropertyReferenceOperation { Property.IsIndexer: true, Instance: var collection } when IsCreatedPerInstance(collection, token) => [],
                IArrayElementReferenceOperation { ArrayReference: var array } when IsCreatedPerInstance(array, token) => [],
                var value => [Variable(value)],
            };

        private bool IsCreatedPerInstance(IOperation? collection, CancellationToken token)
            => collection is not null && SkipConversions(collection) is IFieldReferenceOperation {
                Field: { DeclaringSyntaxReferences: [var declaration] } field, Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance },
            } reference
            && ContainingBody(reference) is IConstructorBodyOperation body
            && declaration.GetSyntax(token) is VariableDeclaratorSyntax { Initializer.Value: var initializer } && host.Operation(initializer, token) is { } created
            && SkipConversions(created) is IObjectCreationOperation or ICollectionExpressionOperation or IArrayCreationOperation
            && !body.Descendants().Any(write => write is IFieldReferenceOperation { Field: var written } && IsSame(written, field) && IsWrite(write));

        private ImmutableArray<ISymbol> LocalVariables(IOperation value, OperationAnalysisContext analysis)
            => SkipConversions(value) switch {
                IDeclarationExpressionOperation { Expression: var declaration } => Variable(declaration) is { } variable ? [variable] : [],
                var source when Variable(source) is { } variable
                    && (source is ILocalReferenceOperation
                        ? host.Flow(source, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(source)
                        : []) is var origins
                    && !origins.Any(static origin => origin is IFieldReferenceOperation or IPropertyReferenceOperation) => [variable, .. origins.Select(Variable).OfType<ISymbol>()],
                _ => [],
            };

        private bool IsCreation(IOperation operation)
            => operation switch {
                IObjectCreationOperation { Type: var type } => _runtime.IsDisposable(type),
                IInvocationOperation { TargetMethod: var method } => _runtime.IsDisposable(method.ReturnType)
                    || (_runtime.IsImported(method) && method.ReturnType.SpecialType is SpecialType.System_IntPtr),
                _ => false,
            };
    }

    // --- [SERVICES]

    private sealed class Retries(CompilationStart host, Effects effects) : ScopeAnalyzer<RetryFact, CompilationAnalysisContext> {
        private static readonly ImmutableArray<OperationKind> s_kinds = [
            .. CallGraph.s_kinds, OperationKind.ExpressionStatement, OperationKind.SimpleAssignment, OperationKind.CoalesceAssignment, OperationKind.DeconstructionAssignment,
            OperationKind.VariableDeclarator,
        ];

        internal override ImmutableArray<OperationKind> Kinds => s_kinds;

        protected override IEnumerable<RetryFact> Facts(IOperation operation, OperationAnalysisContext analysis)
            => [
                .. CallGraph.Edges(host, operation, analysis).Select(static edge => new RetryFact.Call(edge)),
                .. new[] { effects.EffectOf(operation, analysis) }.OfType<RetryFact>(),
                .. effects.Mutations.RetriedArguments(operation).Where(static argument => argument.Parameter?.Type.TypeKind is TypeKind.Delegate)
                    .Select(argument => new RetryFact.Callback(
                        argument.Syntax.GetLocation(), DisplayName(TargetSymbol(operation)!), [.. CallGraph.Targets(host, argument.Value, analysis)])),
            ];

        protected override IEnumerable<Diagnostic> Find(ImmutableArray<RetryFact> facts, CompilationAnalysisContext end) {
            Repetitions repetitions = new(
                new CallGraph(host, facts.OfType<RetryFact.Call>().Select(static fact => fact.Edge)),
                facts.OfType<RetryFact.Effect>().ToLookup(static effect => effect.Caller, SymbolEqualityComparer.Default), effects.Mutations);
            return from callback in facts.OfType<RetryFact.Callback>()
                   from site in callback.Targets.Select(CallGraph.Node).SelectMany(repetitions.Sites).Take(1)
                   select Diagnostic.Create(
                       Descriptors.RetriedEffect, callback.Site, callback.Method, site.SourceTree!.GetText(end.CancellationToken).ToString(site.SourceSpan));
        }
    }

    private sealed class Repetitions(CallGraph graph, ILookup<ISymbol, RetryFact.Effect> effects, Mutations mutations) {
        internal IEnumerable<Location> Sites(ISymbol root)
            => EffectSites(root).Concat(graph.Reached([root], HasOnlyRepeatingImplementations, mutations.IsLazyConstructor).Select(static row => row.Site));

        private IEnumerable<Location> EffectSites(ISymbol root)
            => effects[root].Where(effect => effect.Leaves(root, root)).Select(static effect => effect.Site).OrderBy(static site => site.SourceSpan.Start)
                .Concat(graph.Reached([root], IsInSource, mutations.IsLazyConstructor)
                    .Where(row => row.Bodies.Any(body => effects[body].Any(effect => effect.Leaves(body, root)))).Select(static row => row.Site));

        private bool HasOnlyRepeatingImplementations(ISymbol member)
            => member is IMethodSymbol { IsAbstract: true } && IsInSource(member) && graph.Implementations([member]).ToImmutableArray() is { IsEmpty: false } implementations
                && implementations.All(row => EffectSites(CallGraph.Node(row.Method)).Any());
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TeardownConstructionRule() : CompilationStartAnalyzer(Descriptors.TeardownConstruction) {
    private const string TestFirst = "test `IsValueCreated` first";

    private const string KeepInField = "keep the value in a field the release can test";

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [new AnalyzerAction.Operation([OperationKind.PropertyReference], host.Table(static start => new LazyProperties(start)).ReleaseConstructions)];

    // --- [TABLES]

    private sealed class LazyProperties(CompilationStart host) {
        private readonly RuntimeSymbols _runtime = host.Table(static start => new RuntimeSymbols(start));
        private readonly LanguageExtSymbols _package = host.Table(static start => new LanguageExtSymbols(start));
        private readonly Ownership _ownership = host.Table(static start => new Ownership(start));
        private readonly ImmutableArray<ISymbol> _cleanups = host.Members(MemberRole.Cleanup);
        private readonly ImmutableArray<ISymbol> _values = host.Members(
            $"P:{typeof(Lazy<>).FullName}.{nameof(Lazy<>.Value)}", $"P:{typeof(ThreadLocal<>).FullName}.{nameof(ThreadLocal<>.Value)}");
        private readonly ImmutableArray<ISymbol> _valueTests = host.Members(
            $"P:{typeof(Lazy<>).FullName}.{nameof(Lazy<>.IsValueCreated)}", $"P:{typeof(ThreadLocal<>).FullName}.{nameof(ThreadLocal<>.IsValueCreated)}");
        private readonly ImmutableArray<ISymbol> _initializers = host.Members($"O:{typeof(LazyInitializer).FullName}.{nameof(LazyInitializer.EnsureInitialized)}");

        internal IEnumerable<Diagnostic> ReleaseConstructions(IOperation operation, OperationAnalysisContext analysis) {
            if (operation is not IPropertyReferenceOperation { Property: var property } read || IsWrite(read)
                || ReleaseName(read, analysis.ContainingSymbol) is not { } release)
                return [];

            bool isLazyValue = IsOneOf(property, _values);
            ImmutableArray<IFieldSymbol> fields = isLazyValue ? [] : [.. BackingFields(property, analysis.CancellationToken)];
            if (!isLazyValue && fields.IsEmpty) return [];

            DataFlow flow = host.Flow(read, analysis.GetControlFlowGraph(), analysis.CancellationToken);
            return from remedy in new[] { TestFirst }.Where(_ => isLazyValue && !flow.Guarded(read, (condition, outcome) => outcome && TestsValue(condition, read)))
                       .Concat(
                           from field in fields
                           where !flow.Guarded(read, (condition, outcome) => IsSame(Ownership.NonNullSymbol(condition, outcome), field))
                           select field.IsImplicitlyDeclared ? KeepInField : $"release `{field.Name}` where it is set")
                   select Diagnostic.Create(Descriptors.TeardownConstruction, read.Syntax.GetLocation(), read.Syntax, release, remedy);
        }

        private bool TestsValue(IOperation condition, IPropertyReferenceOperation read)
            => SkipConversions(condition) is IPropertyReferenceOperation { Instance: { } owner, Property: var property } && IsOneOf(property, _valueTests)
            && read.Instance is { } instance && IsSame(ReferencedSymbol(owner), ReferencedSymbol(instance));

        private string? ReleaseName(IOperation read, ISymbol container)
            => container is IMethodSymbol { MethodKind: MethodKind.Destructor }
                or IMethodSymbol { Name: nameof(IDisposable.Dispose), Parameters: [{ Type.SpecialType: SpecialType.System_Boolean }] }
                || (container is IMethodSymbol method && _runtime.IsDispose(method))
                ? DisplayName(container)
                : Iterate(read.Parent, static ancestor => ancestor.Parent).OfType<IArgumentOperation>()
                    .Where(static argument => argument.Parameter?.Type.TypeKind is TypeKind.Delegate)
                    .Select(argument => argument.Parent is IInvocationOperation call
                        && ((argument.Parameter?.Ordinal is 1 && IsOneOf(call.TargetMethod, _package.Acquisitions))
                            || (IsOneOf(call.TargetMethod, _cleanups) && call.Arguments is [.., var last] && last == argument))
                        ? DisplayName(call.TargetMethod) : null)
                    .FirstOrDefault(static name => name is not null);

        private IEnumerable<IFieldSymbol> BackingFields(IPropertySymbol property, CancellationToken token)
            => property.GetMethod is { } getter && Ownership.Block(_ownership.Body(getter, token)) is { } block
                ? (block.Operations switch {
                    [IConditionalOperation { Condition: var condition, WhenTrue: var whenTrue, WhenFalse: null }, .. var rest] when !rest.IsEmpty
                        => AssignmentTargets(whenTrue, Ownership.NonNullSymbol(condition, outcome: false))
                            .Concat(AlwaysExits(whenTrue) ? rest.SelectMany(step => AssignmentTargets(step, Ownership.NonNullSymbol(condition, outcome: true))) : []),
                    _ => SingleOperation(block) switch {
                        ICoalesceAssignmentOperation { Target: var target } => [target],
                        ICoalesceOperation { Value: var stored, WhenNull: var creation } => AssignmentTargets(creation, ReferencedSymbol(stored)),
                        IConditionalOperation { Condition: var condition, WhenTrue: var whenTrue, WhenFalse: var whenFalse }
                            => AssignmentTargets(whenTrue, Ownership.NonNullSymbol(condition, outcome: false))
                                .Concat(AssignmentTargets(whenFalse, Ownership.NonNullSymbol(condition, outcome: true))),
                        IInvocationOperation call when IsOneOf(call.TargetMethod, _initializers) && Argument(call, 0) is { } target => [target],
                        _ => [],
                    },
                }).OfType<IFieldReferenceOperation>().Where(static target => target.Instance is null or IInstanceReferenceOperation).Select(static target => target.Field)
                : [];

        private static IEnumerable<IOperation> AssignmentTargets(IOperation? value, ISymbol? variable)
            => value?.DescendantsAndSelf().OfType<ISimpleAssignmentOperation>().Select(static assignment => assignment.Target)
                .Where(target => IsSame(ReferencedSymbol(target), variable)) ?? [];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DisposablePropertyRule() : CompilationStartAnalyzer(Descriptors.DisposableProperty) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RuntimeSymbols runtime = host.Table(static start => new RuntimeSymbols(start));
        Ownership ownership = host.Table(static start => new Ownership(start));
        return [
            new AnalyzerAction.Operation([OperationKind.Return], (operation, analysis)
                => operation is IReturnOperation { ReturnedValue: { } value }
                    && analysis.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.PropertyGet, AssociatedSymbol: IPropertySymbol property }
                    && (runtime.IsDisposable(property.Type)
                        || property.Type is { IsValueType: false, IsSealed: false, SpecialType: not SpecialType.System_String, TypeKind: not TypeKind.Delegate })
                    && !IsInside<IAnonymousFunctionOperation>(value) && !IsInside<ILocalFunctionOperation>(value)
                    && host.Flow(value, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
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
            .. ownership.TracksArguments
                ? [
                    new AnalyzerAction.Operation([OperationKind.Argument], (operation, analysis) => operation switch {
                        IArgumentOperation { Parameter.Type: var type, Parent: IInvocationOperation { TargetMethod: var method } } output when ownership.IsAbandonedOutput(output, analysis)
                            => [Diagnostic.Create(Descriptors.UnownedTemporary, output.Syntax.GetLocation(), DisplayName(method), type.ToDisplayString(s_displayFormat))],
                        IArgumentOperation argument when ownership.RejectedResource(argument, analysis) is { } resource && TargetSymbol(resource) is { } creator
                            => [Diagnostic.Create(Descriptors.UnownedTemporary, resource.Syntax.GetLocation(), DisplayName(creator), resource.Type?.ToDisplayString(s_displayFormat))],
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
        RuntimeSymbols runtime = host.Table(static start => new RuntimeSymbols(start));
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        ImmutableArray<ISymbol> shared = [
            .. from row in host.Members(MemberRole.SharedInstance)
               from member in row is INamedTypeSymbol owner ? owner.GetMembers().Where(member => runtime.IsDisposable(member switch {
                   IMethodSymbol { MethodKind: MethodKind.Ordinary } method => method.ReturnType,
                   IPropertySymbol property => property.Type,
                   _ => null,
               })) : [row]
               select member,
        ];
        return shared.IsEmpty ? [] : [
            new AnalyzerAction.MemberReference([.. runtime.DisposeMethods], (operation, analysis) => Releases(operation, operation switch {
                IInvocationOperation { Instance: { } receiver } => [receiver],
                IMethodReferenceOperation { Instance: { } receiver } => [receiver],
                _ => [],
            }, isWrapped: false, analysis)),
            new AnalyzerAction.MemberReference(
                [.. package.Acquisitions.Concat(host.Members("O:LanguageExt.Prelude.useMaybe")).Where(static acquisition => acquisition is IMethodSymbol { Parameters.Length: 1 })],
                (operation, analysis) => operation is IInvocationOperation call ? Releases(call, call.Arguments.Select(static argument => argument.Value), isWrapped: true, analysis) : []),
            new AnalyzerAction.Operation([OperationKind.Using, OperationKind.UsingDeclaration], (operation, analysis) => Releases(operation, operation switch {
                IUsingOperation { Resources: IVariableDeclarationGroupOperation group } => InitialValues(group),
                IUsingOperation { Resources: var resource } => [resource],
                IUsingDeclarationOperation { DeclarationGroup: var group } => InitialValues(group),
                _ => [],
            }, isWrapped: false, analysis)),
        ];

        bool IsShared(ISymbol? member) => IsOneOf(member, shared);

        IEnumerable<Diagnostic> Releases(IOperation release, IEnumerable<IOperation> resources, bool isWrapped, OperationAnalysisContext analysis)
            => release.SemanticModel is not { } model ? [] :
               from resource in resources
               let flow = host.Flow(resource, analysis.GetControlFlowGraph(), analysis.CancellationToken)
               let origins = TraverseBreadthFirst(
                       flow.ReachingDefinitions(resource).Select(value => (Value: value, IsWrapped: isWrapped)),
                       row => Sources(row.Value, row.IsWrapped).SelectMany(source => flow.ReachingDefinitions(source)).Select(static value => (Value: value, IsWrapped: true)))
                   .Where(static row => !Sources(row.Value, row.IsWrapped).Any())
                   .Select(static row => TargetSymbol(row.Value)).ToImmutableArray()
               from owner in origins.OfType<ISymbol>().Where(IsShared).Take(1)
               let edits = release switch {
                   _ when !origins.All(IsShared) => ImmutableArray<Edit>.Empty,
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

    private static IEnumerable<IOperation> InitialValues(IVariableDeclarationGroupOperation declarations)
        => from declaration in declarations.Declarations
           from declarator in declaration.Declarators
           let initializer = declarator.Initializer ?? declaration.Initializer
           where initializer is not null
           select initializer.Value;

    private static IEnumerable<IOperation> Sources(IOperation origin, bool isWrapped)
        => origin switch {
            IInvocationOperation { TargetMethod.OriginalDefinition: { ReturnType: var returnType, ContainingType: var containingType } method } call
                => from parameter in method.TypeParameters.Concat(containingType.TypeParameters)
                   where !parameter.HasConstructorConstraint && parameter.ConstraintTypes.All(static type => type.SpecialType is SpecialType.System_IDisposable)
                       && (SymbolEqualityComparer.Default.Equals(returnType, parameter) || (isWrapped && ContainsTypeParameter(returnType, parameter)))
                   let inputs = call.Arguments.Where(argument => argument.Parameter is { OriginalDefinition.Type: var type }
                           && ContainsTypeParameter((type as INamedTypeSymbol)?.DelegateInvokeMethod?.ReturnType ?? type, parameter))
                       .Select(static argument => argument.Value)
                       .Concat(call.Instance is { } receiver && parameter.TypeParameterKind is TypeParameterKind.Type ? [receiver] : []).ToImmutableArray()
                   where inputs.Length is 1
                   select inputs[0],
            IAwaitOperation { Operation: var awaited } => [awaited],
            IAnonymousFunctionOperation { Body: var body } => body.Descendants(static part => part is not (IAnonymousFunctionOperation or ILocalFunctionOperation))
                .OfType<IReturnOperation>().Select(static exit => exit.ReturnedValue).OfType<IOperation>(),
            _ => [],
        };
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class FinalizerDisposeRule() : CompilationStartAnalyzer(Descriptors.FinalizerDispose) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [new AnalyzerAction.Operation([OperationKind.Invocation, OperationKind.MethodReference], host.Table(static start => new Finalizers(start)).Find)];

    // --- [TABLES]

    private sealed class Finalizers(CompilationStart host) {
        private readonly Ownership _ownership = host.Table(static start => new Ownership(start));
        private readonly INamedTypeSymbol? _critical = host.Type("T:System.Runtime.ConstrainedExecution.CriticalFinalizerObject");

        internal IEnumerable<Diagnostic> Find(IOperation operation, OperationAnalysisContext analysis)
            => analysis.ContainingSymbol is IMethodSymbol { Name: nameof(IDisposable.Dispose), Parameters: [{ Type.SpecialType: SpecialType.System_Boolean } disposing] } method
                && (ReleasedReceiver(operation) is not null || Helpers(operation).Any())
                && OverriddenMembersAndSelf(method).Last().ContainingType is { } root && FinalizableTypes(method.ContainingType).Any(type => InheritsFrom(type, root))
                && !Iterate(operation, static ancestor => ancestor.Parent).Any(ancestor => ancestor is IInvocationOperation && ancestor.Descendants().Any(read
                    => IsSame(Variable(read), disposing) && !(ExplicitParent(read) is IArgumentOperation { Parent: IInvocationOperation { TargetMethod: var callee } }
                        && OverriddenMembersAndSelf(method).Any(overridden => IsSame(overridden, callee)))))
                && TargetSymbol(operation) is { } target && host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                && !flow.Guarded(operation, (condition, outcome) => outcome && IsSame(Variable(SkipConversions(condition)), disposing))
                && ReleasedMembers(operation, flow)
                    .Where(member => !flow.Guarded(member, (condition, outcome) => outcome && IsSame(Variable(SkipConversions(condition)), disposing)))
                    .Concat(
                        from body in TraverseBreadthFirst<IMethodSymbol>(
                                Helpers(operation), helper => _ownership.Body(helper, analysis.CancellationToken)?.Descendants().SelectMany(Helpers) ?? [], SymbolEqualityComparer.Default)
                            .Select(helper => _ownership.Body(helper, analysis.CancellationToken)).OfType<IMethodBodyOperation>()
                        let graph = ControlFlowGraph.Create(body, analysis.CancellationToken)
                        from step in body.Descendants()
                        where ReleasedReceiver(step) is not null
                        from member in ReleasedMembers(step, host.Flow(step, graph, analysis.CancellationToken))
                        select member).FirstOrDefault() is { } released
                    ? [Diagnostic.Create(Descriptors.FinalizerDispose, operation.Syntax.GetLocation(), DisplayName(target), released.Member.Name, disposing.Name)]
                    : [];

        private IEnumerable<IMemberReferenceOperation> ReleasedMembers(IOperation operation, DataFlow flow)
            => ReleasedReceiver(operation) is { } receiver
                ? TraverseBreadthFirst([receiver], value => flow.ReachingDefinitions(value).SelectMany(origin => Owners(origin).Prepend(origin)))
                    .OfType<IMemberReferenceOperation>().Where(static reference => reference is {
                        Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }, Member: IFieldSymbol or IPropertySymbol,
                    })
                : [];

        private IOperation? ReleasedReceiver(IOperation operation)
            => operation switch {
                IInvocationOperation call when _ownership.IsRelease(call.TargetMethod) => Receiver(call),
                IMethodReferenceOperation { Method: var method, Instance: var instance } when _ownership.IsRelease(method) => instance,
                _ => null,
            } is { Type: { IsReferenceType: true } type } receiver && FinalizableTypes(type).Any() && !InheritsFrom(type, _critical) ? receiver : null;

        private static IEnumerable<IMethodSymbol> Helpers(IOperation operation)
            => operation is IInvocationOperation { Instance: IInstanceReferenceOperation, TargetMethod: var helper } && IsNonVirtual(helper) ? [helper] : [];

        private static IEnumerable<ITypeSymbol> FinalizableTypes(ITypeSymbol type)
            => BaseTypesAndSelf(type).Where(static ancestor => ancestor.SpecialType is not SpecialType.System_Object && ancestor.GetMembers(WellKnownMemberNames.DestructorName)
                .Any(static member => member is IMethodSymbol { MethodKind: MethodKind.Destructor } or IMethodSymbol { IsOverride: true, Parameters: [] }));

        private IEnumerable<IOperation> Owners(IOperation origin)
            => origin switch {
                IMemberReferenceOperation { Instance: { } owner and not IInstanceReferenceOperation } => [owner],
                IInvocationOperation call when Receiver(call) is { } source && _ownership.ContainsDisposable(source.Type) => [source],
                IParameterReferenceOperation { Parameter.ContainingSymbol: var function }
                    when FirstAncestor<IAnonymousFunctionOperation>(origin, ancestor => IsSame(ancestor.Symbol, function)) is { } lambda
                        && FirstAncestor<IArgumentOperation>(lambda, static _ => true) is { Parent: IInvocationOperation call } && Receiver(call) is { } source
                        && _ownership.ContainsDisposable(source.Type) => [source],
                _ => [],
            };
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnremovedHandlerRule() : CompilationStartAnalyzer(Descriptors.UnremovedHandler) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RuntimeSymbols runtime = host.Table(static start => new RuntimeSymbols(start));
        ImmutableArray<ISymbol> scoped = host.Members(MemberRole.ScopedLifetime);
        ImmutableArray<ISymbol> processWide = host.Members(MemberRole.ProcessLifetime);
        ImmutableArray<ISymbol> weakEvents = host.Members("E:System.Windows.Input.CommandManager.RequerySuggested");
        return [
            new AnalyzerAction.NamedType(type => !type.IsStatic && !BaseTypesAndSelf(type).Any(ancestor => IsOneOf(ancestor, processWide))
                && (runtime.IsDisposable(type) || BaseTypesAndSelf(type).Concat(type.AllInterfaces).Any(contract => IsOneOf(contract, scoped)))
                    ? new Subscriptions(host, type, weakEvents)
                    : null),
        ];
    }

    // --- [MODELS]

    private closed record SubscriptionFact {
        internal sealed record Added(IEventSymbol Event, Location Site, ImmutableArray<ISymbol> Handlers) : SubscriptionFact;

        internal sealed record Removed(IEventSymbol Event, ISymbol Handler) : SubscriptionFact;

        internal sealed record Stored(IFieldSymbol Field, ISymbol Handler) : SubscriptionFact;
    }

    // --- [SERVICES]

    private sealed class Subscriptions(CompilationStart host, INamedTypeSymbol owner, ImmutableArray<ISymbol> weakEvents)
        : ScopeAnalyzer<SubscriptionFact, SymbolAnalysisContext> {
        internal override ImmutableArray<OperationKind> Kinds => [OperationKind.EventAssignment];

        protected override IEnumerable<SubscriptionFact> Facts(IOperation operation, OperationAnalysisContext analysis)
            => operation is IEventAssignmentOperation assignment && StaticEvent(assignment) is { } raised && !IsOneOf(raised, weakEvents)
                && IsSame(analysis.ContainingSymbol.ContainingType, owner)
                && host.Flow(assignment, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                && Handlers(assignment, flow) is { IsEmpty: false } handlers && handlers.All(static handler => handler is not null)
                    ? (assignment.Adds, handlers) switch {
                        (true, _) => [
                            .. from field in flow.ReachingDefinitions(assignment.HandlerValue).Select(Handler).OfType<IFieldSymbol>()
                               let values = StoredHandlers(field, Root(assignment), flow)
                               where values.Length is 1
                               from handler in values.OfType<ISymbol>()
                               where !IsSame(handler, field)
                               select new SubscriptionFact.Stored(field, handler),
                            new SubscriptionFact.Added(raised, assignment.Syntax.GetLocation(), [.. handlers.OfType<ISymbol>()]),
                        ],
                        (false, [{ } handler]) when !IsReadded(assignment, raised, handler, flow) => [new SubscriptionFact.Removed(raised, handler)],
                        _ => [],
                    }
                    : [];

        protected override IEnumerable<Diagnostic> Find(ImmutableArray<SubscriptionFact> facts, SymbolAnalysisContext end) {
            ILookup<ISymbol, ISymbol> stored = facts.OfType<SubscriptionFact.Stored>()
                .ToLookup(static ISymbol (fact) => fact.Field, static fact => fact.Handler, SymbolEqualityComparer.Default);
            ILookup<ISymbol, ISymbol> removed = (
                from fact in facts.OfType<SubscriptionFact.Removed>()
                from handler in stored[fact.Handler].Prepend(fact.Handler)
                select (fact.Event, Handler: handler)).ToLookup(static ISymbol (row) => row.Event, static row => row.Handler, SymbolEqualityComparer.Default);
            return from fact in facts.OfType<SubscriptionFact.Added>()
                   where fact.Handlers.Any(handler => !removed[fact.Event].Contains(handler, SymbolEqualityComparer.Default))
                   select Diagnostic.Create(Descriptors.UnremovedHandler, fact.Site, DisplayName(fact.Event), owner.Name);
        }

        private static IEventSymbol? StaticEvent(IEventAssignmentOperation assignment) => assignment.EventReference is IEventReferenceOperation { Event: { IsStatic: true } raised } ? raised : null;

        private static bool IsReadded(IEventAssignmentOperation removal, IEventSymbol raised, ISymbol handler, DataFlow flow)
            => Root(removal).DescendantsAndSelf().OfType<IEventAssignmentOperation>()
                .Where(other => other.Adds && IsSame(StaticEvent(other), raised) && ContainingBody(other) == ContainingBody(removal)
                    && Handlers(other, flow) is [{ } added] && IsSame(added, handler))
                .ToImmutableArray<IOperation>() is { IsEmpty: false } additions && !flow.Exits(removal, additions.Contains);

        private static ImmutableArray<ISymbol?> Handlers(IEventAssignmentOperation assignment, DataFlow flow)
            => [
                .. flow.ReachingDefinitions(assignment.HandlerValue)
                    .SelectMany(origin => Handler(origin) is IFieldSymbol field ? StoredHandlers(field, origin, flow) : [Handler(origin)]),
            ];

        private static ImmutableArray<ISymbol?> StoredHandlers(IFieldSymbol field, IOperation site, DataFlow flow)
            => flow.Before(site, step => step is ISimpleAssignmentOperation write && IsSame(Handler(write.Target), field)) switch {
                ( { IsEmpty: false } writes, false) => [.. writes.OfType<ISimpleAssignmentOperation>()
                    .SelectMany(write => flow.ReachingDefinitions(write.Value)).Select(Handler).Distinct(SymbolEqualityComparer.Default)],
                _ => [field],
            };

        private static ISymbol? Handler(IOperation origin)
            => origin switch {
                IMemberReferenceOperation {
                    Member: { IsStatic: false } and (IMethodSymbol or IFieldSymbol) and var member,
                    Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance },
                } => member,
                IAnonymousFunctionOperation { Symbol: { IsStatic: false } function, Body: var body }
                    when body.Descendants().Any(static step => step is IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }) => function,
                _ => null,
            };
    }
}
