using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.LanguageExt;
using Taraz.CSharp.Thinktecture;

namespace Taraz.CSharp;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CapturedWriteRule() : CompilationStartAnalyzer(Descriptors.CapturedWrite, Descriptors.ParallelWrite) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        Callbacks callbacks = host.Table(static start => new Callbacks(start, start.Table(static inner => new LanguageExtSymbols(inner))));
        return [
            new AnalyzerAction.MemberReference([.. callbacks.Combinators], callbacks.CombinatorWrites),
            .. callbacks.HasGeneratedSwitches ? new AnalyzerAction[] { new AnalyzerAction.Operation([OperationKind.Invocation], callbacks.SwitchWrites) } : [],
            new AnalyzerAction.Syntax([SyntaxKind.QueryExpression], callbacks.RangeVariableWrites),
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
            IFieldReferenceOperation { Field: { IsReadOnly: true } field, Instance: null or IInstanceReferenceOperation } => [(write, field, null)],
            var value when Variable(value) is { } variable => [(write, variable, receiver)],
            _ => [],
        };

    private static IEnumerable<(IOperation Write, ISymbol Variable)> FirstWrites(IEnumerable<(IOperation Write, ISymbol Variable)> writes)
        => writes.GroupBy(static row => row.Variable, SymbolEqualityComparer.Default).Select(static rows => rows.OrderBy(static row => row.Write.Syntax.SpanStart).First());

    // --- [TABLES]

    private sealed class Callbacks(CompilationStart host, LanguageExtSymbols package) {
        private static readonly ImmutableArray<string> s_combinatorNames = [
            "Iter", "IfSome", "IfSucc", "IfFail", "IfNone", "Do", "ForEach", "Traverse", "TraverseM", "Map", "Select", "Bind", "SelectMany", "Filter", "Where", "Choose", "Fold",
            "Match",
        ];

        private readonly Mutations _mutations = host.Table(static start => new Mutations(start));

        private readonly ThinktectureSymbols _generated = host.Table(static start => new ThinktectureSymbols(start));

        private readonly ImmutableArray<ISymbol> _counters = host.Members(
            $"O:{typeof(Interlocked).FullName}.{nameof(Interlocked.Increment)}", $"O:{typeof(Interlocked).FullName}.{nameof(Interlocked.Decrement)}");

        private readonly ImmutableArray<IMethodSymbol> _recoveries = package.Methods("Catch", "catch", "MapFail", "IfFail", "Finally");

        private readonly ImmutableArray<ISymbol> _cleanups = host.Members(MemberRole.Cleanup);

        private readonly INamedTypeSymbol? _parallelOptions = host.Type(typeof(ParallelOptions));

        private readonly ImmutableArray<ISymbol> _degrees = host.Members($"P:{typeof(ParallelOptions).FullName}.{nameof(ParallelOptions.MaxDegreeOfParallelism)}");

        private readonly ImmutableArray<ISymbol> _locks = [
            .. new[] { typeof(Monitor), typeof(Mutex), typeof(Semaphore), typeof(SemaphoreSlim), typeof(SpinLock), typeof(ReaderWriterLock), typeof(ReaderWriterLockSlim) }
                .Select(host.Type).OfType<ISymbol>(),
            .. host.Members("T:System.Threading.Lock"),
        ];

        private readonly ImmutableArray<ISymbol> _unsynchronized = [
            .. new[] {
                typeof(List<>), typeof(Dictionary<,>), typeof(HashSet<>), typeof(SortedSet<>), typeof(SortedDictionary<,>), typeof(SortedList<,>), typeof(Queue<>), typeof(Stack<>),
                typeof(LinkedList<>),
            }.Select(host.Type).OfType<ISymbol>(),
            .. host.Members("T:System.Collections.Generic.PriorityQueue`2", "T:System.Collections.Generic.OrderedDictionary`2"),
        ];

        private readonly ImmutableArray<ISymbol> _keyed = [
            .. new[] { typeof(Dictionary<,>), typeof(SortedDictionary<,>), typeof(SortedList<,>) }.Select(host.Type).OfType<ISymbol>(),
            .. host.Members("T:System.Collections.Generic.OrderedDictionary`2"),
        ];

        private readonly INamedTypeSymbol? _random = host.Type("T:System.Random");

        private readonly ImmutableArray<ISymbol> _tasks = host.Members($"T:{typeof(Task).FullName}", "T:System.Threading.Tasks.ValueTask");

        private readonly INamedTypeSymbol? _threadStatic = host.Type(typeof(ThreadStaticAttribute));

        internal ImmutableHashSet<ISymbol> Combinators { get; } = [
            with(SymbolEqualityComparer.Default),
            .. package.Methods(s_combinatorNames)
                .Concat(host.Members(
                    $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Select)}", $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.SelectMany)}",
                    $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Where)}", $"O:{typeof(List<>).FullName}.{nameof(List<>.ForEach)}",
                    $"O:{typeof(Array).FullName}.{nameof(Array.ForEach)}").OfType<IMethodSymbol>())
                .Where(Mutations.TakesDelegate).Select(OriginalDeclaration),
        ];

        internal bool HasGeneratedSwitches { get; } = host.Type("T:Thinktecture.SmartEnumAttribute") is not null
            || host.Type("T:Thinktecture.SmartEnumAttribute`1") is not null
            || host.Type("T:Thinktecture.RegularUnionAttribute") is not null
            || host.Type("T:Thinktecture.UnionAttribute") is not null
            || host.Type("T:Thinktecture.UnionAttributeBase") is not null;

        internal ImmutableArray<ISymbol> ParallelLoops { get; } = [
            .. host.Members(
                $"O:{typeof(Parallel).FullName}.{nameof(Parallel.For)}", $"O:{typeof(Parallel).FullName}.{nameof(Parallel.ForEach)}", $"O:{typeof(Parallel).FullName}.ForEachAsync"),
            .. host.Members(MemberRole.ParallelLoop),
            .. (host.Type(typeof(ParallelEnumerable))?.GetMembers() ?? []).OfType<IMethodSymbol>()
                .Where(static method => Mutations.TakesDelegate(method) && method.Name is not nameof(ParallelEnumerable.Aggregate)),
        ];

        // --- [REPORTS]

        internal IEnumerable<Diagnostic> CombinatorWrites(IOperation operation, OperationAnalysisContext analysis)
            => operation is IInvocationOperation call ? CapturedWrites(call, analysis) : [];

        internal IEnumerable<Diagnostic> SwitchWrites(IOperation operation, OperationAnalysisContext analysis)
            => operation is IInvocationOperation { TargetMethod: { Name: "Switch" or "SwitchPartially" } method } call
                && IsOneOf(method, _generated.Switches(method.ContainingType))
                    ? CapturedWrites(call, analysis)
                    : [];

        private IEnumerable<Diagnostic> CapturedWrites(IInvocationOperation call, OperationAnalysisContext analysis)
            => FirstWrites(
                from callback in Bodies(call, analysis)
                from write in Writes(callback)
                where IsReadAfter(write, callback, call, analysis) && !IsReadInRecovery(write, call, analysis.CancellationToken)
                    && !IsReturnedSeparately(write.Variable, callback, call, analysis) && !IsStateOfType(write.Variable, analysis)
                select (write.Write, write.Variable))
                .Select(static row => Diagnostic.Create(Descriptors.CapturedWrite, row.Write.Syntax.GetLocation(), row.Variable.Name));

        internal IEnumerable<Diagnostic> RangeVariableWrites(SyntaxNode query, SyntaxNodeAnalysisContext analysis)
            => from call in query.DescendantNodes(node => node == query || node is not QueryExpressionSyntax).OfType<InvocationExpressionSyntax>()
                   .Select(invocation => analysis.SemanticModel.GetOperation(invocation, analysis.CancellationToken)).OfType<IInvocationOperation>()
               where _mutations.IsMutator(call.TargetMethod)
                   && !EnclosingFunctions(call).Any(function => query.Span.Contains(function.Syntax.Span) && !function.IsImplicit && !IsSuspended(function))
               from receiver in new[] { Receiver(call) }.OfType<IOperation>()
               from variable in new[] { analysis.SemanticModel.GetSymbolInfo(receiver.Syntax, analysis.CancellationToken).Symbol }.OfType<IRangeVariableSymbol>()
               from clause in call.Syntax.AncestorsAndSelf().OfType<QueryClauseSyntax>().Take(1)
               let uses = query.DescendantNodes().OfType<IdentifierNameSyntax>()
                   .Where(name => SymbolEqualityComparer.Default.Equals(analysis.SemanticModel.GetSymbolInfo(name, analysis.CancellationToken).Symbol, variable))
                   .Select(name => analysis.SemanticModel.GetOperation(name, analysis.CancellationToken)).OfType<IOperation>().ToImmutableArray()
               where uses.Any(use => use.Syntax.SpanStart >= clause.Span.End && IsValueRead(use) && !IsMutatedReceiver(use))
                   && !(IsAtom(SkipConversions(receiver).Type) && uses.Any(IsInRecovery))
               select Diagnostic.Create(Descriptors.CapturedWrite, call.Syntax.GetLocation(), variable.Name);

        internal IEnumerable<Diagnostic> ParallelWrites(IOperation operation, OperationAnalysisContext analysis)
            => operation is IInvocationOperation call
                && !call.Arguments.Any(argument => IsSame(argument.Parameter?.Type, _parallelOptions)
                    && (IsSingleDegree(argument.Value)
                        || (host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(argument.Value) is { IsEmpty: false } origins
                            && origins.All(IsSingleDegree))))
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

        private bool IsSingleDegree(IOperation options)
            => options.Descendants().Any(part => part is ISimpleAssignmentOperation { Target: IPropertyReferenceOperation { Property: var degree }, Value.ConstantValue: { HasValue: true, Value: 1 } }
                && IsOneOf(degree, _degrees));

        private ISymbol? UnsynchronizedWrite(IOperation operation, OperationAnalysisContext analysis)
            => operation switch {
                IIncrementOrDecrementOperation { Target: var target } => SharedVariable(target),
                ICompoundAssignmentOperation { Target: var target } => SharedVariable(target),
                ISimpleAssignmentOperation { Target: var target, Value: var value }
                    when SharedVariable(target) is { } variable && value.DescendantsAndSelf().Any(read => IsSame(SharedVariable(read), variable)) => variable,
                IInvocationOperation { TargetMethod: var method } call when _mutations.IsMutator(method) && Receiver(call) is { } receiver
                    && BaseTypesAndSelf(SkipConversions(receiver).Type).Any(type => IsOneOf(type, _unsynchronized)) => SharedVariable(receiver),
                IInvocationOperation { Instance: { } generator } when IsSame(SkipConversions(generator).Type, _random)
                    && ((SkipConversions(generator) is IFieldReferenceOperation { Field: { IsReadOnly: true, DeclaringSyntaxReferences: [var declaration] } }
                            && declaration.GetSyntax(analysis.CancellationToken) is VariableDeclaratorSyntax { Initializer.Value: var initial }
                            && host.Operation(initial, analysis.CancellationToken) is { } initValue && SkipConversions(initValue) is IObjectCreationOperation)
                        || (host.Flow(generator, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(generator) is { IsEmpty: false } origins
                            && origins.All(static origin => origin is IObjectCreationOperation))) => SharedVariable(generator),
                IPropertyReferenceOperation { Property.IsIndexer: true, Instance: { } receiver }
                    when IsWrite(operation) && BaseTypesAndSelf(SkipConversions(receiver).Type).Any(type => IsOneOf(type, _keyed)) => SharedVariable(receiver),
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
                && !Combinators.Contains(OriginalDeclaration(consumer)) && !IsOneOf(consumer, _generated.Switches(consumer.ContainingType))
                && !InAssemblyOf(consumer, package.Option))?.Syntax;

        private IEnumerable<IOperation> Bodies(IInvocationOperation call, OperationAnalysisContext analysis)
            => from argument in call.Arguments
               where argument.Parameter?.Type.TypeKind is TypeKind.Delegate
               from origin in SkipConversions(argument.Value) is IDelegateCreationOperation { Target: var target }
                   ? [target]
                   : host.Flow(argument, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(argument.Value)
               from body in origin switch {
                   IAnonymousFunctionOperation => [origin],
                   IMethodReferenceOperation { Method: { MethodKind: MethodKind.LocalFunction } local }
                       => Root(call).Descendants().Where(operation => operation is ILocalFunctionOperation { Symbol: var function } && IsSame(function, local)),
                   _ => [],
               }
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
                is IArgumentOperation { Parent: IInvocationOperation call }
            && _mutations.IsSuspension(call);

        // --- [READS]

        private bool IsValueRead(IOperation use) => ExplicitParent(use) is not IInvocationOperation call || _mutations.CellWritten(call) != use;

        private bool IsMutatedReceiver(IOperation reference)
            => Iterate(reference.Parent, static ancestor => ancestor is IConversionOperation ? ancestor.Parent : null).LastOrDefault() is IInvocationOperation call
                && _mutations.IsMutator(call.TargetMethod) && Receiver(call) is { } receiver && SkipConversions(receiver) == reference;

        private bool IsReadAfter(
            (IOperation Write, ISymbol Variable, IOperation? Receiver) write, IOperation callback, IInvocationOperation call, OperationAnalysisContext analysis)
            => ResultlessWork(call) is var work && Root(call).DescendantsAndSelf().Any(read
                => !callback.Syntax.Span.Contains(read.Syntax.Span) && work?.Span.Contains(read.Syntax.Span) is not false
                && !IsWriteOnly(read) && !IsMutatedReceiver(read) && !IsInside<INameOfOperation>(read)
                && (write.Receiver is null
                    ? IsSame(Storage(read), write.Variable)
                    : Variable(read) is ILocalSymbol { Type.IsValueType: false } or IParameterSymbol { Type.IsValueType: false })
                && IsValueRead(read) && RunsAfter(read, call, analysis)
                && (write.Receiver is not { } receiver || Origins(receiver, analysis).Overlaps(Origins(read, analysis))));

        private ImmutableHashSet<object> Origins(IOperation value, OperationAnalysisContext analysis)
            => [.. host.Flow(value, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(value).Append(value)
                .Select(static origin => Variable(SkipConversions(origin)) ?? (object)origin.Syntax)];

        private bool RunsAfter(IOperation read, IOperation call, OperationAnalysisContext analysis)
            => EnclosingFunctions(call).FirstOrDefault(function => EnclosingFunctions(read).Contains(function)) is var scope
            && OutermostFunction(call, scope) is var start && OutermostFunction(read, scope) is var end
            && host.Flow(end, analysis.GetControlFlowGraph(), analysis.CancellationToken).Before(end, operation => operation.Syntax == start.Syntax
                || (start is ILocalFunctionOperation { Symbol: var local } && IsSame(TargetSymbol(operation), local))).Nearest is { IsEmpty: false };

        // --- [STATE]

        private bool IsAtom(ITypeSymbol? type) => IsOneOf(type?.OriginalDefinition, package.Atoms);

        private bool IsInRecovery(IOperation read)
            => Iterate(read.Parent, static ancestor => ancestor.Parent).OfType<IArgumentOperation>().Any(argument => argument.Parent is IInvocationOperation call
                && argument.Value != Receiver(call)
                && (IsOneOf(call.TargetMethod, _recoveries)
                    || (IsOneOf(call.TargetMethod, package.Uses) && argument.Parameter?.Ordinal is 1)
                    || (IsOneOf(call.TargetMethod, _cleanups) && call.Arguments is [.., var last] && last == argument)));

        private bool IsReadInRecovery((IOperation Write, ISymbol Variable, IOperation? Receiver) write, IInvocationOperation call, CancellationToken token)
            => (IsAtom(write.Receiver is { } receiver ? SkipConversions(receiver).Type : write.Variable is IFieldSymbol or IPropertySymbol ? MemberType(write.Variable) : null)
                    && IsReadInRecovery(Root(call), write.Variable))
                || (write.Variable is IParameterSymbol { ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.Ordinary, ContainingType: var owner } method } parameter
                    && IsAtom(parameter.Type)
                    && (from invocation in Declarations<InvocationExpressionSyntax>(owner, token)
                        where (invocation.Expression switch {
                            SimpleNameSyntax name => name.Identifier.ValueText,
                            MemberAccessExpressionSyntax { Name: var name } => name.Identifier.ValueText,
                            _ => null,
                        }) is { } called && string.Equals(called, method.Name, StringComparison.Ordinal)
                        from caller in new[] { host.Operation(invocation, token) }.OfType<IInvocationOperation>()
                        where IsSame(caller.TargetMethod, method)
                        from argument in caller.Arguments
                        where IsSame(argument.Parameter, parameter) && Storage(SkipConversions(argument.Value)) is { } variable && IsReadInRecovery(Root(caller), variable)
                        select argument).Any());

        private bool IsReadInRecovery(IOperation root, ISymbol variable) => root.Descendants().Any(read => IsSame(Storage(read), variable) && IsInRecovery(read));

        private bool IsStateOfType(ISymbol variable, OperationAnalysisContext analysis)
            => variable is IFieldSymbol field && (field.DeclaredAccessibility is not Accessibility.Private
                || Declarations<IdentifierNameSyntax>(field.ContainingType, analysis.CancellationToken).Any(name
                    => string.Equals(name.Identifier.ValueText, field.Name, StringComparison.Ordinal)
                    && host.Model(name.SyntaxTree) is var model && IsSame(model.GetSymbolInfo(name, analysis.CancellationToken).Symbol, field)
                    && model.GetEnclosingSymbol(name.SpanStart, analysis.CancellationToken) is { } reader
                    && !IsSame(AssociatedMember(EnclosingMember(reader)), AssociatedMember(EnclosingMember(analysis.ContainingSymbol)))));

        private static IEnumerable<T> Declarations<T>(INamedTypeSymbol type, CancellationToken token) where T : SyntaxNode
            => type.DeclaringSyntaxReferences.SelectMany(declaration => declaration.GetSyntax(token).DescendantNodes()).OfType<T>();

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
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MutableStateRule() : CompilationStartAnalyzer(Descriptors.MutableState) {
    private const string InitOnly = "`init`, `readonly`, or `required` `{ get; init; }`, and implement a host interface setter explicitly";

    private const string ImmutableCollection = "an `init` accessor and expose an immutable collection";

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        Collections collections = host.Table(static start => new Collections(start));
        return [
            new AnalyzerAction.Symbol([SymbolKind.Property, SymbolKind.Field, SymbolKind.Event, SymbolKind.NamedType], (symbol, analysis)
                => IsInSource(symbol) && MutableMember(symbol, collections, analysis.CancellationToken) is (var holder, var scope, var remedy)
                    ? [Diagnostic.Create(Descriptors.MutableState, symbol.Locations.FirstOrDefault(), holder, scope, remedy)]
                    : []),
        ];
    }

    private static (string Holder, string Scope, string Remedy)? MutableMember(ISymbol member, Collections collections, CancellationToken token)
        => member switch {
            IFieldSymbol { IsStatic: true, IsReadOnly: false, IsConst: false, IsImplicitlyDeclared: false } when !IsExternallyVisible(member)
                => (member.Name, "static", collections.StaticRemedy),
            IEventSymbol { IsStatic: true, AddMethod.IsImplicitlyDeclared: true } or IPropertySymbol { IsStatic: true, IsAbstract: false, SetMethod.IsInitOnly: false }
                => (member.Name, "static", collections.StaticRemedy),
            IPropertySymbol {
                IsStatic: false, IsOverride: false, IsImplicitlyDeclared: false,
                ExplicitInterfaceImplementations.IsEmpty: true, SetMethod: { IsInitOnly: false } setter, ContainingType: var type,
            } property when HoldsState(type)
                && !(type.TypeKind is TypeKind.Class && (setter.DeclaredAccessibility, type) is (Accessibility.Private, _)
                    or (Accessibility.Internal, { BaseType.SpecialType: not SpecialType.System_Object } or { Interfaces.IsEmpty: false }))
                => (type.Name, "instance", IsExternallyVisible(property) && collections.IsMutable(property.Type) ? ImmutableCollection : InitOnly),
            IFieldSymbol { IsStatic: false, IsReadOnly: false, IsConst: false, IsImplicitlyDeclared: false, ContainingType: var type } field
                when HoldsState(type) && !IsExternallyVisible(field) && (field.IsRequired || type.IsRecord || field.DeclaredAccessibility is not Accessibility.Private)
                => (type.Name, "instance", InitOnly),
            INamedTypeSymbol { IsRecord: true, IsValueType: true, IsReadOnly: false } record
                when record.InstanceConstructors.Any(constructor => !constructor.Parameters.IsEmpty
                    && constructor.DeclaringSyntaxReferences.Any(declaration => declaration.GetSyntax(token) is RecordDeclarationSyntax))
                => (record.Name, "instance", InitOnly),
            _ => null,
        };

    private static bool HoldsState(INamedTypeSymbol type) => type is { TypeKind: TypeKind.Class or TypeKind.Struct, IsRefLikeType: false };

    // --- [TABLES]

    private sealed class Collections(CompilationStart host) {
        internal string StaticRemedy { get; } = host.Table(static start => new LanguageExtSymbols(start)).Atoms.IsEmpty
            ? "`static readonly` immutable values, or return next state from each operation"
            : "`static readonly` immutable values, return next state from each operation, or share an `Atom` its owner creates once";

        private readonly ImmutableArray<INamedTypeSymbol> _collections = [
            .. new[] { typeof(System.Collections.ICollection), typeof(ICollection<>) }.Select(host.Type).OfType<INamedTypeSymbol>(),
        ];
        private readonly ImmutableArray<INamedTypeSymbol> _immutable = [
            .. new[] { typeof(IImmutableList<>), typeof(IImmutableSet<>), typeof(IImmutableQueue<>), typeof(IImmutableStack<>), typeof(IImmutableDictionary<,>) }
                .Select(host.Type).OfType<INamedTypeSymbol>(),
            .. host.Members("T:System.Collections.Frozen.FrozenSet`1", "T:System.Collections.Frozen.FrozenDictionary`2").OfType<INamedTypeSymbol>(),
        ];

        internal bool IsMutable(ITypeSymbol type)
            => (type is INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T, TypeArguments: [var value] } ? value : type) is var collection
            && collection.AllInterfaces.Prepend(collection).ToImmutableArray() is var contracts
            && contracts.Any(contract => IsOneOf(contract, _collections)) && !contracts.Any(contract => IsOneOf(contract, _immutable));
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class EventReplacementRule() : CompilationStartAnalyzer(Descriptors.EventReplacement) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [
            new AnalyzerAction.Operation([OperationKind.SimpleAssignment], static (operation, analysis)
                => operation is ISimpleAssignmentOperation {
                    Target: IEventReferenceOperation { Event: var raised, Instance: null or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } } target,
                    Value: var value,
                }
                && SkipConversions(value) is var assigned && !IsNullConstant(assigned) && assigned is not IDefaultValueOperation
                && !(assigned is IDelegateCreationOperation { Target: IAnonymousFunctionOperation { Body: var body } } && body.Descendants().All(static step => step.IsImplicit))
                && analysis.ContainingSymbol is not IMethodSymbol { MethodKind: MethodKind.Constructor or MethodKind.StaticConstructor }
                && !Root(operation).Descendants().Any(other => other != target && other is IEventReferenceOperation { Event: var read } && IsSame(read, raised))
                    ? [Diagnostic.Create(Descriptors.EventReplacement, operation.Syntax.GetLocation(), raised.Name)]
                    : []),
        ];
}
