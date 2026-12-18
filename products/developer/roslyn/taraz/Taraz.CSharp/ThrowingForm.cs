using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Collections.ObjectModel;
using System.Text;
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
public sealed class BypassedFactoryRule() : CompilationStartAnalyzer(Descriptors.BypassedFactory) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        ImmutableArray<INamedTypeSymbol> outcomes = [.. new[] { package.Fin, package.Validation, package.Either, package.Option }.OfType<INamedTypeSymbol>()];
        if (outcomes.IsEmpty) return [];

        ThrowingFactoryRule.Raisers raisers = host.Table(static start => new ThrowingFactoryRule.Raisers(start));
        ConcurrentDictionary<IMethodSymbol, bool> canThrow = new(SymbolEqualityComparer.Default);
        return [
            new AnalyzerAction.Operation([OperationKind.ObjectCreation], (operation, analysis)
                => operation is IObjectCreationOperation { Constructor: { } constructor, Arguments: { IsEmpty: false } arguments }
                    && analysis.ContainingSymbol is IMethodSymbol { IsStatic: true, MethodKind: MethodKind.Ordinary,
                        ReturnType: INamedTypeSymbol { TypeArguments: [.., var result] } outcome } factory
                    && IsSame(factory.ContainingType, constructor.ContainingType) && IsOneOf(outcome, outcomes)
                    && SymbolEqualityComparer.Default.Equals(result, constructor.ContainingType)
                    && constructor.DeclaredAccessibility >= factory.DeclaredAccessibility && constructor.DeclaredAccessibility is not Accessibility.Private
                    && factory.Parameters.Length == arguments.Length && factory.Parameters.Any(parameter => References(operation, parameter).Skip(1).Any())
                    && factory.Parameters.All(parameter => arguments.Any(argument => IsSame(Variable(SkipConversions(argument.Value)), parameter)))
                    && !canThrow.GetOrAdd(constructor.OriginalDefinition, definition => CanThrow(definition, raisers, host, analysis.CancellationToken))
                        ? [Diagnostic.Create(Descriptors.BypassedFactory, operation.Syntax.GetLocation(), DisplayName(factory), constructor.ContainingType.Name)]
                        : []),
        ];
    }

    private static bool CanThrow(IMethodSymbol constructor, ThrowingFactoryRule.Raisers raisers, CompilationStart host, CancellationToken token)
        => TraverseBreadthFirst<IMethodSymbol>(
                [constructor],
                method => BodyOperations(method, host, token).SelectMany(static operation => TargetSymbol(operation) switch {
                    IMethodSymbol target => [target],
                    IPropertySymbol property => new[] { property.GetMethod, property.SetMethod }.OfType<IMethodSymbol>(),
                    _ => [],
                }).Where(IsInSource).Select(static target => target.OriginalDefinition),
                SymbolEqualityComparer.Default)
            .SelectMany(method => BodyOperations(method, host, token)).Any(operation => raisers.Raises(operation) is not null);

    private static IEnumerable<IOperation> BodyOperations(IMethodSymbol method, CompilationStart host, CancellationToken token)
        => from reference in method.DeclaringSyntaxReferences
           from root in reference.GetSyntax(token) switch {
               TypeDeclarationSyntax type => type.Members.SelectMany(static member => member switch {
                   PropertyDeclarationSyntax { Initializer: { } initializer } property when !property.Modifiers.Any(SyntaxKind.StaticKeyword)
                       => [initializer.Value],
                   FieldDeclarationSyntax field when !field.Modifiers.Any(SyntaxKind.StaticKeyword)
                       => field.Declaration.Variables.Select(static variable => variable.Initializer?.Value).OfType<ExpressionSyntax>(),
                   _ => [],
               }).Cast<SyntaxNode>().Concat(type.BaseList?.Types.OfType<PrimaryConstructorBaseTypeSyntax>() ?? []),
               var declaration => [declaration],
           }
           from operation in host.Operation(root, token) is { } body
               ? body.Descendants(static parent => parent is not (IAnonymousFunctionOperation or ILocalFunctionOperation)).Prepend(body)
               : []
           select operation;
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class EmptySequenceRule() : CompilationStartAnalyzer(Descriptors.EmptySequence) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? enumerable = host.Type(typeof(Enumerable));
        INamedTypeSymbol? seq = host.Table(static start => new LanguageExtSymbols(start)).Seq;
        ImmutableArray<ISymbol> elements = Operators(host, nameof(Enumerable.First), nameof(Enumerable.Last), nameof(Enumerable.Single));
        ImmutableArray<ISymbol> extremes = Operators(host, nameof(Enumerable.Min), nameof(Enumerable.Max), "MinBy", "MaxBy");
        ImmutableArray<ISymbol> filters = [
            .. Operators(host, nameof(Enumerable.Where), nameof(Enumerable.OfType), nameof(Enumerable.TakeWhile), nameof(Enumerable.SkipWhile), nameof(Enumerable.Except),
                nameof(Enumerable.Intersect)),
            .. host.Members(
                "O:SuperLinq.SuperEnumerable.Choose", "O:LanguageExt.Seq`1.Filter", "O:LanguageExt.Seq`1.Where", $"O:{typeof(Array).FullName}.{nameof(Array.FindAll)}",
                $"O:{typeof(List<>).FullName}.{nameof(List<>.FindAll)}"),
        ];
        ImmutableArray<ISymbol> additions = Operators(
            host, nameof(Enumerable.Append), nameof(Enumerable.Prepend), nameof(Enumerable.Concat), nameof(Enumerable.Union), "UnionBy", nameof(Enumerable.DefaultIfEmpty));
        ImmutableArray<ISymbol> lifts = host.Members("O:LanguageExt.Prelude.Optional");
        bool PreservesEmptiness(IMethodSymbol method)
            => (IsSame(method.ContainingType, enumerable) && !IsOneOf(method, filters) && !IsOneOf(method, additions))
            || (IsSame(method.ContainingType, seq) && method.Name is "Map" or "Select" or "Strict" or "AsEnumerable" or "AsIterable" or "OrderBy" or "OrderByDescending" or "Rev");
        bool IsFiltered(IInvocationOperation call, DataFlow flow)
            => (IsOneOf(call.TargetMethod, elements) && call.Arguments.Any(static argument => argument.Parameter?.Type.TypeKind is TypeKind.Delegate))
                || (Receiver(call) is { } source && flow.ReachingDefinitions(source, value => value is IInvocationOperation step && PreservesEmptiness(step.TargetMethod) ? Receiver(step) : null)
                is { IsEmpty: false } origins && origins.All(origin => IsOneOf(TargetSymbol(origin), filters)));
        bool IsNullTested(IOperation value)
            => ExplicitParent(value) switch {
                IConversionOperation { OperatorMethod: null } cast => IsNullTested(cast),
                IIsPatternOperation test => TestsNull(test.Pattern),
                ISwitchExpressionOperation choice => SkipConversions(choice.Value) == value && choice.Arms.Any(static arm => TestsNull(arm.Pattern)),
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right }
                    => IsNullConstant(left) || IsNullConstant(right),
                ICoalesceOperation choice => SkipConversions(choice.Value) == value,
                IConditionalAccessOperation access => SkipConversions(access.Operation) == value,
                IArgumentOperation { Parent: IInvocationOperation lift } => IsOneOf(lift.TargetMethod, lifts),
                _ => false,
            };
        return [
            new AnalyzerAction.MemberReference([.. elements, .. extremes], (operation, analysis)
                => operation is IInvocationOperation { TargetMethod: var method, SemanticModel: { } model } call
                    && (method.ReturnType.IsValueType
                        ? method.ReturnType.OriginalDefinition.SpecialType is not SpecialType.System_Nullable_T
                        : IsOneOf(method, elements) && model.GetTypeInfo(call.Syntax, analysis.CancellationToken).Nullability.FlowState is NullableFlowState.NotNull)
                    && FirstAncestor<ITryOperation>(call, block => !block.Catches.IsEmpty && block.Body.Syntax.Span.Contains(call.Syntax.Span)) is null
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && flow.Copies(call).Any(IsNullTested) && IsFiltered(call, flow)
                    && call.DescendantsAndSelf().Select(ReferencedSymbol).OfType<ISymbol>().ToImmutableArray() is var symbols
                    && !flow.Guarded(call, (condition, _) => condition.DescendantsAndSelf().Any(part => IsOneOf(ReferencedSymbol(part), symbols)))
                        ? [Diagnostic.Create(Descriptors.EmptySequence, call.Syntax.GetLocation(), DisplayName(method),
                            method.ReturnType.IsValueType ? "convert each element to its nullable type first" : $"call `{method.Name}OrDefault`")]
                        : []),
        ];
    }

    private static ImmutableArray<ISymbol> Operators(CompilationStart host, params string[] names) => host.Members([.. names.Select(static name => $"O:{typeof(Enumerable).FullName}.{name}")]);

    private static bool TestsNull(IPatternOperation pattern)
        => pattern switch {
            INegatedPatternOperation { Pattern: var inner } => TestsNull(inner),
            IBinaryPatternOperation { LeftPattern: var left, RightPattern: var right } => TestsNull(left) || TestsNull(right),
            IConstantPatternOperation { Value: var value } => IsNullConstant(value),
            IRecursivePatternOperation { DeconstructionSubpatterns.IsEmpty: true, PropertySubpatterns.IsEmpty: true, MatchedType: var type, InputType: var input }
                => SymbolEqualityComparer.Default.Equals(type, input),
            _ => false,
        };
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TrySiblingRule() : CompilationStartAnalyzer(Descriptors.TrySibling, Descriptors.TrySiblingAcross) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ThrowingCalls calls = host.Table(static start => new ThrowingCalls(start));
        return [
            new AnalyzerAction.Operation([OperationKind.Invocation, OperationKind.PropertyReference], calls.Find),
            new AnalyzerAction.CompilationEnd(() => new CrossFileCalls(host, calls)),
        ];
    }

    // --- [TABLES]

    private sealed class ThrowingCalls(CompilationStart host) {
        private readonly INamedTypeSymbol? _binaryPrimitives = host.Type("T:System.Buffers.Binary.BinaryPrimitives");
        private readonly INamedTypeSymbol? _enum = host.Type(typeof(Enum));
        private readonly INamedTypeSymbol? _parsable = host.Type("T:System.IParsable`1");
        private readonly RuntimeSymbols _runtime = host.Table(static start => new RuntimeSymbols(start));
        private readonly Mutations _mutations = host.Table(static start => new Mutations(start));
        private readonly ImmutableArray<INamedTypeSymbol> _persistentMaps = host.Table(static start => new LanguageExtSymbols(start)).Maps;
        private readonly ImmutableArray<INamedTypeSymbol> _maps = [
            .. new[] {
                typeof(Dictionary<,>), typeof(IDictionary<,>), typeof(IReadOnlyDictionary<,>), typeof(SortedDictionary<,>), typeof(SortedList<,>),
                typeof(ReadOnlyDictionary<,>), typeof(ConcurrentDictionary<,>), typeof(ImmutableDictionary<,>), typeof(IImmutableDictionary<,>),
                typeof(ImmutableSortedDictionary<,>),
            }.Select(host.Type).OfType<INamedTypeSymbol>(),
            .. host.Members("T:System.Collections.Frozen.FrozenDictionary`2").OfType<INamedTypeSymbol>(),
            .. host.Table(static start => new LanguageExtSymbols(start)).Maps,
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

        // --- [FINDINGS]

        internal IEnumerable<Diagnostic> Find(IOperation operation, OperationAnalysisContext analysis)
            => ThrowingMethod(operation) is { } method
                && (RefusedSibling(operation, method, analysis) ?? (operation is IInvocationOperation call && IsDeclaredInTree(method, call) && TakesCallerInput(call, method, analysis)
                    ? ForwardedSibling(method, analysis.CancellationToken)
                    : null)) is { } sibling
                && EnclosingMember(analysis.ContainingSymbol) is var caller && !IsSame(caller, sibling) && !(IsParse(method) && caller is IMethodSymbol outer && IsParse(outer))
                && host.Compilation.IsSymbolAccessibleWithin(sibling, analysis.ContainingSymbol.ContainingType ?? (ISymbol)host.Compilation.Assembly)
                    ? [Diagnostic.Create(Descriptors.TrySibling, operation.Syntax.GetLocation(), operation.Syntax, sibling.Name)]
                    : [];

        internal IMethodSymbol? CrossFileMethod(IInvocationOperation call, OperationAnalysisContext analysis)
            => ThrowingMethod(call) is { } method && !IsDeclaredInTree(method, call) && TakesCallerInput(call, method, analysis) && RefusedSibling(call, method, analysis) is null
                ? method.OriginalDefinition
                : null;

        internal IMethodSymbol? ForwardedSibling(IMethodSymbol method, CancellationToken token)
            => _forwardedSiblings.GetOrAdd(method.OriginalDefinition, declaration => (
                from reference in declaration.DeclaringSyntaxReferences
                select Ownership.Block(host.Operation(reference.GetSyntax(token), token)))
                .OfType<IBlockOperation>().Select(body => TestedTryMethod(body, declaration)).OfType<IMethodSymbol>().FirstOrDefault());

        private IMethodSymbol? RefusedSibling(IOperation operation, IMethodSymbol method, OperationAnalysisContext analysis)
            => (operation is IPropertyReferenceOperation { Instance: not null, Arguments: [_] }
                    || (operation is IInvocationOperation && (IsSame(method.ContainingType, _binaryPrimitives) || IsParse(method) || IsOneOf(method.ContainingType, _persistentMaps))))
                && _siblings.GetOrAdd(method, TrySibling) is { } sibling
                && CanRefuse(operation, method, host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken)) ? sibling : null;

        private bool TakesCallerInput(IInvocationOperation call, IMethodSymbol method, OperationAnalysisContext analysis)
            => IsInSource(method) && IsNonVirtual(method) && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
            && call.Arguments.Any(argument => IsCallerInput(argument.Value, flow));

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
            && (method.ContainingType.SpecialType is SpecialType.System_Char || IsSame(method.ContainingType, _enum)
                || method.ContainingType.AllInterfaces.Any(contract => IsSame(contract, _parsable)));

        private bool CanRefuse(IOperation operation, IMethodSymbol method, DataFlow flow)
            => operation switch {
                IPropertyReferenceOperation { Instance: { } receiver, Arguments: [var key] } read
                    => IsCallerInput(receiver, flow) && !HasCheckedKey(read, receiver, key.Value, flow) && !IsKeyOfMap(receiver, key.Value, flow),
                IInvocationOperation read when IsSame(method.ContainingType, _binaryPrimitives) => IsShortSource(read, method, flow),
                IInvocationOperation parse when IsParse(method)
                    => parse.Arguments.FirstOrDefault(static argument => argument.Parameter?.Type is { SpecialType: SpecialType.System_String } or { IsRefLikeType: true })
                        is { Value: var text } && (IsCallerInput(text, flow) || IsFileName(parse, text, flow)),
                IInvocationOperation add when IsOneOf(method.ContainingType, _persistentMaps) => IsRepeatedAdd(add, flow),
                _ => false,
            };

        // --- [LENGTHS]

        private int SizeOf(ITypeSymbol type)
            => type.SpecialType switch {
                SpecialType.System_Byte or SpecialType.System_SByte => sizeof(byte),
                SpecialType.System_Int16 or SpecialType.System_UInt16 or SpecialType.System_Char => sizeof(short),
                SpecialType.System_Int32 or SpecialType.System_UInt32 or SpecialType.System_Single => sizeof(int),
                SpecialType.System_Int64 or SpecialType.System_UInt64 or SpecialType.System_Double => sizeof(long),
                _ when IsSame(type, _runtime.Half) => sizeof(short),
                _ when IsOneOf(type, _runtime.WideIntegers) => 2 * sizeof(long),
                _ => 0,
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

        // --- [KEYS]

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

        // --- [FILES]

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

    // --- [SERVICES]

    private sealed class CrossFileCalls(CompilationStart host, ThrowingCalls calls)
        : ScopeAnalyzer<(SyntaxReference Site, IMethodSymbol Method, ISymbol Scope, ISymbol Caller), CompilationAnalysisContext> {
        internal override ImmutableArray<OperationKind> Kinds => [OperationKind.Invocation];

        protected override IEnumerable<(SyntaxReference Site, IMethodSymbol Method, ISymbol Scope, ISymbol Caller)> Facts(IOperation operation, OperationAnalysisContext analysis)
            => operation is IInvocationOperation call && calls.CrossFileMethod(call, analysis) is { } method
                ? [(call.Syntax.GetReference(), method, analysis.ContainingSymbol.ContainingType ?? (ISymbol)host.Compilation.Assembly, EnclosingMember(analysis.ContainingSymbol))]
                : [];

        protected override IEnumerable<Diagnostic> Find(
            ImmutableArray<(SyntaxReference Site, IMethodSymbol Method, ISymbol Scope, ISymbol Caller)> facts, CompilationAnalysisContext end)
            => from fact in facts
               from sibling in new[] { calls.ForwardedSibling(fact.Method, end.CancellationToken) }.OfType<IMethodSymbol>()
               where !IsSame(fact.Caller, sibling) && end.Compilation.IsSymbolAccessibleWithin(sibling, fact.Scope)
               let site = fact.Site.GetSyntax(end.CancellationToken)
               select Diagnostic.Create(Descriptors.TrySiblingAcross, site.GetLocation(), site, sibling.Name);
    }

    // --- [SIBLINGS]

    private static IMethodSymbol? TrySibling(IMethodSymbol method)
        => (from candidate in method.ContainingType.GetMembers(method.MethodKind is MethodKind.PropertyGet
            ? nameof(IDictionary<,>.TryGetValue) : $"Try{method.Name}").OfType<IMethodSymbol>()
            where candidate.Arity == method.Arity && candidate.IsStatic == method.IsStatic
            let sibling = candidate.IsGenericMethod ? candidate.Construct([.. method.TypeArguments]) : candidate
            where ReturnsThroughOutput(method, sibling) || (sibling.Parameters.Length == method.Parameters.Length && HasSameParameters(method, sibling)
                && SymbolEqualityComparer.Default.Equals(method.ReturnType, method.ContainingType)
                && SymbolEqualityComparer.Default.Equals(sibling.ReturnType, method.ReturnType))
            select sibling).FirstOrDefault();

    private static bool ReturnsThroughOutput(IMethodSymbol method, IMethodSymbol sibling)
        => sibling is { ReturnType.SpecialType: SpecialType.System_Boolean, Parameters: [.., { RefKind: RefKind.Out, Type: var result }] }
        && sibling.Parameters.Length == method.Parameters.Length + 1 && SymbolEqualityComparer.Default.Equals(result, method.ReturnType) && HasSameParameters(method, sibling);

    private static bool HasSameParameters(IMethodSymbol method, IMethodSymbol sibling)
        => method.Parameters.Zip(sibling.Parameters, static (first, second) => first.RefKind == second.RefKind && SymbolEqualityComparer.Default.Equals(first.Type, second.Type))
            .All(static isSame => isSame);

    // --- [VALUES]

    private static bool IsCallerInput(IOperation value, DataFlow flow)
        => flow.ReachingDefinitions(SkipConversions(value)).Any(static origin => origin is IParameterReferenceOperation {
            Parameter.ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.Ordinary }
                or IMethodSymbol { MethodKind: MethodKind.Constructor, DeclaredAccessibility: not Accessibility.Private },
        });

    private static IInvocationOperation? CallTaking(IAnonymousFunctionOperation function)
        => function.Parent is IDelegateCreationOperation { Parent: IArgumentOperation { Parent: IInvocationOperation call } } ? call : null;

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
        && condition.Arguments.FirstOrDefault(argument => argument.Parameter?.Ordinal == method.Parameters.Length) is { Value: var output }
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
