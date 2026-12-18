using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Analyzers.LanguageExt;

namespace Taraz.Analyzers.CSharp;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class RetriedEffectRule() : CompilationStartAnalyzer(Descriptors.RetriedEffect) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        Effects effects = host.Table(static held => new Effects(held));
        return [new AnalyzerAction.CompilationEnd(() => new Retries(effects))];
    }

    private static bool Owned(ISymbol variable, ISymbol body, ISymbol root)
        => variable is ILocalSymbol { RefKind: RefKind.None } or IParameterSymbol && Containers(variable).Skip(1).Any(scope => Same(scope, body) || Same(scope, root));

    private static bool Retained(IOperation origin) => origin is IFieldReferenceOperation or IPropertyReferenceOperation;

    // --- [MODELS]

    private readonly record struct Effect(SyntaxReference Site, ImmutableArray<ISymbol> Variables, bool Unless) {
        internal static Effect Always(IOperation found) => new(found.Syntax.GetReference(), [], Unless: true);

        internal bool Leaves(ISymbol body, ISymbol root)
            => Unless ? !Variables.Any(variable => Owned(variable, body, root)) : Variables.Any(variable => !Owned(variable, body, root));
    }

    // --- [TABLES]

    private sealed class Effects(CompilationStart host) {
        private readonly RuntimeSymbols _runtime = host.Table(static held => new RuntimeSymbols(held));
        private readonly INamedTypeSymbol? _unit = host.Table(static held => new LanguageExtSymbols(held)).Unit;

        internal CompilationStart Host { get; } = host;

        internal Mutations Mutations { get; } = host.Table(static held => new Mutations(held));

        internal IEnumerable<(IArgumentOperation Argument, ISymbol Called)> Retried(IOperation found)
            => Target(found) is { } called
                ? (found is IInvocationOperation call && Mutations.Transition(call) is not null
                        ? call.Arguments.Where(static argument => argument.Parameter?.Type.TypeKind is TypeKind.Delegate)
                        : [])
                    .Concat(Mutations.Factories(found)).Distinct().Select(argument => (argument, called))
                : [];

        internal IEnumerable<IOperation> Eager(IArgumentOperation argument)
            => argument is { Parent: IInvocationOperation { TargetMethod: var method } }
            && (method.ReturnType.SpecialType is SpecialType.System_Boolean || SymbolEqualityComparer.Default.Equals(method.ReturnType, argument.Parameter?.Type)
                || method.Parameters.Any(static parameter => parameter.Type.TypeKind is TypeKind.Delegate))
                ? Evaluated(argument.Value).Where(Creates)
                : [];

        internal Effect? Classified(IOperation found, OperationAnalysisContext analysis)
            => found switch {
                _ when Creates(found) && Consumer(found) is not (IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol.IsUsing: true } }
                    or IUsingOperation) => Effect.Always(found),
                IInvocationOperation { TargetMethod: { ReturnsByRef: false, ReturnsByRefReadonly: false } } call
                    when call.Arguments.Where(static argument => argument.Parameter?.RefKind is RefKind.Ref or RefKind.Out).ToImmutableArray() is { IsEmpty: false } passed
                    => Kept(found, passed.Select(static argument => argument.Value)),
                IExpressionStatementOperation { Operation: IInvocationOperation call } => (call.TargetMethod.IsExtensionMethod ? Receiver(call) : call.Instance) switch {
                    { } receiver => Outside(found, receiver, analysis),
                    null when Followed(call.TargetMethod) => null,
                    null => new Effect(found.Syntax.GetReference(), [
                        .. call.Arguments.Where(static argument => argument.Parameter is { RefKind: RefKind.Ref or RefKind.Out } or { Type.TypeKind: TypeKind.Array })
                            .Select(argument => Inner(argument.Value, analysis)).OfType<ISymbol>(),
                    ], Unless: true),
                },
                IExpressionStatementOperation { Operation: IAssignmentOperation { Target: var target } } => Kept(found, [target]),
                IExpressionStatementOperation { Operation: IIncrementOrDecrementOperation { Target: var target } } => Kept(found, [target]),
                IAssignmentOperation {
                    Parent: not (IExpressionStatementOperation or IObjectOrCollectionInitializerOperation or IAnonymousObjectCreationOperation), Target: var target,
                } => Kept(found, [target]),
                IVariableDeclaratorOperation { Initializer.Value: var value, Symbol: var declared }
                    when Stripped(value) is IInvocationOperation or IAwaitOperation && (declared.Name is "_" || Same(declared.Type, _unit)) => Effect.Always(found),
                _ => null,
            };

        private static Effect Kept(IOperation found, IEnumerable<IOperation> targets)
            => targets.SelectMany(Targets).ToImmutableArray() is var held && held.Contains(null)
                ? Effect.Always(found)
                : new Effect(found.Syntax.GetReference(), [.. held.OfType<ISymbol>()], Unless: false);

        private static IEnumerable<ISymbol?> Targets(IOperation target)
            => Stripped(target) switch {
                IDeclarationExpressionOperation { Expression: var declared } => Targets(declared),
                ITupleOperation { Elements: var elements } => elements.SelectMany(Targets),
                IDiscardOperation or IInterpolatedStringHandlerCreationOperation => [],
                IMemberReferenceOperation { Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } } member
                    when Extent(member) is IConstructorBodyOperation
                        or IMethodBodyOperation { Syntax: AccessorDeclarationSyntax { RawKind: (int)SyntaxKind.InitAccessorDeclaration } } => [],
                var held => [Variable(held)],
            };

        private Effect Outside(IOperation found, IOperation receiver, OperationAnalysisContext analysis)
            => Variable(Stripped(receiver)) is { } variable && ReachingDefinitions(Stripped(receiver), analysis) is var origins && !origins.Any(Retained)
                ? new Effect(found.Syntax.GetReference(), [variable, .. origins.Select(Variable).OfType<ISymbol>()], Unless: false)
                : Effect.Always(found);

        private ISymbol? Inner(IOperation value, OperationAnalysisContext analysis)
            => Stripped(value) switch {
                IDeclarationExpressionOperation { Expression: var declared } => Variable(declared),
                var held when Variable(held) is { } variable && !ReachingDefinitions(held, analysis).Any(Retained) => variable,
                _ => null,
            };

        private ImmutableArray<IOperation> ReachingDefinitions(IOperation value, OperationAnalysisContext analysis)
            => value is ILocalReferenceOperation ? Host.Flow(value, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(value) : [];

        private bool Creates(IOperation found)
            => found switch {
                IObjectCreationOperation { Type: var type } => _runtime.Releasing(type),
                IInvocationOperation { TargetMethod: var method } => _runtime.Releasing(method.ReturnType)
                    || (_runtime.Imported(method) && method.ReturnType.SpecialType is SpecialType.System_IntPtr),
                _ => false,
            };

        private static bool Followed(IMethodSymbol method)
            => method.IsStatic && IsInSource(method) && !method.IsExtern && method is not { IsPartialDefinition: true, PartialImplementationPart: null };

        private static IEnumerable<IOperation> Evaluated(IOperation value)
            => value.ChildOperations.Where(static held => held is not (IAnonymousFunctionOperation or ILocalFunctionOperation)).SelectMany(Evaluated).Prepend(value);
    }

    // --- [SERVICES]

    private sealed class Retries(Effects effects) : CompilationAnalyzer {
        private static readonly ImmutableArray<OperationKind> s_kinds = [
            .. CallGraph.s_kinds, OperationKind.ExpressionStatement, OperationKind.SimpleAssignment, OperationKind.CompoundAssignment, OperationKind.CoalesceAssignment,
            OperationKind.DeconstructionAssignment, OperationKind.Increment, OperationKind.Decrement, OperationKind.VariableDeclarator,
        ];

        private readonly CallGraph _graph = new(effects.Host);
        private readonly ConcurrentDictionary<ISymbol, ConcurrentQueue<Effect>> _effects = new(SymbolEqualityComparer.Default);
        private readonly ConcurrentQueue<(Location Site, string Called, ImmutableArray<IMethodSymbol> Roots)> _retried = new();
        private readonly ConcurrentQueue<(Location Site, string Called, SyntaxReference Effect)> _eager = new();

        private Effects Effects { get; } = effects;

        internal override ImmutableArray<OperationKind> Kinds => s_kinds;

        internal override void Analyze(IOperation found, OperationAnalysisContext analysis) {
            ImmutableArray<(IArgumentOperation Argument, ISymbol Called)> retried = [.. Effects.Retried(found)];
            if (CallGraph.s_kinds.Contains(found.Kind)) _graph.See(found, analysis);

            if (Effects.Classified(found, analysis) is { } effect) Queued(CallGraph.Caller(found, analysis)).Enqueue(effect);

            foreach ((IArgumentOperation argument, ISymbol called) in retried.Where(static row => row.Argument.Parameter?.Type.TypeKind is TypeKind.Delegate))
                _retried.Enqueue((argument.Syntax.GetLocation(), Label(called), [.. _graph.Targets(argument.Value, analysis)]));

            foreach ((IArgumentOperation argument, IOperation made, ISymbol called) in
                from row in retried
                where row.Argument.Parameter?.Type.TypeKind is not TypeKind.Delegate
                from made in Effects.Eager(row.Argument).Take(1)
                select (row.Argument, made, row.Called))
                _eager.Enqueue((argument.Syntax.GetLocation(), Label(called), made.Syntax.GetReference()));
        }

        internal override void End(CompilationAnalysisContext end) {
            foreach (Diagnostic finding in Findings(end.CancellationToken)) end.ReportDiagnostic(finding);
        }

        private IEnumerable<Diagnostic> Findings(CancellationToken token)
            => _eager.Select(row => Diagnostic.Create(Descriptors.RetriedEffect, row.Site, row.Called, row.Effect.GetSyntax(token)))
                .Concat(
                    from row in _retried
                    from site in row.Roots.Select(CallGraph.Node).SelectMany(Repeated).Take(1)
                    select Diagnostic.Create(Descriptors.RetriedEffect, row.Site, row.Called, site.GetSyntax(token)));

        private IEnumerable<SyntaxReference> Repeated(ISymbol root)
            => Queued(root).Where(effect => effect.Leaves(root, root)).Select(static effect => effect.Site).OrderBy(static site => site.Span.Start)
                .Concat(_graph.Reached([root], IsInSource, Effects.Mutations.Defers)
                    .Where(row => row.Bodies.Any(body => Queued(body).Any(effect => effect.Leaves(body, root)))).Select(static row => row.Site));

        private ConcurrentQueue<Effect> Queued(ISymbol body) => _effects.GetOrAdd(body, static _ => new());
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TeardownConstructionRule() : CompilationStartAnalyzer(Descriptors.TeardownConstruction) {
    private const string Test = "test `IsValueCreated` first";

    private const string Keep = "keep the value in a field the release can test";

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        Releases releases = host.Table(static held => new Releases(held));
        return [
            new AnalyzerAction.SymbolStart(scope => {
                Teardown teardown = new(host, releases);
                scope.RegisterOperationAction(teardown.Read, OperationKind.PropertyReference);
                scope.RegisterSymbolEndAction(teardown.Close);
            }),
        ];
    }

    private static ISymbol? Present(IOperation condition, bool outcome)
        => Stripped(condition) switch {
            IIsPatternOperation { Value: var value, Pattern: var pattern } when outcome && !Admits(pattern) => Holder(value),
            IIsPatternOperation { Value: var value, Pattern: IConstantPatternOperation { Value: var constant } } when !outcome && Absent(constant) => Holder(value),
            IBinaryOperation { OperatorKind: var kind and (BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals), LeftOperand: var left, RightOperand: var right }
                when outcome == (kind is BinaryOperatorKind.NotEquals) && (Absent(left) || Absent(right)) => Holder(Absent(right) ? left : right),
            _ => null,
        };

    private static bool Admits(IPatternOperation pattern)
        => pattern switch {
            IConstantPatternOperation { Value: var constant } => Absent(constant),
            INegatedPatternOperation { Pattern: var negated } => !Admits(negated),
            IDeclarationPatternOperation { MatchesNull: var matches } => matches,
            ITypePatternOperation or IRecursivePatternOperation => false,
            _ => true,
        };

    private static bool Absent(IOperation value) => Null(Stripped(value));

    // --- [TABLES]

    private sealed record Releases(CompilationStart Host) {
        private readonly RuntimeSymbols _runtime = Host.Table(static held => new RuntimeSymbols(held));
        private readonly LanguageExtSymbols _package = Host.Table(static held => new LanguageExtSymbols(held));

        internal ImmutableArray<ISymbol> Created { get; } = Host.Members(
            $"P:{typeof(Lazy<>).FullName}.{nameof(Lazy<>.Value)}", $"P:{typeof(ThreadLocal<>).FullName}.{nameof(ThreadLocal<>.Value)}");

        internal ImmutableArray<ISymbol> Tests { get; } = Host.Members(
            $"P:{typeof(Lazy<>).FullName}.{nameof(Lazy<>.IsValueCreated)}", $"P:{typeof(ThreadLocal<>).FullName}.{nameof(ThreadLocal<>.IsValueCreated)}");

        internal string? Release(IOperation read, ISymbol container)
            => container is IMethodSymbol { MethodKind: MethodKind.Destructor }
                or IMethodSymbol { Name: nameof(IDisposable.Dispose), Parameters: [{ Type.SpecialType: SpecialType.System_Boolean }] }
                || (container is IMethodSymbol method && Fulfills(method, held => Among(held, _runtime.Releases)))
                ? Label(container)
                : Chain(read.Parent, static held => held.Parent).OfType<IArgumentOperation>()
                    .FirstOrDefault(argument => argument is { Parameter: { Ordinal: 1, Type.TypeKind: TypeKind.Delegate }, Parent: IInvocationOperation call }
                        && Among(call.TargetMethod, _package.Uses))
                    ?.Parent is IInvocationOperation use
                    ? Label(use.TargetMethod)
                    : null;
    }

    // --- [SERVICES]

    private sealed class Teardown(CompilationStart host, Releases releases) {
        private readonly ConcurrentDictionary<IPropertySymbol, ImmutableArray<IFieldSymbol>> _storage = new(SymbolEqualityComparer.Default);
        private readonly ConcurrentQueue<(IPropertySymbol Property, Location Site, string Read, string Release, ImmutableArray<ISymbol> Tested)> _reads = new();

        internal void Read(OperationAnalysisContext analysis) {
            if (analysis.Operation is IPropertyReferenceOperation read && !Written(read) && releases.Release(read, analysis.ContainingSymbol) is { } release)
                Released(read, release, analysis);
        }

        internal void Close(SymbolAnalysisContext end) {
            foreach (Diagnostic finding in
                from read in _reads
                from field in _storage.GetOrAdd(read.Property, property => [.. Stored(property, end)])
                where !read.Tested.Any(tested => Same(tested, field))
                select Diagnostic.Create(
                    Descriptors.TeardownConstruction, read.Site, read.Read, read.Release, field.IsImplicitlyDeclared ? Keep : $"release `{field.Name}` where it is set"))
                end.ReportDiagnostic(finding);
        }

        private void Released(IPropertyReferenceOperation read, string release, OperationAnalysisContext analysis) {
            if (Among(read.Property, releases.Created) && !Guarded(read, analysis, (condition, outcome) => outcome
                && Stripped(condition) is IPropertyReferenceOperation { Instance: { } tested, Property: var property } && Among(property, releases.Tests)
                && read.Instance is { } instance && Same(Holder(tested), Holder(instance))))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.TeardownConstruction, read.Syntax.GetLocation(), read.Syntax, release, Test));
            else if (IsInSource(read.Property))
                _reads.Enqueue((read.Property, read.Syntax.GetLocation(), read.Syntax.ToString(), release, Tested(read, analysis)));
        }

        private ImmutableArray<ISymbol> Tested(IOperation read, OperationAnalysisContext analysis)
            => [
                .. Root(read).DescendantsAndSelf().Select(static held => Present(held, outcome: true) ?? Present(held, outcome: false)).OfType<IFieldSymbol>()
                    .Distinct<ISymbol>(SymbolEqualityComparer.Default)
                    .Where(field => Guarded(read, analysis, (condition, outcome) => Same(Present(condition, outcome), field))),
            ];

        private bool Guarded(IOperation read, OperationAnalysisContext analysis, Func<IOperation, bool, bool> proves)
            => host.Flow(read, analysis.GetControlFlowGraph(), analysis.CancellationToken).Guarded(read, proves);

        private IEnumerable<IFieldSymbol> Stored(IPropertySymbol property, SymbolAnalysisContext end)
            => (property.GetMethod?.DeclaringSyntaxReferences ?? [])
                .Select(declared => declared.GetSyntax(end.CancellationToken))
                .Select(getter => host.Operation(getter, end.CancellationToken))
                .Select(static root => root is IMethodBodyBaseOperation body ? body.BlockBody ?? body.ExpressionBody : root).OfType<IBlockOperation>()
                .Select(Sole).OfType<ICoalesceAssignmentOperation>()
                .Select(static assigned => assigned.Target).OfType<IFieldReferenceOperation>()
                .Where(static target => target.Instance is null or IInstanceReferenceOperation)
                .Select(static target => target.Field);
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DisposablePropertyRule() : CompilationStartAnalyzer(Descriptors.DisposableProperty) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RuntimeSymbols runtime = host.Table(static held => new RuntimeSymbols(held));
        return [new AnalyzerAction.Operation([OperationKind.Return], (operation, analysis) => {
            if (operation is IReturnOperation { ReturnedValue: { } value }
                && analysis.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.PropertyGet, AssociatedSymbol: IPropertySymbol property }
                && !Inside<IAnonymousFunctionOperation>(value) && !Inside<ILocalFunctionOperation>(value))
                foreach (IObjectCreationOperation made in host.Flow(value, analysis.GetControlFlowGraph(), analysis.CancellationToken)
                    .ReachingDefinitions(value).OfType<IObjectCreationOperation>().Where(made => runtime.Releasing(made.Type) && Transferred(made)))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.DisposableProperty, made.Syntax.GetLocation(), Label(property), made.Type?.ToDisplayString(s_shown)));
        })];
    }

    private static bool Transferred(IOperation creation)
        => !Chain(creation.Parent, static held => held.Parent).Any(static held => held is
            IAssignmentOperation { Target: IMemberReferenceOperation or IArrayElementReferenceOperation }
            or IVariableDeclaratorOperation { Symbol.IsUsing: true });
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnownedTemporaryRule() : CompilationStartAnalyzer(Descriptors.UnownedTemporary) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RuntimeSymbols runtime = host.Table(static held => new RuntimeSymbols(held));
        ImmutableArray<INamedTypeSymbol> tasks = [
            .. new[] { typeof(Task), typeof(Task<>) }.Select(host.Type).OfType<INamedTypeSymbol>(),
            .. host.Members("T:System.Threading.Tasks.ValueTask", "T:System.Threading.Tasks.ValueTask`1").OfType<INamedTypeSymbol>(),
        ];
        ImmutableArray<INamedTypeSymbol> managed = [
            .. new[] { typeof(MemoryStream), typeof(StringReader), typeof(StringWriter) }.Select(host.Type).OfType<INamedTypeSymbol>(),
        ];
        return [
            new AnalyzerAction.Operation([OperationKind.ObjectCreation], (found, analysis) => {
                if (found is IObjectCreationOperation { Type: { } type } made && runtime.Releasing(type) && !Bases(type).Any(held => Among(held, managed))
                    && Consumer(made) is { } read && Target(read) is { } member
                        && (Scalar(read.Type) || (read.Type is INamedTypeSymbol task && Among(task, tasks) && task.TypeArguments.All(Scalar)))
                    && (read switch { IInvocationOperation call => call.Instance, IPropertyReferenceOperation property => property.Instance, _ => null }) is { } receiver
                    && Stripped(receiver) == made && Inside<IAnonymousFunctionOperation>(made) && !Quoted(made, host)
                    && !Fulfilled(member).Any(contract => Among(contract, runtime.Releases)))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.UnownedTemporary, made.Syntax.GetLocation(), type.ToDisplayString(s_shown), member.Name));
            }),
        ];
    }

    private static bool Scalar(ITypeSymbol? type)
        => type is { SpecialType: SpecialType.System_Void or SpecialType.System_String } or { TypeKind: TypeKind.Enum } or { IsValueType: true, SpecialType: not SpecialType.None };
}
