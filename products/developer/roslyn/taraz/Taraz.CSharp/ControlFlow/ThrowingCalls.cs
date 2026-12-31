using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Collections.ObjectModel;
using System.Text;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.LanguageExt;
using Taraz.CSharp.Numerics;
using Taraz.CSharp.Semantics;
using Taraz.CSharp.State;

namespace Taraz.CSharp.ControlFlow;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TrySiblingRule() : CompilationStartAnalyzer(Descriptors.TrySibling, Descriptors.TrySiblingAcross) {
    private sealed class ThrowingCalls(CompilationStart host, ImmutableArray<INamedTypeSymbol> persistentMaps)
        : ScopeAnalyzer<(SyntaxReference Site, string Sibling), CompilationAnalysisContext> {
        private readonly INamedTypeSymbol? _binaryPrimitives = host.Type("T:System.Buffers.Binary.BinaryPrimitives");
        private readonly INamedTypeSymbol? _parsable = host.Type("T:System.IParsable`1");
        private readonly NumericTypes _numbers = NumericTypes.For(host);
        private readonly Mutations _mutations = Mutations.For(host);

        private readonly ImmutableArray<INamedTypeSymbol> _maps = [
            .. new[] {
                typeof(Dictionary<,>), typeof(IDictionary<,>), typeof(IReadOnlyDictionary<,>), typeof(SortedDictionary<,>), typeof(SortedList<,>),
                typeof(ReadOnlyDictionary<,>), typeof(ConcurrentDictionary<,>), typeof(ImmutableDictionary<,>), typeof(IImmutableDictionary<,>),
                typeof(ImmutableSortedDictionary<,>),
            }.Select(host.Type).OfType<INamedTypeSymbol>(),
            .. host.Members("T:System.Collections.Frozen.FrozenDictionary`2").OfType<INamedTypeSymbol>(),
            .. persistentMaps,
        ];

        private readonly ImmutableArray<ISymbol> _collectionClears = host.Members($"O:{typeof(ICollection<>).FullName}.{nameof(ICollection<>.Clear)}");

        private readonly ImmutableArray<ISymbol> _listings = host.Members([
            "O:System.IO.Directory.EnumerateDirectories", "O:System.IO.Directory.EnumerateFiles", "O:System.IO.Directory.EnumerateFileSystemEntries",
            "O:System.IO.Directory.GetDirectories", "O:System.IO.Directory.GetFiles", "O:System.IO.Directory.GetFileSystemEntries",
            .. new[] {
                nameof(DirectoryInfo.EnumerateDirectories), nameof(DirectoryInfo.EnumerateFiles), nameof(DirectoryInfo.EnumerateFileSystemInfos),
                nameof(DirectoryInfo.GetDirectories), nameof(DirectoryInfo.GetFiles), nameof(DirectoryInfo.GetFileSystemInfos),
            }.Select(static name => $"O:{typeof(DirectoryInfo).FullName}.{name}"),
        ]);

        private readonly ImmutableArray<ISymbol> _entryNames = host.Members(
            $"P:{typeof(FileSystemInfo).FullName}.{nameof(FileSystemInfo.Name)}", $"P:{typeof(FileSystemInfo).FullName}.{nameof(FileSystemInfo.FullName)}",
            $"P:{typeof(FileSystemInfo).FullName}.{nameof(FileSystemInfo.Extension)}", $"P:{typeof(FileInfo).FullName}.{nameof(FileInfo.Name)}",
            $"P:{typeof(DirectoryInfo).FullName}.{nameof(DirectoryInfo.Name)}");

        private readonly ImmutableArray<ISymbol> _textTypes = [
            .. new[] { typeof(Path), typeof(string), typeof(MemoryExtensions), typeof(ReadOnlySpan<>) }.Select(host.Type).OfType<ISymbol>(),
        ];

        private readonly ConcurrentDictionary<IMethodSymbol, IMethodSymbol?> _siblings = new(SymbolEqualityComparer.Default);
        private readonly ConcurrentDictionary<IMethodSymbol, IMethodSymbol?> _forwardedSiblings = new(SymbolEqualityComparer.Default);

        internal override ImmutableArray<OperationKind> Kinds => [OperationKind.Invocation];

        // --- [FINDINGS]

        internal IEnumerable<Diagnostic> Local(IOperation operation, OperationAnalysisContext analysis)
            => ThrowingMethod(operation) is { } method
                && (RefusedSibling(operation, method, analysis) ?? (operation is IInvocationOperation call && IsDeclaredInTree(method, call) ? ForwardedSibling(call, method, analysis) : null))
                    is { } sibling && CanCall(sibling, analysis) && !(IsParse(method) && EnclosingMember(analysis.ContainingSymbol) is IMethodSymbol outer && IsParse(outer))
                    ? [Diagnostic.Create(Descriptors.TrySibling, operation.Syntax.GetLocation(), operation.Syntax, sibling.Name)]
                    : [];

        protected override IEnumerable<(SyntaxReference Site, string Sibling)> Facts(IOperation operation, OperationAnalysisContext analysis)
            => operation is IInvocationOperation call && ThrowingMethod(call) is { } method && !IsDeclaredInTree(method, call)
                && ForwardedSibling(call, method, analysis) is { } sibling && CanCall(sibling, analysis) && RefusedSibling(call, method, analysis) is null
                ? [(call.Syntax.GetReference(), sibling.Name)] : [];

        protected override IEnumerable<Diagnostic> Find(ImmutableArray<(SyntaxReference Site, string Sibling)> facts, CompilationAnalysisContext end)
            => from fact in facts
               let site = fact.Site.GetSyntax(end.CancellationToken)
               select Diagnostic.Create(Descriptors.TrySiblingAcross, site.GetLocation(), site, fact.Sibling);

        private bool CanCall(IMethodSymbol sibling, OperationAnalysisContext analysis)
            => !IsSame(EnclosingMember(analysis.ContainingSymbol), sibling)
            && host.Compilation.IsSymbolAccessibleWithin(sibling, analysis.ContainingSymbol.ContainingType ?? (ISymbol)host.Compilation.Assembly);

        private IMethodSymbol? ForwardedSibling(IInvocationOperation call, IMethodSymbol method, OperationAnalysisContext analysis)
            => IsInSource(method) && IsNonVirtual(method)
                && _forwardedSiblings.GetOrAdd(method.OriginalDefinition, declaration =>
                    DeclaredOperations.Block(host.Declaration(declaration, analysis.CancellationToken)) is { } body ? TestedTryMethod(body, declaration) : null) is { } sibling
                && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                && call.Arguments.Any(argument => IsCallerInput(argument.Value, flow))
                ? sibling
                : null;

        private IMethodSymbol? RefusedSibling(IOperation operation, IMethodSymbol method, OperationAnalysisContext analysis)
            => (operation is IPropertyReferenceOperation { Instance: not null, Arguments: [_] }
                    || (operation is IInvocationOperation && (IsSame(method.ContainingType, _binaryPrimitives) || IsParse(method) || IsOneOf(method.ContainingType, persistentMaps))))
                && _siblings.GetOrAdd(method, TrySibling) is { } sibling
                && CanRefuse(operation, method, host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken)) ? sibling : null;

        private static bool IsDeclaredInTree(IMethodSymbol method, IOperation operation) => method.DeclaringSyntaxReferences.All(reference => reference.SyntaxTree == operation.Syntax.SyntaxTree);

        // --- [REFUSALS]

        private IMethodSymbol? ThrowingMethod(IOperation operation)
            => operation switch {
                IInvocationOperation { TargetMethod: { ReturnsVoid: false, MethodKind: MethodKind.Ordinary } method } => method.ReducedFrom ?? method,
                IPropertyReferenceOperation { Property: { IsIndexer: true, GetMethod: { } getter }, Instance: not null } read
                    when !IsWrite(read) && IsOneOf(getter.ContainingType, _maps) => getter,
                _ => null,
            };

        private bool IsParse(IMethodSymbol method)
            => method.Name is nameof(int.Parse) or nameof(DateTime.ParseExact)
            && (method.ContainingType.SpecialType is SpecialType.System_Char or SpecialType.System_Enum
                || method.ContainingType.AllInterfaces.Any(contract => IsSame(contract, _parsable)));

        private bool CanRefuse(IOperation operation, IMethodSymbol method, DataFlow flow)
            => operation switch {
                IPropertyReferenceOperation { Instance: { } receiver, Arguments: [var key] } read
                    => IsCallerInput(receiver, flow) && !HasCheckedKey(read, receiver, key.Value, flow) && !IsKeyOfMap(receiver, key.Value, flow),
                IInvocationOperation read when IsSame(method.ContainingType, _binaryPrimitives) => IsShortSource(read, method, flow),
                IInvocationOperation parse when IsParse(method)
                    => parse.Arguments.FirstOrDefault(static argument => argument.Parameter?.Type is { SpecialType: SpecialType.System_String } or { IsRefLikeType: true })
                        is { Value: var text } && (IsCallerInput(text, flow) || IsFileName(parse, text, flow)),
                IInvocationOperation add when IsOneOf(method.ContainingType, persistentMaps) => IsRepeatedAdd(add, flow),
                _ => false,
            };

        // --- [ARGUMENTS]

        private int SizeOf(ITypeSymbol type)
            => type.SpecialType switch {
                SpecialType.System_Single => sizeof(float),
                SpecialType.System_Double => sizeof(double),
                SpecialType.System_IntPtr or SpecialType.System_UIntPtr => 0,
                _ when IsSame(type, _numbers.Half) => sizeof(short),
                _ => _numbers.Integer(type)?.Bytes ?? 0,
            };

        private bool IsShortSource(IInvocationOperation read, IMethodSymbol method, DataFlow flow)
            => read.Arguments is [var argument] && SizeOf(method.ReturnType) is > 0 and var size && SkipConversions(argument.Value) switch {
                IUtf8StringOperation literal => Encoding.UTF8.GetByteCount(literal.Value) < size,
                IArrayCreationOperation { DimensionSizes: [{ ConstantValue: { HasValue: true, Value: int length } }] } => length < size,
                ICollectionExpressionOperation literal when literal.Elements.All(static item => item is not ISpreadOperation) => literal.Elements.Length < size,
                var source => IsCallerInput(source, flow) && !flow.Guarded(read, (condition, outcome) => condition switch {
                    IBinaryOperation { LeftOperand: var left, RightOperand: var right, OperatorKind: var comparison }
                        => ProvesLength(left, right, source, comparison, outcome, size, flow)
                        || ProvesLength(right, left, source, ReversedComparison(comparison), outcome, size, flow),
                    IRelationalPatternOperation { Value: var limit, OperatorKind: var comparison } pattern when MatchedValue(pattern) is { } length
                        => ProvesLength(length, limit, source, comparison, outcome, size, flow),
                    IConstantPatternOperation { Value: var limit } pattern when MatchedValue(pattern) is { } length
                        => ProvesLength(length, limit, source, BinaryOperatorKind.Equals, outcome, size, flow),
                    IListPatternOperation { Patterns: var parts } pattern when outcome && MatchedValue(pattern) is { } list
                        => HasSameValue(source, list, flow) && parts.Where(static part => part is not ISlicePatternOperation).Take(size).Count() >= size,
                    _ => false,
                }),
            };

        private bool HasCheckedKey(IPropertyReferenceOperation read, IOperation receiver, IOperation key, DataFlow flow) {
            bool TestsKey(IOperation operation)
                => SkipConversions(operation) is IInvocationOperation { Instance: { } map, TargetMethod: var method } call
                && method.Name is nameof(IDictionary<,>.ContainsKey) or nameof(IDictionary<,>.TryGetValue) && IsOneOf(method.ContainingType, _maps)
                && Argument(call, ordinal: 0) is { } tested && HasSameValue(receiver, map, flow) && HasSameValue(key, tested, flow);
            bool RemovesKey(IOperation operation)
                => operation is IInvocationOperation { Instance: { } map, TargetMethod: var method } call
                && OverridesOrImplements(method, IsRemoval) && HasSameValue(receiver, map, flow)
                && (call.Arguments.IsEmpty || (Argument(call, 0) is { } removed && HasSameValue(key, removed, flow)));
            return flow.Guarded(read, (condition, outcome) => outcome && TestsKey(condition))
                && !flow.Before(read, step => TestsKey(step) || RemovesKey(step)).Nearest.Any(step => RemovesKey(step) && flow.Reaches(step, read, TestsKey));
        }

        private bool IsRemoval(ISymbol member)
            => IsOneOf(member, _collectionClears) || (member is IMethodSymbol {
                Name: nameof(IDictionary<,>.Remove) or nameof(ConcurrentDictionary<,>.TryRemove) or nameof(Dictionary<,>.Clear),
                ReturnType.SpecialType: SpecialType.System_Void or SpecialType.System_Boolean,
            } && IsOneOf(member.ContainingType, _maps));

        private bool IsKeyOfMap(IOperation receiver, IOperation key, DataFlow flow)
            => flow.ReachingDefinitions(key) is [var origin] && ElementSource(origin) is { } source
            && flow.ReachingDefinitions(source, static rows => SequenceSource(rows, allowsFilters: true))
                is [IPropertyReferenceOperation { Instance: { } map, Property: { Name: nameof(IDictionary<,>.Keys) } property }]
            && IsOneOf(property.ContainingType, _maps) && HasSameValue(receiver, map, flow);

        private bool IsRepeatedAdd(IInvocationOperation add, DataFlow flow) {
            bool ReadsCell(IOperation operation, IOperation cell) => _mutations.CellRead(operation) is { } source && DataFlow.SameIdentity(flow.Identity(source), flow.Identity(cell));
            return Argument(add, ordinal: 0) is { } key && add.Instance is { } state && Variable(SkipConversions(state)) is IParameterSymbol { ContainingSymbol: var owner } current
                && FirstAncestor<IAnonymousFunctionOperation>(add, function => IsSame(function.Symbol, owner)) is { } transition
                && CallTaking(transition) is { } swap && _mutations.CellTransitioned(swap) is { } cell && !References(add, current).Skip(1).Any()
                && Root(add).Descendants().OfType<IInvocationOperation>().Any(read => !swap.Syntax.Span.Contains(read.Syntax.Span)
                    && read.Instance is { } map && IsSame(read.TargetMethod.ContainingType, add.TargetMethod.ContainingType)
                    && Argument(read, ordinal: 0) is { } readKey && DataFlow.SameIdentity(flow.Identity(readKey), flow.Identity(key))
                    && flow.ReachingDefinitions(map).Any(origin => ReadsCell(origin, cell)
                        || ElementSource(origin)?.DescendantsAndSelf().Any(part => ReadsCell(part, cell)) is true));
        }

        private bool IsFileName(IInvocationOperation parse, IOperation text, DataFlow flow) {
            IOperation? TextSource(IOperation part)
                => part switch {
                    IPropertyReferenceOperation { Instance: { } entry, Property: var property } when IsOneOf(property, _entryNames) => entry,
                    IImplicitIndexerReferenceOperation { Instance: var source } => source,
                    IConversionOperation { OperatorMethod.ContainingType: var owner, Operand: var operand } when IsOneOf(owner, _textTypes) => operand,
                    IInvocationOperation { TargetMethod.ContainingType: var owner } call when IsOneOf(owner, _textTypes) => Receiver(call),
                    _ => null,
                };
            bool IsListed(IOperation value)
                => flow.ReachingDefinitions(value, TextSource).Select(ElementSource).OfType<IOperation>()
                    .SelectMany(rows => flow.ReachingDefinitions(rows, step => IsOneOf(TargetSymbol(step), _listings) ? null : SequenceSource(step, allowsFilters: false)))
                    .Any(origin => IsOneOf(TargetSymbol(origin), _listings));
            return IsListed(text) && !flow.Guarded(parse, (condition, _) => condition.DescendantsAndSelf().Any(IsListed));
        }
    }

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ThrowingCalls calls = new(host, LanguageExtSymbols.For(host).Maps);
        return [
            new AnalyzerAction.Operation([OperationKind.Invocation, OperationKind.PropertyReference], calls.Local),
            new AnalyzerAction.CompilationEnd(calls),
        ];
    }

    private static IMethodSymbol? TrySibling(IMethodSymbol method)
        => method.Alternatives(method.MethodKind is MethodKind.PropertyGet ? nameof(IDictionary<,>.TryGetValue) : $"Try{method.Name}")
            .FirstOrDefault(sibling => ReturnsThroughOutput(method, sibling)
                || (SymbolEqualityComparer.Default.Equals(method.ReturnType, method.ContainingType)
                    && SymbolEqualityComparer.Default.Equals(sibling.ReturnType, method.ReturnType) && method.HasParameters(sibling.Parameters, SymbolEqualityComparer.Default)));

    private static bool ReturnsThroughOutput(IMethodSymbol method, IMethodSymbol sibling)
        => sibling is { ReturnType.SpecialType: SpecialType.System_Boolean, Parameters: [.. var inputs, { RefKind: RefKind.Out, Type: var result }] }
        && SymbolEqualityComparer.Default.Equals(result, method.ReturnType) && method.HasParameters(inputs, SymbolEqualityComparer.Default);

    private static bool IsCallerInput(IOperation value, DataFlow flow)
        => flow.ReachingDefinitions(SkipConversions(value)).Any(static origin => origin is IParameterReferenceOperation {
            Parameter.ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.Ordinary }
                or IMethodSymbol { MethodKind: MethodKind.Constructor, DeclaredAccessibility: not Accessibility.Private },
        });

    private static IInvocationOperation? CallTaking(IAnonymousFunctionOperation function)
        => DeclaredOperations.DelegateArgument(function) is { Parent: IInvocationOperation call } ? call : null;

    private static IOperation? ElementSource(IOperation element)
        => element switch {
            IVariableDeclaratorOperation { Parent: IForEachLoopOperation { Collection: var rows } } => rows,
            IParameterReferenceOperation { Parameter: { Ordinal: 0, ContainingSymbol: var owner } }
                when FirstAncestor<IAnonymousFunctionOperation>(element, function => IsSame(function.Symbol, owner)) is { } function && CallTaking(function) is { } call => Receiver(call),
            _ => null,
        };

    private static IOperation? SequenceSource(IOperation rows, bool allowsFilters)
        => rows is IInvocationOperation call && call.Arguments.All(argument => argument.Parameter?.Type is not INamedTypeSymbol { DelegateInvokeMethod: { } callback }
            || (allowsFilters && callback.ReturnType.SpecialType is SpecialType.System_Boolean))
            ? Receiver(call) : null;

    private static bool HasSameValue(IOperation first, IOperation second, DataFlow flow)
        => (SkipConversions(first), SkipConversions(second)) switch {
            ( { ConstantValue: { HasValue: true, Value: var firstValue }, Type: var firstType }, { ConstantValue: { HasValue: true, Value: var secondValue }, Type: var secondType })
                => SymbolEqualityComparer.Default.Equals(firstType, secondType) && Equals(firstValue, secondValue),
            (var left, var right) => flow.SameOrigin(left, right, static _ => true),
        };

    private static bool ProvesLength(IOperation length, IOperation limit, IOperation source, BinaryOperatorKind comparison, bool outcome, int size, DataFlow flow)
        => length is IPropertyReferenceOperation { Instance: { } span, Property.Name: nameof(ReadOnlySpan<>.Length) }
        && limit.ConstantValue is { HasValue: true, Value: int bound }
        && HasSameValue(source, span, flow) && (comparison, outcome) switch {
            (BinaryOperatorKind.GreaterThanOrEqual, true) or (BinaryOperatorKind.LessThan, false) => bound >= size,
            (BinaryOperatorKind.GreaterThan, true) or (BinaryOperatorKind.LessThanOrEqual, false) => bound >= size - 1,
            (BinaryOperatorKind.Equals, true) or (BinaryOperatorKind.NotEquals, false) => bound >= size,
            _ => false,
        };

    private static IMethodSymbol? TestedTryMethod(IBlockOperation body, IMethodSymbol method)
        => body.Operations switch {
            [IReturnOperation { ReturnedValue: { } value }] when SkipConversions(value) is IConditionalOperation choice => (choice, choice.WhenFalse),
            [IConditionalOperation branch, var next] when branch.WhenFalse is null => (branch, next),
            [IConditionalOperation branch] => (branch, branch.WhenFalse),
            _ => default,
        } is ( { Condition: var test, WhenTrue: var whenTrue }, { } whenFalse)
        && (SkipConversions(test) is IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var negated }
            ? (negated, whenFalse, whenTrue) : (test, whenTrue, whenFalse)) is (IInvocationOperation {
                Instance: null or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }, TargetMethod: var sibling,
            } condition, var result, var refusal)
        && sibling.IsStatic == method.IsStatic && (sibling.IsStatic || IsSame(sibling.ContainingType, method.ContainingType)) && ReturnsThroughOutput(method, sibling)
        && BranchValue(refusal) is IThrowOperation
        && Argument(condition, method.Parameters.Length) is { } output
        && IsSame(Variable(BranchValue(result)), Variable(output is IDeclarationExpressionOperation declaration ? declaration.Expression : output))
        && condition.Arguments.All(argument => argument.Parameter?.Ordinal == method.Parameters.Length
            || (SkipConversions(argument.Value) is IParameterReferenceOperation { Parameter: var parameter }
                && parameter.Ordinal == argument.Parameter?.Ordinal && IsSame(parameter.ContainingSymbol, method)))
            ? sibling
            : null;

    private static IOperation BranchValue(IOperation operation)
        => operation switch {
            IBlockOperation { Operations: [var only] } => BranchValue(only),
            IReturnOperation { ReturnedValue: { } value } => SkipConversions(value),
            _ => SkipConversions(operation),
        };
}
