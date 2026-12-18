using System.Collections.Concurrent;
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
        Callbacks callbacks = host.Table(static held => new Callbacks(held));
        return [
            new AnalyzerAction.SymbolStart(scope => {
                ConcurrentQueue<(Location Site, ISymbol Held, ISymbol Writer)> passed = new();
                scope.RegisterOperationAction(callbacks.Read, OperationKind.FieldReference);
                scope.RegisterOperationAction(analysis => callbacks.Call(passed, analysis), OperationKind.Invocation);
                scope.RegisterSymbolEndAction(end => callbacks.Close(passed, end));
            }),
            new AnalyzerAction.SyntaxNode([SyntaxKind.QueryExpression], (node, analysis) => {
                foreach ((IInvocationOperation call, IRangeVariableSymbol range) in callbacks
                    .Ranged((QueryExpressionSyntax)node, analysis.SemanticModel, analysis.CancellationToken))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.CapturedWrite, call.Syntax.GetLocation(), range.Name));
            }),
            new AnalyzerAction.MemberReference(callbacks.Loops, (found, analysis) => {
                if (found is not IInvocationOperation call) return;
                foreach ((IOperation write, ISymbol held) in callbacks.Raced(call, analysis))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.ParallelWrite, write.Syntax.GetLocation(), held.Name, call.TargetMethod.Name));
            }),
        ];
    }

    private static bool Calling(IMethodSymbol method) => method.Parameters.Any(static parameter => parameter.Type.TypeKind is TypeKind.Delegate);

    private static IEnumerable<IOperation> Functions(IOperation operation)
        => Iterate(operation.Parent, static held => held.Parent).Where(static held => held is IAnonymousFunctionOperation or ILocalFunctionOperation);

    private static IOperation Anchor(IOperation operation, IOperation? scope)
        => Iterate(operation, static held => held.Parent).TakeWhile(held
            => held != scope).LastOrDefault(static held => held is IAnonymousFunctionOperation or ILocalFunctionOperation)
            ?? operation;

    private static IMethodSymbol? Function(IOperation operation)
        => operation switch {
            IAnonymousFunctionOperation function => function.Symbol,
            ILocalFunctionOperation function => function.Symbol,
            _ => null,
        };

    private static ISymbol? Cell(IOperation operation)
        => Variable(operation) ?? operation switch {
            IFieldReferenceOperation reference => reference.Field,
            IPropertyReferenceOperation { Property: { ContainingType.IsAnonymousType: true } carried } => carried,
            _ => null,
        };

    private static IEnumerable<(IOperation Write, ISymbol Held, IOperation? Receiver)> Collected(IOperation write, IOperation receiver)
        => Iterate(SkipConversions(receiver), static held => held is IConversionOperation { OperatorMethod: null } conversion ? conversion.Operand : null).Last() switch {
            IFieldReferenceOperation { Field: { IsReadOnly: true } field, Instance: null or IInstanceReferenceOperation } => [(write, field, null)],
            var held when Variable(held) is { } variable => [(write, variable, receiver)],
            _ => [],
        };

    // --- [TABLES]

    private sealed class Callbacks(CompilationStart host) {
        private static readonly ImmutableArray<string> s_names = [
            "Iter", "IfSome", "IfSucc", "IfFail", "IfNone", "Do", "ForEach", "Traverse", "TraverseM", "Map", "Select", "Bind", "SelectMany", "Filter", "Where", "Choose", "Fold",
            "Match",
        ];

        private readonly Mutations _mutations = host.Table(static held => new Mutations(held));

        private readonly LanguageExtSymbols _package = host.Table(static held => new LanguageExtSymbols(held));

        private readonly ImmutableArray<ISymbol> _counters = host.Members(
            $"O:{typeof(Interlocked).FullName}.{nameof(Interlocked.Increment)}", $"O:{typeof(Interlocked).FullName}.{nameof(Interlocked.Decrement)}");

        private readonly ConcurrentDictionary<ISymbol, ConcurrentDictionary<ISymbol, byte>> _readers = new(SymbolEqualityComparer.Default);

        private readonly ConcurrentDictionary<ISymbol, byte> _recovered = new(SymbolEqualityComparer.Default);

        private readonly ThinktectureSymbols _generated = host.Table(static held => new ThinktectureSymbols(held));

        private ImmutableArray<IMethodSymbol> Recoveries => field.IsDefault ? field = _package.Methods("Catch", "catch", "MapFail", "IfFail", "Finally") : field;

        private readonly ImmutableHashSet<ISymbol> _combinators = [
            with(SymbolEqualityComparer.Default),
            .. host.Table(static held => new LanguageExtSymbols(held)).Methods(s_names)
                .Concat(host.Members(
                    $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Select)}", $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.SelectMany)}",
                    $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Where)}", $"O:{typeof(List<>).FullName}.{nameof(List<>.ForEach)}",
                    $"O:{typeof(Array).FullName}.{nameof(Array.ForEach)}").OfType<IMethodSymbol>())
                .Where(Calling).Select(OriginalDeclaration),
        ];

        private readonly ImmutableArray<ISymbol> _degrees = host.Members($"P:{typeof(ParallelOptions).FullName}.{nameof(ParallelOptions.MaxDegreeOfParallelism)}");

        private readonly ImmutableArray<ISymbol> _gates = [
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

        private readonly ImmutableArray<ISymbol> _inserting = [
            .. new[] { typeof(Dictionary<,>), typeof(SortedDictionary<,>), typeof(SortedList<,>) }.Select(host.Type).OfType<ISymbol>(),
            .. host.Members("T:System.Collections.Generic.OrderedDictionary`2"),
        ];

        private readonly INamedTypeSymbol? _random = host.Type("T:System.Random");

        private readonly INamedTypeSymbol? _threaded = host.Type(typeof(ThreadStaticAttribute));

        internal ImmutableArray<ISymbol> Loops { get; } = [
            .. host.Members(
                $"O:{typeof(Parallel).FullName}.{nameof(Parallel.For)}", $"O:{typeof(Parallel).FullName}.{nameof(Parallel.ForEach)}",
                $"O:{typeof(Parallel).FullName}.ForEachAsync", "O:Grasshopper2.Parallel.ParallelBudget.For", "O:Rhino.Geometry.Mesh.CreateFromIsosurface"),
            .. (host.Type(typeof(ParallelEnumerable))?.GetMembers() ?? []).OfType<IMethodSymbol>()
                .Where(static method => Calling(method) && method.Name is not nameof(ParallelEnumerable.Aggregate)),
        ];

        // --- [QUERIES]

        internal IEnumerable<(IInvocationOperation Call, IRangeVariableSymbol Range)> Ranged(QueryExpressionSyntax query, SemanticModel model, CancellationToken token)
            => query.DescendantNodes(node => node == query || node is not QueryExpressionSyntax).OfType<InvocationExpressionSyntax>()
                .Select(invocation => model.GetOperation(invocation, token) is IInvocationOperation call && _mutations.Mutates(call.TargetMethod)
                    && !Functions(call).Any(function => query.Span.Contains(function.Syntax.Span) && !function.IsImplicit && !Suspended(function))
                    && Receiver(call) is { } receiver && model.GetSymbolInfo(receiver.Syntax, token).Symbol is IRangeVariableSymbol range
                    && invocation.FirstAncestorOrSelf<QueryClauseSyntax>() is { } clause && query.DescendantNodes().OfType<IdentifierNameSyntax>()
                        .Where(name => SymbolEqualityComparer.Default.Equals(model.GetSymbolInfo(name, token).Symbol, range))
                        .Select(name => model.GetOperation(name, token)).OfType<IOperation>().ToImmutableArray() is var uses
                    && uses.Any(use => use.Syntax.SpanStart >= clause.Span.End && ReadsValue(use) && !Rewritten(use))
                    && !(Atomic(SkipConversions(receiver).Type) && uses.Any(Recovers))
                        ? (Call: call, Range: range)
                        : default((IInvocationOperation Call, IRangeVariableSymbol Range)?))
                .OfType<(IInvocationOperation Call, IRangeVariableSymbol Range)>();

        internal void Read(OperationAnalysisContext analysis) {
            if (analysis.Operation is IFieldReferenceOperation { Field: { DeclaredAccessibility: Accessibility.Private, OriginalDefinition: var field } } && IsInSource(field))
                _readers.GetOrAdd(field, static _ => new(SymbolEqualityComparer.Default)).TryAdd(AssociatedMember(EnclosingMember(analysis.ContainingSymbol)), 0);
        }

        internal void Call(ConcurrentQueue<(Location Site, ISymbol Held, ISymbol Writer)> passed, OperationAnalysisContext analysis) {
            if (analysis.Operation is not IInvocationOperation { TargetMethod: var method } call) return;
            foreach (IParameterSymbol journal in Recovered(call, analysis.ContainingSymbol)) _recovered.TryAdd(journal, 0);
            if (!_combinators.Contains(OriginalDeclaration(method)) && !IsOneOf(method, _generated.Switches(method.ContainingType))) return;
            foreach ((IOperation write, ISymbol held) in Passed(call, analysis))
                passed.Enqueue((write.Syntax.GetLocation(), held, AssociatedMember(EnclosingMember(analysis.ContainingSymbol))));
        }

        internal void Close(ConcurrentQueue<(Location Site, ISymbol Held, ISymbol Writer)> passed, SymbolAnalysisContext end) {
            foreach ((Location site, ISymbol held, _) in passed.Where(row => !_recovered.ContainsKey(row.Held.OriginalDefinition) && !Stateful(row.Held, row.Writer)))
                end.ReportDiagnostic(Diagnostic.Create(Descriptors.CapturedWrite, site, held.Name));
        }

        private IEnumerable<(IOperation Write, ISymbol Held)> Passed(IInvocationOperation call, OperationAnalysisContext analysis)
            => (from argument in call.Arguments
                where argument.Parameter?.Type.TypeKind is TypeKind.Delegate
                from callback in Bodies(argument, call, analysis)
                from written in Writes(callback).GroupBy(static row => row.Held, SymbolEqualityComparer.Default).Select(static rows => rows.First())
                where Read(written, callback, call, analysis) && !Journaled(written, call) && !Membered(written.Held, callback, call, analysis)
                select (written.Write, written.Held))
                .GroupBy(static row => row.Held, SymbolEqualityComparer.Default).Select(static rows => rows.OrderBy(static row => row.Write.Syntax.SpanStart).First());

        // --- [PARALLEL]

        internal IEnumerable<(IOperation Write, ISymbol Held)> Raced(IInvocationOperation call, OperationAnalysisContext analysis)
            => call.Descendants().Any(Serial)
                ? []
                : (from argument in call.Arguments
                   where argument.Parameter?.Type.TypeKind is TypeKind.Delegate
                   from callback in Bodies(argument, call, analysis)
                   where !callback.Descendants().OfType<IInvocationOperation>().Any(Gated)
                   from write in callback.Descendants()
                   where !Iterate(write.Parent, static held => held.Parent).TakeWhile(held => held != callback)
                       .Any(held => held is ILockOperation || (held is IInvocationOperation { TargetMethod: var inner } && IsOneOf(inner, Loops)))
                   from held in new[] { Combined(write) ?? Drawn(write, analysis) }.OfType<ISymbol>()
                   where FindAttribute(held, _threaded) is null && !ContainingSymbols(held).Any(scope => IsSame(scope, Function(callback)))
                   select (Write: write, Held: held))
                    .GroupBy(static row => row.Held, SymbolEqualityComparer.Default).Select(static rows => rows.First());

        private bool Serial(IOperation operation)
            => operation is ISimpleAssignmentOperation { Target: IPropertyReferenceOperation { Property: var degree }, Value.ConstantValue: { HasValue: true, Value: 1 } }
            && IsOneOf(degree, _degrees);

        private bool Gated(IInvocationOperation call) => IsOneOf(call.TargetMethod.ContainingType, _gates) || IsOneOf(call.Instance?.Type, _gates);

        private ISymbol? Combined(IOperation held)
            => held switch {
                IIncrementOrDecrementOperation { Target: var target } => Shared(target),
                ICompoundAssignmentOperation { Target: var target } => Shared(target),
                ISimpleAssignmentOperation { Target: var target, Value: var value }
                    when Shared(target) is { } cell && value.DescendantsAndSelf().Any(read => IsSame(Shared(read), cell)) => cell,
                IInvocationOperation { TargetMethod: var method } call
                    when _mutations.Mutates(method) && Receiver(call) is { } receiver
                        && BaseTypesAndSelf(SkipConversions(receiver).Type).Any(type => IsOneOf(type, _unsynchronized)) => Shared(receiver),
                IPropertyReferenceOperation { Property.IsIndexer: true, Instance: { } receiver }
                    when IsWrite(held) && BaseTypesAndSelf(SkipConversions(receiver).Type).Any(type => IsOneOf(type, _inserting)) => Shared(receiver),
                _ => null,
            };

        private ISymbol? Drawn(IOperation held, OperationAnalysisContext analysis)
            => held is IInvocationOperation { Instance: { } engine } && IsSame(SkipConversions(engine).Type, _random)
            && host.Flow(engine, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(engine) is { IsEmpty: false } origins
            && origins.All(static origin => origin is IObjectCreationOperation)
                ? Shared(engine)
                : null;

        private static ISymbol? Shared(IOperation target)
            => SkipConversions(target) switch {
                IFieldReferenceOperation { Instance: null or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }, Field: var field } => field,
                IPropertyReferenceOperation {
                    Instance: null or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }, Property: { IsIndexer: false } property,
                } => property,
                var held => Variable(held),
            };

        // --- [CALLBACKS]

        private IEnumerable<IOperation> Bodies(IArgumentOperation argument, IInvocationOperation call, OperationAnalysisContext analysis)
            => (SkipConversions(argument.Value) is IDelegateCreationOperation { Target: var target }
                ? [target] : host.Flow(argument, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(argument.Value))
                .SelectMany(origin => origin switch {
                    IAnonymousFunctionOperation => [origin],
                    IMethodReferenceOperation { Method: { MethodKind: MethodKind.LocalFunction } local }
                        => Root(call).Descendants().Where(held => held is ILocalFunctionOperation function && IsSame(function.Symbol, local)),
                    _ => [],
                });

        private IEnumerable<(IOperation Write, ISymbol Held, IOperation? Receiver)> Writes(IOperation callback)
            => from held in callback.Descendants()
               where Owner(held) == callback && !Counts(held, callback)
               from write in Changed(held)
               where !ContainingSymbols(write.Held).Any(scope => IsSame(scope, Function(callback)))
               select write;

        private bool Counts(IOperation write, IOperation callback)
            => (write is IIncrementOrDecrementOperation or ICompoundAssignmentOperation { Value.ConstantValue.HasValue: true }
                || (write is IArgumentOperation { Parent: IInvocationOperation { TargetMethod: var step } } && IsOneOf(step, _counters)))
            && !Iterate(write, static held => held.Parent).TakeWhile(held => held != callback).Any(IsConditionallyEvaluated)
            && !callback.Descendants().TakeWhile(held => held != write)
                .Any(held => held is IReturnOperation or IBranchOperation && !held.Syntax.Span.Contains(write.Syntax.Span) && ContainingBody(held) == ContainingBody(write));

        private IEnumerable<(IOperation Write, ISymbol Held, IOperation? Receiver)> Changed(IOperation held)
            => held switch {
                IInvocationOperation call when _mutations.Mutates(call.TargetMethod) && Receiver(call) is { } receiver => Collected(held, receiver),
                IArrayElementReferenceOperation { ArrayReference: var receiver } when IsWrite(held) => Collected(held, receiver),
                IPropertyReferenceOperation { Instance: { } receiver, Property: var property } when IsWrite(held) && _mutations.Mutates(property) => Collected(held, receiver),
                IVariableDeclaratorOperation => [],
                _ => AssignedVariables(held).Select(variable => (held, variable, (IOperation?)null)),
            };

        private bool ReadsValue(IOperation use) => ExplicitParent(use) is not IInvocationOperation call || _mutations.Mutated(call) != use;

        private bool Read((IOperation Write, ISymbol Held, IOperation? Receiver) written, IOperation callback, IInvocationOperation call, OperationAnalysisContext analysis)
            => Root(call).DescendantsAndSelf().Any(held
                => !callback.Syntax.Span.Contains(held.Syntax.Span) && !IsWriteOnly(held) && !Rewritten(held) && !IsInside<INameOfOperation>(held)
                && (written.Receiver is null
                    ? IsSame(Cell(held), written.Held)
                    : Variable(held) is ILocalSymbol { Type.IsValueType: false } or IParameterSymbol { Type.IsValueType: false })
                && ReadsValue(held) && Follows(held, call, analysis) && (written.Receiver is not { } receiver || Aliased(receiver, held, analysis)));

        private bool Rewritten(IOperation? reference)
            => Iterate(reference?.Parent, static held => held is IConversionOperation ? held.Parent : null).LastOrDefault() is IInvocationOperation call
                && _mutations.Mutates(call.TargetMethod) && Receiver(call) is { } receiver && SkipConversions(receiver) == reference;

        private bool Journaled((IOperation Write, ISymbol Held, IOperation? Receiver) written, IInvocationOperation call)
            => Atomic(written.Receiver is { } receiver ? SkipConversions(receiver).Type : written.Held is IFieldSymbol or IPropertySymbol ? MemberType(written.Held) : null)
            && Recovering(Root(call), written.Held);

        private IEnumerable<IParameterSymbol> Recovered(IInvocationOperation call, ISymbol caller)
            => call.TargetMethod is { MethodKind: MethodKind.Ordinary, ContainingType: var owner }
                ? call.Arguments.Where(argument => Atomic(argument.Parameter?.Type) && ContainingSymbols(caller).Any(held => IsSame(held, owner))
                    && Cell(SkipConversions(argument.Value)) is { } passed && Recovering(Root(call), passed))
                    .Select(static argument => argument.Parameter?.OriginalDefinition).OfType<IParameterSymbol>()
                : [];

        private bool Atomic(ITypeSymbol? type) => IsOneOf(type?.OriginalDefinition, _package.Atoms);

        private bool Recovering(IOperation root, ISymbol cell) => root.Descendants().Any(held => IsSame(Cell(held), cell) && Recovers(held));

        private bool Recovers(IOperation read)
            => Iterate(read.Parent, static held => held.Parent).OfType<IArgumentOperation>().Any(argument => argument.Parent is IInvocationOperation call
                && argument.Value != Receiver(call)
                && (IsOneOf(call.TargetMethod, Recoveries)
                    || (IsOneOf(call.TargetMethod, _package.Uses) && argument.Parameter?.Ordinal is 1)
                    || (IsOneOf(call.TargetMethod, host.Releases) && call.Arguments is [.., var last] && last == argument)));

        private bool Stateful(ISymbol held, ISymbol writer)
            => held is IFieldSymbol field && (field.DeclaredAccessibility is not Accessibility.Private
                || (_readers.TryGetValue(field.OriginalDefinition, out ConcurrentDictionary<ISymbol, byte>? readers) && readers.Keys.Any(reader => !IsSame(reader, writer))));

        private bool Membered(ISymbol held, IOperation callback, IInvocationOperation call, OperationAnalysisContext analysis)
            => held is ILocalSymbol { Type: INamedTypeSymbol { OriginalDefinition: var cell } } && IsOneOf(cell, _package.Atoms)
            && Root(call).Descendants().OfType<IReturnOperation>().Any(exit => Parts(exit.ReturnedValue).Select(part => Reach(part, analysis)).ToImmutableArray() is var reaches
                && reaches.Any(reach => Covers(reach, callback))
                && Root(call).Descendants().Any(read => IsSame(Cell(read), held) && !callback.Syntax.Span.Contains(read.Syntax.Span)
                    && reaches.Any(reach => Covers(reach, read) && !Covers(reach, callback))));

        private ImmutableArray<SyntaxNode> Reach(IOperation part, OperationAnalysisContext analysis)
            => [.. TraverseBreadthFirst([part], held => held.DescendantsAndSelf().OfType<ILocalReferenceOperation>()
                    .SelectMany(local => host.Flow(local, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(local)))
                .Select(static held => held.Syntax)];

        private static IEnumerable<IOperation> Parts(IOperation? returned)
            => (returned is null ? null : SkipConversions(returned)) switch {
                IObjectCreationOperation made => [.. made.Arguments.Select(static argument => argument.Value), .. Assignments(made.Initializer?.Initializers ?? [])],
                IWithOperation copied => Assignments(copied.Initializer.Initializers),
                IAnonymousObjectCreationOperation made => Assignments(made.Initializers),
                _ => [],
            };

        private static IEnumerable<IOperation> Assignments(ImmutableArray<IOperation> initializers)
            => initializers.Select(static member => member is IAssignmentOperation { Value: var value } ? value : member);

        private static bool Covers(ImmutableArray<SyntaxNode> reach, IOperation held) => reach.Any(node => node.SyntaxTree == held.Syntax.SyntaxTree && node.Span.Contains(held.Syntax.Span));

        private bool Aliased(IOperation receiver, IOperation read, OperationAnalysisContext analysis) => ReachingDefinitions(receiver, analysis).Overlaps(ReachingDefinitions(read, analysis));

        private ImmutableHashSet<object> ReachingDefinitions(IOperation value, OperationAnalysisContext analysis)
            => [.. host.Flow(value, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(value).Append(value).Select(static origin
                => Variable(SkipConversions(origin)) ?? (object)origin.Syntax)];

        private bool Follows(IOperation read, IOperation call, OperationAnalysisContext analysis)
            => Functions(call).FirstOrDefault(function => Functions(read).Contains(function)) is var scope
            && Anchor(call, scope) is var start && Anchor(read, scope) is var end
            && host.Flow(end, analysis.GetControlFlowGraph(), analysis.CancellationToken).Before(end, held => held.Syntax == start.Syntax
                || (start is ILocalFunctionOperation { Symbol: var local } && TargetSymbol(held) is { } target && IsSame(target, local))).Nearest is { IsEmpty: false };

        private IOperation? Owner(IOperation operation) => Functions(operation).FirstOrDefault(function => !Suspended(function));

        private bool Suspended(IOperation function)
            => Iterate(function.Parent, static held => held.Parent).FirstOrDefault(static held => held is not (IDelegateCreationOperation or IConversionOperation))
                is IArgumentOperation { Parent: IInvocationOperation call }
            && _mutations.Suspended(call);
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MutableStateRule() : CompilationStartAnalyzer(Descriptors.MutableState) {
    private const string Built = "`init`, `readonly`, or `required` `{ get; init; }`, and implement a host interface setter explicitly";

    private const string Collection = "an `init` accessor and expose an immutable collection";

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        Collections collections = host.Table(static held => new Collections(held));
        return [
            new AnalyzerAction.Symbol([SymbolKind.Property, SymbolKind.Field, SymbolKind.Event, SymbolKind.NamedType], (symbol, analysis) => {
                if (IsInSource(symbol) && Changed(symbol, collections, analysis.CancellationToken) is (var holder, var scope, var remedy))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.MutableState, symbol.Locations.FirstOrDefault(), holder, scope, remedy));
            }),
        ];
    }

    private static (string Holder, string Scope, string Remedy)? Changed(ISymbol member, Collections collections, CancellationToken token)
        => member switch {
            IFieldSymbol { IsStatic: true, IsReadOnly: false, IsConst: false, IsImplicitlyDeclared: false } field when !IsExternallyVisible(field) => (field.Name, "static", collections.Static),
            IEventSymbol { IsStatic: true, AddMethod.IsImplicitlyDeclared: true } notification => (notification.Name, "static", collections.Static),
            IPropertySymbol { IsStatic: true, IsAbstract: false, SetMethod.IsInitOnly: false } property => (property.Name, "static", collections.Static),
            IPropertySymbol {
                IsStatic: false, IsOverride: false, IsImplicitlyDeclared: false,
                ExplicitInterfaceImplementations.IsEmpty: true, SetMethod: { IsInitOnly: false } setter, ContainingType: var type,
            } property when Owner(type) && !Hidden(setter, type)
                => (type.Name, "instance", IsExternallyVisible(property) && collections.Mutable(property.Type) ? Collection : Built),
            IFieldSymbol { IsStatic: false, IsReadOnly: false, IsConst: false, IsImplicitlyDeclared: false, ContainingType: var type } field
                when Owner(type) && !IsExternallyVisible(field)
                && (field.IsRequired
                    ? field.DeclaringSyntaxReferences.All(held => held.GetSyntax(token) is VariableDeclaratorSyntax { Parent: VariableDeclarationSyntax { Variables.Count: 1 } })
                    : type.IsRecord || field.DeclaredAccessibility is not Accessibility.Private) => (type.Name, "instance", Built),
            INamedTypeSymbol { IsRecord: true, IsValueType: true, IsReadOnly: false } record
                when record.InstanceConstructors.Any(constructor => !constructor.Parameters.IsEmpty
                    && constructor.DeclaringSyntaxReferences.Any(held => held.GetSyntax(token) is RecordDeclarationSyntax))
                => (record.Name, "instance", Built),
            _ => null,
        };

    private static bool Owner(INamedTypeSymbol type) => type is { TypeKind: TypeKind.Class or TypeKind.Struct, IsRefLikeType: false };

    private static bool Hidden(IMethodSymbol setter, INamedTypeSymbol type)
        => (setter.DeclaredAccessibility, type) switch {
            (Accessibility.Private, { TypeKind: TypeKind.Class }) => true,
            (Accessibility.Internal, { TypeKind: TypeKind.Class, BaseType.SpecialType: not SpecialType.System_Object }) => true,
            (Accessibility.Internal, { TypeKind: TypeKind.Class, Interfaces.IsEmpty: false }) => true,
            _ => false,
        };

    // --- [TABLES]

    private sealed class Collections(CompilationStart host) {
        internal string Static { get; } = host.Table(static held => new LanguageExtSymbols(held)).Atoms.IsEmpty
            ? "`static readonly` immutable values, or return next state from each operation"
            : "`static readonly` immutable values, return next state from each operation, or share an `Atom` its owner creates once";

        private readonly ImmutableArray<INamedTypeSymbol> _collections = [
            .. new[] { typeof(System.Collections.ICollection), typeof(ICollection<>) }.Select(host.Type).OfType<INamedTypeSymbol>(),
        ];
        private readonly ImmutableArray<INamedTypeSymbol> _immutable = [
            .. new[] { typeof(IImmutableList<>), typeof(IImmutableSet<>), typeof(IImmutableQueue<>), typeof(IImmutableStack<>), typeof(IImmutableDictionary<,>) }
                .Select(host.Type).OfType<INamedTypeSymbol>(),
        ];

        internal bool Mutable(ITypeSymbol type)
            => (type is INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T, TypeArguments: [var held] } ? held : type) is var stored
            && (IsOneOf(stored, _collections) || stored.AllInterfaces.Any(face => IsOneOf(face, _collections)))
            && !IsOneOf(stored, _immutable) && !stored.AllInterfaces.Any(face => IsOneOf(face, _immutable));
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class EventReplacementRule() : CompilationStartAnalyzer(Descriptors.EventReplacement) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [
            new AnalyzerAction.Operation([OperationKind.SimpleAssignment], (found, analysis) => {
                if (found is ISimpleAssignmentOperation {
                        Target: IEventReferenceOperation { Event: var raised, Instance: null or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } } target,
                        Value: var value,
                    }
                    && SkipConversions(value) is IDelegateCreationOperation { Target: var handler }
                    && !(handler is IAnonymousFunctionOperation { Body: var body } && body.Descendants().All(static step => step.IsImplicit))
                    && analysis.ContainingSymbol is not IMethodSymbol { MethodKind: MethodKind.Constructor or MethodKind.StaticConstructor }
                    && !Root(found).Descendants().Any(held => held != target && held is IEventReferenceOperation { Event: var other } && IsSame(other, raised)))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.EventReplacement, found.Syntax.GetLocation(), raised.Name));
            }),
        ];
}
