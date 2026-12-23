using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.LanguageExt;
using Taraz.CSharp.Semantics;
using Taraz.CSharp.Thinktecture;

namespace Taraz.CSharp.State;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CapturedWriteRule() : CompilationStartAnalyzer(Descriptors.CapturedWrite, Descriptors.ParallelWrite) {
    private readonly record struct Access(ISymbol Variable, ISymbol Member, Location? Write = null);

    private sealed class Callbacks(CompilationStart host, LanguageExtSymbols package) : ScopeAnalyzer<Access, CompilationAnalysisContext> {
        private static readonly ImmutableArray<string> s_combinatorNames = [
            "Iter", "IfSome", "IfSucc", "IfFail", "IfNone", "Do", "ForEach", "Traverse", "TraverseM", "Map", "Select", "Bind", "SelectMany", "Filter", "Where", "Choose", "Fold",
            "Match",
        ];

        private readonly Mutations _mutations = host.Table(static start => new Mutations(start));

        private readonly ThinktectureSymbols _generated = host.Table(static start => new ThinktectureSymbols(start));

        private readonly ImmutableArray<ISymbol> _counters = host.Members(
            $"O:{typeof(Interlocked).FullName}.{nameof(Interlocked.Increment)}", $"O:{typeof(Interlocked).FullName}.{nameof(Interlocked.Decrement)}");

        private readonly ImmutableArray<IMethodSymbol> _identityTests = GetMethods(host.Type(typeof(object)), nameof(ReferenceEquals));

        private readonly INamedTypeSymbol? _parallelOptions = host.Type(typeof(ParallelOptions));

        private readonly ImmutableArray<ISymbol> _degrees = host.Members($"P:{typeof(ParallelOptions).FullName}.{nameof(ParallelOptions.MaxDegreeOfParallelism)}");

        private readonly ImmutableArray<ISymbol> _locks = [
            .. new[] { typeof(Monitor), typeof(Mutex), typeof(Semaphore), typeof(SemaphoreSlim), typeof(SpinLock), typeof(ReaderWriterLock), typeof(ReaderWriterLockSlim) }
                .Select(host.Type).OfType<ISymbol>(),
            .. host.Members("T:System.Threading.Lock"),
        ];

        private readonly INamedTypeSymbol? _random = host.Type("T:System.Random");

        private readonly ImmutableArray<ISymbol> _tasks = host.Members($"T:{typeof(Task).FullName}", "T:System.Threading.Tasks.ValueTask");

        private readonly INamedTypeSymbol? _threadStatic = host.Type(typeof(ThreadStaticAttribute));

        private readonly ImmutableArray<ISymbol> _combinators = host.Members(
            $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Select)}", $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.SelectMany)}",
            $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Where)}", $"O:{typeof(List<>).FullName}.{nameof(List<>.ForEach)}",
            $"O:{typeof(Array).FullName}.{nameof(Array.ForEach)}");

        internal ImmutableArray<ISymbol> ParallelLoops { get; } = [
            .. host.Members(
                $"O:{typeof(Parallel).FullName}.{nameof(Parallel.For)}", $"O:{typeof(Parallel).FullName}.{nameof(Parallel.ForEach)}", $"O:{typeof(Parallel).FullName}.ForEachAsync"),
            .. host.Members(MemberRole.ParallelLoop),
            .. (host.Type(typeof(ParallelEnumerable))?.GetMembers() ?? []).OfType<IMethodSymbol>()
                .Where(static method => Mutations.TakesDelegate(method) && method.Name is not nameof(ParallelEnumerable.Aggregate)),
        ];

        private bool IsCombinator(IMethodSymbol method)
            => IsOneOf(method, _combinators)
            || (s_combinatorNames.Contains(method.Name, StringComparer.Ordinal) && InAssemblyOf(method, package.Prelude) && Mutations.TakesDelegate(method))
            || (method.Name is "Switch" or "SwitchPartially" && IsOneOf(method, _generated.Switches(method.ContainingType)));

        private bool IsAtom(ITypeSymbol? type) => IsOneOf(type?.OriginalDefinition, package.Atoms);

        // --- [REPORTS]

        internal override ImmutableArray<OperationKind> Kinds => [OperationKind.Invocation, OperationKind.FieldReference];

        protected override IEnumerable<Access> Facts(IOperation operation, OperationAnalysisContext analysis)
            => operation switch {
                IFieldReferenceOperation { Field: { IsReadOnly: true, DeclaredAccessibility: Accessibility.Private, Type.IsReferenceType: true } field }
                    when !IsWriteOnly(operation) && !IsInside<INameOfOperation>(operation) => [new(field, AssociatedMember(EnclosingMember(analysis.ContainingSymbol)))],
                IInvocationOperation call when IsCombinator(call.TargetMethod)
                    => FirstWrites(
                        from callback in Bodies(call, analysis)
                        from write in Writes(callback)
                        where IsReadAfter(write, callback, call, analysis) && !IsReturnedSeparately(write.Variable, callback, call, analysis)
                            && !(IsAtom(MemberType(write.Variable)) && IsReadInRecovery(Root(call), write.Variable))
                        select (write.Write, write.Variable))
                        .Select(write => new Access(write.Variable, AssociatedMember(EnclosingMember(analysis.ContainingSymbol)), write.Write.Syntax.GetLocation())),
                IInvocationOperation { TargetMethod: { MethodKind: MethodKind.Ordinary } method } call when !package.Atoms.IsEmpty && IsInSource(method)
                    => from argument in call.Arguments
                       from parameter in new[] { argument.Parameter }.OfType<IParameterSymbol>()
                       where IsAtom(parameter.Type) && Storage(SkipConversions(argument.Value)) is { } variable && IsReadInRecovery(Root(call), variable)
                       select new Access(parameter, analysis.ContainingSymbol),
                _ => [],
            };

        protected override IEnumerable<Diagnostic> Find(ImmutableArray<Access> facts, CompilationAnalysisContext end) {
            ILookup<ISymbol, ISymbol> readers = facts.Where(static fact => fact.Write is null).ToLookup(static fact => fact.Variable, static fact => fact.Member, DeclarationComparer.s_shared);
            return from access in facts
                   where access.Write is not null && !readers[access.Variable].Any(reader => access.Variable is IParameterSymbol || !IsSame(reader, access.Member))
                   select Diagnostic.Create(Descriptors.CapturedWrite, access.Write, access.Variable.Name);
        }

        internal IEnumerable<Diagnostic> RangeVariableWrites(IOperation operation, OperationAnalysisContext analysis) {
            if (operation is not ITranslatedQueryOperation { SemanticModel: { } model, Operation: var query }) return [];

            ImmutableArray<IOperation> terms = [.. query.DescendantsAndSelf(static node => node is not ITranslatedQueryOperation)];
            ImmutableArray<IInvocationOperation> writes = [.. terms.OfType<IInvocationOperation>().Where(call => _mutations.IsMutator(call.TargetMethod))];
            if (writes.IsEmpty) return [];

            ILookup<ISymbol, IOperation> reads = terms
                .Where(static term => term is IParameterReferenceOperation or ILocalReferenceOperation or IPropertyReferenceOperation { Property.ContainingType.IsAnonymousType: true }
                    && term.Syntax is IdentifierNameSyntax)
                .GroupBy(static term => term.Syntax).Select(static terms => terms.First())
                .Select(term => (Value: term, Variable: model.GetSymbolInfo(term.Syntax, analysis.CancellationToken).Symbol))
                .Where(static term => term.Variable is IRangeVariableSymbol)
                .ToLookup(static term => term.Variable!, static term => term.Value, DeclarationComparer.s_shared);

            return writes.SelectMany(call => Receiver(call) is { } instance && SkipConversions(instance) is { Syntax: IdentifierNameSyntax name } receiver
                && model.GetSymbolInfo(name, analysis.CancellationToken).Symbol is IRangeVariableSymbol variable
                && call.Syntax.Ancestors().OfType<QueryClauseSyntax>().FirstOrDefault() is { } clause
                && !EnclosingFunctions(call).Any(function => operation.Syntax.Span.Contains(function.Syntax.Span) && !function.IsImplicit && !IsSuspended(function))
                && reads[variable] is var uses && uses.Any(use => use.Syntax.SpanStart >= clause.Span.End && IsValueRead(use, variable, analysis.CancellationToken))
                && !(IsAtom(receiver.Type) && uses.Any(IsInRecovery))
                    ? [Diagnostic.Create(Descriptors.CapturedWrite, call.Syntax.GetLocation(), variable.Name)]
                    : Enumerable.Empty<Diagnostic>());
        }

        internal IEnumerable<Diagnostic> ParallelWrites(IOperation operation, OperationAnalysisContext analysis)
            => operation is IInvocationOperation call
                && !call.Arguments.Any(argument => IsSame(argument.Parameter?.Type, _parallelOptions)
                    && IsSingleDegree(call, argument.Value, host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken)))
                    ? FirstWrites(
                        from callback in Bodies(call, analysis)
                        where !callback.Descendants().OfType<IInvocationOperation>()
                            .Any(step => IsOneOf(step.TargetMethod.ContainingType, _locks) || IsOneOf(step.Instance?.Type, _locks))
                        from write in callback.Descendants()
                        where !Iterate(write.Parent, static ancestor => ancestor.Parent).TakeWhile(ancestor => ancestor != callback)
                            .Any(ancestor => ancestor is ILockOperation || IsOneOf(TargetSymbol(ancestor), ParallelLoops))
                        from variable in new[] { UnsynchronizedWrite(write, analysis) }.OfType<ISymbol>()
                        where FindAttribute(variable, _threadStatic) is null && !IsDeclaredIn(variable, callback)
                        select (write, variable))
                        .Select(row => Diagnostic.Create(Descriptors.ParallelWrite, row.Write.Syntax.GetLocation(), row.Variable.Name, call.TargetMethod.Name))
                    : [];

        // --- [PARALLEL]

        private bool IsSingleDegree(IInvocationOperation call, IOperation options, DataFlow flow) {
            bool SetsDegree(ISimpleAssignmentOperation write)
                => write.Target is IPropertyReferenceOperation { Property: var degree } && IsOneOf(degree, _degrees);
            return flow.ReachingDefinitions(options) is { IsEmpty: false } origins && origins.All(origin => origin is IObjectCreationOperation creation
                && flow.Before(call, step => step is ISimpleAssignmentOperation write && SetsDegree(write) && flow.Sets(write, creation)) is (var writes, var fromEntry)
                && writes.All(static write => write is ISimpleAssignmentOperation { Value.ConstantValue.Value: 1 })
                && (fromEntry ? creation.Initializer?.Initializers.OfType<ISimpleAssignmentOperation>().LastOrDefault(SetsDegree) is { Value.ConstantValue.Value: 1 }
                    : !writes.IsEmpty));
        }

        private ISymbol? UnsynchronizedWrite(IOperation operation, OperationAnalysisContext analysis)
            => operation switch {
                IIncrementOrDecrementOperation { Target: var target } => SharedVariable(target),
                ICompoundAssignmentOperation { Target: var target } => SharedVariable(target),
                ISimpleAssignmentOperation { Target: var target, Value: var value }
                    when SharedVariable(target) is { } variable && value.DescendantsAndSelf().Any(read => IsSame(SharedVariable(read), variable)) => variable,
                IInvocationOperation { TargetMethod: var method } call when _mutations.IsMutator(method) && Receiver(call) is { } receiver
                    && _mutations.IsUnsynchronized(receiver) => SharedVariable(receiver),
                IInvocationOperation { Instance: { } generator } when IsSame(SkipConversions(generator).Type, _random)
                    && ((SkipConversions(generator) is IFieldReferenceOperation { Field: { IsReadOnly: true } field }
                            && host.InitialValue(field, analysis.CancellationToken) is IObjectCreationOperation)
                        || (host.Flow(generator, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(generator) is { IsEmpty: false } origins
                            && origins.All(static origin => origin is IObjectCreationOperation))) => SharedVariable(generator),
                IPropertyReferenceOperation { Property.IsIndexer: true, Instance: { } receiver }
                    when IsWrite(operation) && _mutations.IsUnsynchronized(receiver, keyed: true) => SharedVariable(receiver),
                _ => null,
            };

        private static ISymbol? SharedVariable(IOperation target)
            => SkipConversions(target) switch {
                IFieldReferenceOperation { Instance: null or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }, Field: var field } => field,
                IPropertyReferenceOperation {
                    Instance: null or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }, Property: { IsIndexer: false } property,
                } => property,
                var value => Variable(value),
            };

        // --- [CALLBACKS]

        private bool HasNoValue(ITypeSymbol type)
            => type.SpecialType is SpecialType.System_Void || IsSame(type, package.Unit) || IsOneOf(type, _tasks)
            || (type is INamedTypeSymbol { TypeArguments: [.., var result] } && IsSame(result, package.Unit));

        private SyntaxNode? ResultlessWork(IOperation call)
            => Iterate(call.Parent, static ancestor => ancestor.Parent).OfType<IArgumentOperation>().FirstOrDefault(argument
                => argument is { Parameter.Type: var work, Parent: IInvocationOperation { TargetMethod: var consumer } }
                && (work.TypeKind is TypeKind.Delegate || package.IsEffect(work)) && HasNoValue(consumer.ReturnType)
                && !IsCombinator(consumer)
                && !InAssemblyOf(consumer, package.Option))?.Syntax;

        private IEnumerable<IOperation> Bodies(IInvocationOperation call, OperationAnalysisContext analysis)
            => from argument in call.Arguments
               where argument.Parameter?.Type.TypeKind is TypeKind.Delegate
               from origin in SkipConversions(argument.Value) is IDelegateCreationOperation { Target: var target }
                   ? [target]
                   : host.Flow(argument, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(argument.Value)
               let body = host.Callback(origin, analysis.CancellationToken)
               where body is not null
               select body;

        private IEnumerable<(IOperation Write, ISymbol Variable, IOperation? Receiver)> Writes(IOperation callback)
            => from operation in callback.Descendants()
               where EnclosingFunctions(operation).FirstOrDefault(function => !IsSuspended(function)) == callback && !CountsRuns(operation, callback)
               from write in operation switch {
                   IInvocationOperation call when _mutations.IsMutator(call.TargetMethod) && Receiver(call) is { } receiver => ReceiverWrites(operation, receiver),
                   IArrayElementReferenceOperation { ArrayReference: var receiver } when IsWrite(operation) => ReceiverWrites(operation, receiver),
                   IPropertyReferenceOperation { Instance: { } receiver, Property: var property } when IsWrite(operation) && _mutations.IsMutator(property)
                       => ReceiverWrites(operation, receiver),
                   IVariableDeclaratorOperation => [],
                   _ => AssignedVariables(operation).Select(variable => (Write: operation, Variable: variable, Receiver: (IOperation?)null)),
               }
               where !IsDeclaredIn(write.Variable, callback)
               select write;

        private bool CountsRuns(IOperation write, IOperation callback)
            => (write is IIncrementOrDecrementOperation or ICompoundAssignmentOperation { Value.ConstantValue.HasValue: true }
                || (write is IArgumentOperation { Parent: IInvocationOperation { TargetMethod: var step } } && IsOneOf(step, _counters)))
            && !Iterate(write, static ancestor => ancestor.Parent).TakeWhile(ancestor => ancestor != callback).Any(IsConditionallyEvaluated)
            && !callback.Descendants().TakeWhile(operation => operation != write).Any(operation
                => operation is IReturnOperation or IBranchOperation && !operation.Syntax.Span.Contains(write.Syntax.Span) && ContainingBody(operation) == ContainingBody(write));

        private bool IsSuspended(IOperation function)
            => Iterate(function.Parent, static ancestor => ancestor.Parent).FirstOrDefault(static ancestor => ancestor is not (IDelegateCreationOperation or IConversionOperation))
                is IArgumentOperation argument && package.IsDeferredCallback(argument);

        // --- [READS]

        private bool IsValueRead(IOperation use, ISymbol variable, CancellationToken token)
            => !IsWriteOnly(use) && !IsInside<INameOfOperation>(use) && (_mutations.Change(use, variable) is not { } change || IsSame(change, variable))
            && (!IsAtom(use.Type) || !UsesIdentity(use, [with(DeclarationComparer.s_shared)], token));

        private bool UsesIdentity(IOperation use, ImmutableHashSet<ISymbol> seen, CancellationToken token)
            => ExplicitParent(use) switch {
                IArgumentOperation { Parent: IInvocationOperation { TargetMethod: var method } } when IsOneOf(method, _identityTests) => true,
                IArgumentOperation { Parameter.OriginalDefinition: { RefKind: RefKind.None } parameter, Parent: IInvocationOperation { IsVirtual: false, TargetMethod: var method } }
                    when !seen.Contains(parameter) && host.Declaration(method.OriginalDefinition, token) is { } body
                    => References(body, parameter).All(read => !IsWrite(read) && UsesIdentity(read, seen.Add(parameter), token)),
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, OperatorMethod: null } => true,
                IIsPatternOperation { Pattern: IConstantPatternOperation { Value: var value } } => IsNullConstant(value),
                _ => false,
            };

        private bool IsReadAfter(
            (IOperation Write, ISymbol Variable, IOperation? Receiver) write, IOperation callback, IInvocationOperation call, OperationAnalysisContext analysis)
            => ResultlessWork(call) is var work && Root(call).DescendantsAndSelf().Any(read
                => !callback.Syntax.Span.Contains(read.Syntax.Span) && work?.Span.Contains(read.Syntax.Span) is not false
                && (write.Receiver is null
                    ? IsSame(Storage(read), write.Variable)
                    : Variable(read) is ILocalSymbol { Type.IsValueType: false } or IParameterSymbol { Type.IsValueType: false })
                && IsValueRead(read, write.Variable, analysis.CancellationToken) && RunsAfter(read, call, analysis)
                && (write.Receiver is not { } receiver || host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken).SameOrigin(receiver, read, static _ => false)));

        private bool RunsAfter(IOperation read, IOperation call, OperationAnalysisContext analysis)
            => EnclosingFunctions(call).FirstOrDefault(function => EnclosingFunctions(read).Contains(function)) is var scope
            && OutermostFunction(call, scope) is var start && OutermostFunction(read, scope) is var end
            && host.Flow(end, analysis.GetControlFlowGraph(), analysis.CancellationToken).Before(end, operation => start is ILocalFunctionOperation { Symbol: var local }
                ? operation is IInvocationOperation invoked && IsSame(invoked.TargetMethod, local) && package.EvaluatesHere(invoked)
                : operation.Syntax == start.Syntax).Nearest is { IsEmpty: false };

        // --- [RECOVERY]

        private bool IsInRecovery(IOperation read)
            => Iterate(read.Parent, static ancestor => ancestor.Parent).OfType<IArgumentOperation>().Any(argument => argument.Parent is IInvocationOperation call
                && argument.Value != Receiver(call)
                && ((call.TargetMethod.Name is "Catch" or "catch" or "MapFail" or "IfFail" or "Finally" && InAssemblyOf(call.TargetMethod, package.Prelude))
                    || package.ReleaseMethod(argument) is not null));

        private bool IsReadInRecovery(IOperation root, ISymbol variable) => root.Descendants().Any(read => IsSame(Storage(read), variable) && IsInRecovery(read));

        // --- [RETURNED_VALUES]

        private bool IsReturnedSeparately(ISymbol variable, IOperation callback, IInvocationOperation call, OperationAnalysisContext analysis)
            => variable is ILocalSymbol { Type: var type } && IsAtom(type)
            && Root(call).Descendants().OfType<IReturnOperation>().Any(exit => Parts(exit.ReturnedValue).Select(part => Sources(part, analysis)).ToImmutableArray() is var parts
                && parts.Any(sources => IsCovered(callback, sources))
                && Root(call).Descendants().Any(read => IsSame(Storage(read), variable) && !callback.Syntax.Span.Contains(read.Syntax.Span)
                    && parts.Any(sources => IsCovered(read, sources) && !IsCovered(callback, sources))));

        private ImmutableArray<SyntaxNode> Sources(IOperation part, OperationAnalysisContext analysis)
            => [
                .. TraverseBreadthFirst([part], value => value.DescendantsAndSelf().OfType<ILocalReferenceOperation>()
                    .SelectMany(local => host.Flow(local, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(local)))
                    .Select(static value => value.Syntax),
            ];

        private static IEnumerable<IOperation> Parts(IOperation? returned)
            => (returned is null ? null : SkipConversions(returned)) switch {
                IObjectCreationOperation creation
                    => [.. creation.Arguments.Select(static argument => argument.Value), .. (creation.Initializer?.Initializers ?? []).Select(AssignedValue)],
                IWithOperation { Initializer.Initializers: var members } => members.Select(AssignedValue),
                IAnonymousObjectCreationOperation { Initializers: var members } => members.Select(AssignedValue),
                _ => [],
            };

        private static IOperation AssignedValue(IOperation member) => member is IAssignmentOperation { Value: var value } ? value : member;

        private static bool IsCovered(IOperation operation, ImmutableArray<SyntaxNode> sources)
            => sources.Any(node => node.SyntaxTree == operation.Syntax.SyntaxTree && node.Span.Contains(operation.Syntax.Span));
    }

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        Callbacks callbacks = new(host, host.Table(static start => new LanguageExtSymbols(start)));
        return [
            new AnalyzerAction.CompilationEnd(() => callbacks),
            new AnalyzerAction.Operation([OperationKind.TranslatedQuery], callbacks.RangeVariableWrites),
            new AnalyzerAction.MemberReference(callbacks.ParallelLoops, callbacks.ParallelWrites),
        ];
    }

    private static IEnumerable<IOperation> EnclosingFunctions(IOperation operation)
        => Iterate(operation.Parent, static ancestor => ancestor.Parent).Where(static ancestor => ancestor is IAnonymousFunctionOperation or ILocalFunctionOperation);

    private static IOperation OutermostFunction(IOperation operation, IOperation? scope) => EnclosingFunctions(operation).TakeWhile(function => function != scope).LastOrDefault() ?? operation;

    private static bool IsDeclaredIn(ISymbol variable, IOperation function)
        => ContainingSymbols(variable).Any(scope => IsSame(scope, function switch {
            IAnonymousFunctionOperation { Symbol: var symbol } => symbol,
            ILocalFunctionOperation { Symbol: var symbol } => symbol,
            _ => null,
        }));

    private static ISymbol? Storage(IOperation operation)
        => Variable(operation) ?? operation switch {
            IFieldReferenceOperation { Field: var field } => field,
            IPropertyReferenceOperation { Property: { ContainingType.IsAnonymousType: true } property } => property,
            _ => null,
        };

    private static IEnumerable<(IOperation Write, ISymbol Variable, IOperation? Receiver)> ReceiverWrites(IOperation write, IOperation receiver)
        => Iterate(SkipConversions(receiver), static value => value is IConversionOperation { OperatorMethod: null, Operand: var operand } ? operand : null).Last() switch {
            IFieldReferenceOperation { Field: { IsReadOnly: true, DeclaredAccessibility: Accessibility.Private } field, Instance: null or IInstanceReferenceOperation } => [(write, field, null)],
            var value when Variable(value) is { } variable => [(write, variable, receiver)],
            _ => [],
        };

    private static IEnumerable<(IOperation Write, ISymbol Variable)> FirstWrites(IEnumerable<(IOperation Write, ISymbol Variable)> writes)
        => writes.GroupBy(static row => row.Variable, SymbolEqualityComparer.Default).Select(static rows => rows.OrderBy(static row => row.Write.Syntax.SpanStart).First());
}
