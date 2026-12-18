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
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        ThrowingFactoryRule.Raisers raisers = host.Table(static held => new ThrowingFactoryRule.Raisers(held));
        ConcurrentDictionary<IMethodSymbol, bool> refusing = new(SymbolEqualityComparer.Default);
        ImmutableArray<INamedTypeSymbol> outcomes = [.. new[] { package.Fin, package.Validation, package.Either, package.Option }.OfType<INamedTypeSymbol>()];
        return outcomes.IsEmpty ? [] : [new AnalyzerAction.Operation([OperationKind.ObjectCreation], (found, analysis) => {
            if (found is IObjectCreationOperation { Constructor: { } constructor, Arguments: { IsEmpty: false } arguments } made
                && analysis.ContainingSymbol is IMethodSymbol { IsStatic: true, MethodKind: MethodKind.Ordinary,
                    ReturnType: INamedTypeSymbol { TypeArguments: [.., var produced] } outcome } factory
                && IsSame(factory.ContainingType, constructor.ContainingType) && IsOneOf(outcome, outcomes)
                    && SymbolEqualityComparer.Default.Equals(produced, constructor.ContainingType)
                && constructor.DeclaredAccessibility >= factory.DeclaredAccessibility && constructor.DeclaredAccessibility is not Accessibility.Private
                && Forwards(factory, [.. arguments.Select(static argument => Variable(SkipConversions(argument.Value)))], made)
                && !refusing.GetOrAdd(constructor.OriginalDefinition, held => Refuses(held, raisers, host, analysis.CancellationToken)))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.BypassedFactory, made.Syntax.GetLocation(), DisplayName(factory), constructor.ContainingType.Name));
        })];
    }

    private static bool Forwards(IMethodSymbol factory, ImmutableArray<ISymbol?> passed, IOperation made)
        => factory.Parameters.Length == passed.Length && factory.Parameters.All(input => passed.Contains(input, SymbolEqualityComparer.Default))
        && factory.Parameters.Any(input => References(made, input).Skip(1).Any());

    private static bool Refuses(IMethodSymbol constructor, ThrowingFactoryRule.Raisers raisers, CompilationStart host, CancellationToken token)
        => TraverseBreadthFirst<IMethodSymbol>(
                [constructor],
                method => Evaluated(method, host, token).SelectMany(static operation => TargetSymbol(operation) switch {
                    IMethodSymbol called => [called],
                    IPropertySymbol property => new[] { property.GetMethod, property.SetMethod }.OfType<IMethodSymbol>(),
                    _ => [],
                }).Where(IsInSource).Select(static called => called.OriginalDefinition),
                SymbolEqualityComparer.Default)
            .SelectMany(method => Evaluated(method, host, token)).Any(operation => raisers.Raises(operation) is not null);

    private static IEnumerable<IOperation> Evaluated(IMethodSymbol method, CompilationStart host, CancellationToken token)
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
               ? body.Descendants(static held => held is not (IAnonymousFunctionOperation or ILocalFunctionOperation)).Prepend(body)
               : []
           select operation;
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class EmptySequenceRule() : CompilationStartAnalyzer(Descriptors.EmptySequence) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? operators = host.Type("T:System.Linq.Enumerable");
        ImmutableArray<ISymbol> ends = host.Members("O:System.Linq.Enumerable.First", "O:System.Linq.Enumerable.Last", "O:System.Linq.Enumerable.Single");
        ImmutableArray<ISymbol> extremes = host.Members(
            "O:System.Linq.Enumerable.Min", "O:System.Linq.Enumerable.Max", "O:System.Linq.Enumerable.MinBy", "O:System.Linq.Enumerable.MaxBy");
        ImmutableArray<ISymbol> filters = host.Members(
            "O:System.Linq.Enumerable.Where", "O:System.Linq.Enumerable.OfType", "O:System.Linq.Enumerable.TakeWhile", "O:System.Linq.Enumerable.SkipWhile",
            "O:System.Linq.Enumerable.Except", "O:System.Linq.Enumerable.Intersect", "O:SuperLinq.SuperEnumerable.Choose",
            "O:LanguageExt.Seq`1.Filter", "O:LanguageExt.Seq`1.Where", "O:System.Array.FindAll", "O:System.Collections.Generic.List`1.FindAll");
        ImmutableArray<ISymbol> additions = host.Members(
            "O:System.Linq.Enumerable.Append", "O:System.Linq.Enumerable.Prepend", "O:System.Linq.Enumerable.Concat", "O:System.Linq.Enumerable.Union",
            "O:System.Linq.Enumerable.UnionBy", "O:System.Linq.Enumerable.DefaultIfEmpty");
        ImmutableArray<ISymbol> lifts = host.Members("O:LanguageExt.Prelude.Optional");
        bool Filtered(IInvocationOperation call, DataFlow flow)
            => (IsOneOf(call.TargetMethod, ends) && call.Arguments.Any(static argument => argument.Parameter?.Type.TypeKind is TypeKind.Delegate))
                || (Receiver(call) is { } source && flow.ReachingDefinitions(source, held => held is IInvocationOperation step
                    && IsSame(step.TargetMethod.ContainingType, operators) && !IsOneOf(step.TargetMethod, filters) && !IsOneOf(step.TargetMethod, additions) ? Receiver(step) : null)
                is { IsEmpty: false } origins && origins.All(origin => IsOneOf(TargetSymbol(origin), filters)));
        bool Absent(IPatternOperation pattern)
            => pattern switch {
                INegatedPatternOperation { Pattern: var negated } => Absent(negated),
                IBinaryPatternOperation { LeftPattern: var left, RightPattern: var right } => Absent(left) || Absent(right),
                IConstantPatternOperation { Value: var value } => IsNullConstant(value),
                IRecursivePatternOperation { DeconstructionSubpatterns.IsEmpty: true, PropertySubpatterns.IsEmpty: true } present
                    => SymbolEqualityComparer.Default.Equals(present.MatchedType, present.InputType),
                _ => false,
            };
        bool Tested(IOperation value)
            => ExplicitParent(value) switch {
                IConversionOperation { OperatorMethod: null } cast => Tested(cast),
                IIsPatternOperation test => Absent(test.Pattern),
                ISwitchExpressionOperation choice => SkipConversions(choice.Value) == value && choice.Arms.Any(arm => Absent(arm.Pattern)),
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right }
                    => IsNullConstant(left) || IsNullConstant(right),
                ICoalesceOperation choice => SkipConversions(choice.Value) == value,
                IConditionalAccessOperation access => SkipConversions(access.Operation) == value,
                IArgumentOperation { Parent: IInvocationOperation lifted } => IsOneOf(lifted.TargetMethod, lifts),
                _ => false,
            };
        return [new AnalyzerAction.MemberReference([.. ends, .. extremes], (found, analysis) => {
            if (found is not IInvocationOperation { TargetMethod: var method, SemanticModel: { } model } call
                || (method.ReturnType.IsValueType
                    ? method.ReturnType.OriginalDefinition.SpecialType is SpecialType.System_Nullable_T
                    : !IsOneOf(method, ends) || model.GetTypeInfo(call.Syntax, analysis.CancellationToken).Nullability.FlowState is not NullableFlowState.NotNull)
                || FirstAncestor<ITryOperation>(call, held => !held.Catches.IsEmpty && held.Body.Syntax.Span.Contains(call.Syntax.Span)) is not null) return;

            DataFlow flow = host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken);
            if (flow.Copies(call).Any(Tested) && Filtered(call, flow)
                && call.DescendantsAndSelf().Select(ReferencedSymbol).OfType<ISymbol>().ToImmutableArray() is var read
                && !flow.Guarded(call, (condition, _) => condition.DescendantsAndSelf().Any(part => IsOneOf(ReferencedSymbol(part), read))))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.EmptySequence, call.Syntax.GetLocation(), DisplayName(method),
                    method.ReturnType.IsValueType ? "convert each element to its nullable type first" : $"call `{method.Name}OrDefault`"));
        })];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TrySiblingRule() : CompilationStartAnalyzer(Descriptors.TrySibling, Descriptors.TrySiblingAcross) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        Across across = new(host);
        INamedTypeSymbol? binary = host.Type("T:System.Buffers.Binary.BinaryPrimitives");
        INamedTypeSymbol? enumeration = host.Type(typeof(Enum));
        INamedTypeSymbol? parsable = host.Type("T:System.IParsable`1");
        INamedTypeSymbol? half = host.Type("T:System.Half");
        RuntimeSymbols runtime = host.Table(static held => new RuntimeSymbols(held));
        Mutations mutations = host.Table(static held => new Mutations(held));
        ImmutableArray<INamedTypeSymbol> maps = host.Table(static held => new LanguageExtSymbols(held)).Maps;
        ImmutableArray<INamedTypeSymbol> indexed = [
            .. new[] {
                typeof(Dictionary<,>), typeof(IDictionary<,>), typeof(IReadOnlyDictionary<,>), typeof(SortedDictionary<,>), typeof(SortedList<,>),
                typeof(ReadOnlyDictionary<,>), typeof(ConcurrentDictionary<,>), typeof(ImmutableDictionary<,>), typeof(IImmutableDictionary<,>),
                typeof(ImmutableSortedDictionary<,>),
            }.Select(host.Type).OfType<INamedTypeSymbol>(),
            .. host.Members("T:System.Collections.Frozen.FrozenDictionary`2").OfType<INamedTypeSymbol>(),
            .. maps,
        ];
        ImmutableArray<IMethodSymbol> membership = [
            .. indexed.SelectMany(static type => GetMethods(type, nameof(IDictionary<,>.ContainsKey), nameof(IDictionary<,>.TryGetValue))),
        ];
        ImmutableArray<IMethodSymbol> removals = [
            .. indexed.SelectMany(static type => GetMethods(type, nameof(IDictionary<,>.Remove), nameof(ConcurrentDictionary<,>.TryRemove), nameof(Dictionary<,>.Clear)))
                .Where(static method => method.ReturnsVoid || method.ReturnType.SpecialType is SpecialType.System_Boolean),
            .. GetMethods(host.Type(typeof(ICollection<>)), nameof(ICollection<>.Clear)),
        ];
        ImmutableArray<IPropertySymbol> keys = [.. indexed.SelectMany(static type => type.GetMembers(nameof(IDictionary<,>.Keys))).OfType<IPropertySymbol>()];
        ImmutableArray<ISymbol> listings = host.Members(
            "O:System.IO.Directory.EnumerateDirectories", "O:System.IO.Directory.EnumerateFiles", "O:System.IO.Directory.EnumerateFileSystemEntries",
            "O:System.IO.Directory.GetDirectories", "O:System.IO.Directory.GetFiles", "O:System.IO.Directory.GetFileSystemEntries",
            "O:System.IO.DirectoryInfo.EnumerateDirectories", "O:System.IO.DirectoryInfo.EnumerateFiles", "O:System.IO.DirectoryInfo.EnumerateFileSystemInfos",
            "O:System.IO.DirectoryInfo.GetDirectories", "O:System.IO.DirectoryInfo.GetFiles", "O:System.IO.DirectoryInfo.GetFileSystemInfos");
        ImmutableArray<ISymbol> entries = host.Members(
            "P:System.IO.FileSystemInfo.Name", "P:System.IO.FileSystemInfo.FullName", "P:System.IO.FileSystemInfo.Extension",
            "P:System.IO.FileInfo.Name", "P:System.IO.DirectoryInfo.Name");
        ImmutableArray<ISymbol> texts = host.Members("T:System.IO.Path", "T:System.String", "T:System.MemoryExtensions", "T:System.ReadOnlySpan`1");
        ConcurrentDictionary<IMethodSymbol, IMethodSymbol?> siblings = new(SymbolEqualityComparer.Default);
        ConcurrentDictionary<IMethodSymbol, IMethodSymbol?> refusals = new(SymbolEqualityComparer.Default);
        IMethodSymbol? Throwing(IOperation operation)
            => operation switch {
                IInvocationOperation { TargetMethod: { ReturnsVoid: false, MethodKind: MethodKind.Ordinary } called } => called.ReducedFrom ?? called,
                IPropertyReferenceOperation { Property: { IsIndexer: true, GetMethod: { } getter }, Instance: not null } read
                    when !IsWrite(read) && IsOneOf(getter.ContainingType, indexed) => getter,
                _ => null,
            };
        bool Parsed(IMethodSymbol method)
            => method.Name is nameof(int.Parse) && (IsSame(method.ContainingType, enumeration) || method.ContainingType.AllInterfaces.Any(face => IsSame(face, parsable)));
        int Width(ITypeSymbol result)
            => result.SpecialType switch {
                SpecialType.System_Byte or SpecialType.System_SByte => sizeof(byte),
                SpecialType.System_Int16 or SpecialType.System_UInt16 or SpecialType.System_Char => sizeof(short),
                SpecialType.System_Int32 or SpecialType.System_UInt32 or SpecialType.System_Single => sizeof(int),
                SpecialType.System_Int64 or SpecialType.System_UInt64 or SpecialType.System_Double => sizeof(long),
                _ when IsSame(result, half) => sizeof(short),
                _ when IsOneOf(result, runtime.Wide) => 2 * sizeof(long),
                _ => 0,
            };
        bool Short(IInvocationOperation read, IMethodSymbol method, DataFlow flow)
            => read.Arguments is [var source] && Width(method.ReturnType) is > 0 and var width && SkipConversions(source.Value) switch {
                IUtf8StringOperation literal => Encoding.UTF8.GetByteCount(literal.Value) < width,
                IArrayCreationOperation { DimensionSizes: [{ ConstantValue: { HasValue: true, Value: int length } }] } => length < width,
                ICollectionExpressionOperation literal when literal.Elements.All(static item => item is not ISpreadOperation) => literal.Elements.Length < width,
                var supplied => Incoming(supplied, flow) && !flow.Guarded(read, (condition, holds) => condition switch {
                    IBinaryOperation { LeftOperand: var left, RightOperand: var right, OperatorKind: var test }
                        => AtLeast(left, right, supplied, test, holds, width, flow) || AtLeast(right, left, supplied, Reversed(test), holds, width, flow),
                    IRelationalPatternOperation { Value: var limit, OperatorKind: var test } pattern when MatchedValue(pattern) is { } length
                        => AtLeast(length, limit, supplied, test, holds, width, flow),
                    IConstantPatternOperation { Value: var limit } pattern when MatchedValue(pattern) is { } length
                        => AtLeast(length, limit, supplied, BinaryOperatorKind.Equals, holds, width, flow),
                    IListPatternOperation { Patterns: var parts } pattern when holds && MatchedValue(pattern) is { } listed
                        => SameOperand(supplied, listed, flow) && parts.Where(static part => part is not ISlicePatternOperation).Take(width).Count() >= width,
                    _ => false,
                }),
            };
        bool Checked(IPropertyReferenceOperation read, IOperation receiver, IOperation key, DataFlow flow) {
            bool Tests(IOperation held)
                => SkipConversions(held) is IInvocationOperation { Instance: { } map, TargetMethod: var test } call && IsOneOf(test, membership)
                && Argument(call, ordinal: 0) is { } tested && SameOperand(receiver, map, flow) && SameOperand(key, tested, flow);
            bool Removes(IOperation held)
                => held is IInvocationOperation { Instance: { } map, TargetMethod: var method } call
                && OverridesOrImplements(method, candidate => IsOneOf(candidate, removals)) && SameOperand(receiver, map, flow)
                && (call.Arguments.IsEmpty || (Argument(call, 0) is { } removed && SameOperand(key, removed, flow)));
            return flow.Guarded(read, (condition, holds) => holds && Tests(condition))
                && !flow.Before(read, held => Tests(held) || Removes(held)).Nearest.Any(held => Removes(held) && flow.Reaches(held, read, Tests));
        }

        bool Selected(IOperation receiver, IOperation key, DataFlow flow)
            => flow.ReachingDefinitions(key) is [var origin] && Drawn(origin) is { } source
            && flow.ReachingDefinitions(source, static held => Passed(held, filtered: true)) is [IPropertyReferenceOperation { Instance: { } map, Property: var property }]
            && IsOneOf(property, keys) && SameOperand(receiver, map, flow);
        bool Listed(IInvocationOperation parse, IOperation text, DataFlow flow) {
            IOperation? Whole(IOperation part)
                => part switch {
                    IPropertyReferenceOperation { Instance: { } entry, Property: var property } when IsOneOf(property, entries) => entry,
                    IImplicitIndexerReferenceOperation { Instance: var sliced } => sliced,
                    IConversionOperation { OperatorMethod.ContainingType: var owner, Operand: var operand } when IsOneOf(owner, texts) => operand,
                    IInvocationOperation { TargetMethod.ContainingType: var owner } call when IsOneOf(owner, texts) => Receiver(call),
                    _ => null,
                };
            bool NameLocation(IOperation value)
                => flow.ReachingDefinitions(value, Whole).Any(origin => Drawn(origin) is { } rows
                    && flow.ReachingDefinitions(rows, held => IsOneOf(TargetSymbol(held), listings) ? null : Passed(held, filtered: false)).Any(held => IsOneOf(TargetSymbol(held), listings)));
            return NameLocation(text) && !flow.Guarded(parse, (condition, _) => condition.DescendantsAndSelf().Any(NameLocation));
        }

        bool Repeated(IInvocationOperation add, DataFlow flow) {
            bool Observes(IOperation held, IOperation cell) => mutations.Observed(held) is { } seen && DataFlow.SameIdentity(flow.Identity(seen), flow.Identity(cell));
            return Argument(add, ordinal: 0) is { } key && add.Instance is { } state && Variable(SkipConversions(state)) is IParameterSymbol { ContainingSymbol: var owner } current
                && FirstAncestor<IAnonymousFunctionOperation>(add, function => IsSame(function.Symbol, owner)) is { } transition
                && Fed(transition) is { } swap && mutations.Transition(swap) is { } cell && !References(add, current).Skip(1).Any()
                && Root(add).Descendants().OfType<IInvocationOperation>().Any(read => !swap.Syntax.Span.Contains(read.Syntax.Span)
                    && read.Instance is { } map && IsSame(read.TargetMethod.ContainingType, add.TargetMethod.ContainingType)
                    && Argument(read, ordinal: 0) is { } sought && DataFlow.SameIdentity(flow.Identity(sought), flow.Identity(key))
                    && flow.ReachingDefinitions(map).Any(origin => Observes(origin, cell)
                        || Drawn(origin)?.DescendantsAndSelf().Any(part => Observes(part, cell)) is true));
        }

        bool Local(IMethodSymbol method, IOperation operation) => method.DeclaringSyntaxReferences.All(reference => reference.SyntaxTree == operation.Syntax.SyntaxTree);
        bool Refused(IOperation operation, IMethodSymbol method, DataFlow flow)
            => operation switch {
                IPropertyReferenceOperation { Instance: { } receiver, Arguments: [var key] } read
                    => Incoming(receiver, flow) && !Checked(read, receiver, key.Value, flow) && !Selected(receiver, key.Value, flow),
                IInvocationOperation read when IsSame(method.ContainingType, binary) => Short(read, method, flow),
                IInvocationOperation parse when Parsed(method)
                    => parse.Arguments.FirstOrDefault(static argument => argument.Parameter?.Type is { SpecialType: SpecialType.System_String } or { IsRefLikeType: true })
                        is { Value: var text } && (Incoming(text, flow) || Listed(parse, text, flow)),
                IInvocationOperation add when IsOneOf(method.ContainingType, maps) => Repeated(add, flow),
                _ => false,
            };
        return [
            new AnalyzerAction.Operation([OperationKind.Invocation, OperationKind.PropertyReference], (operation, analysis) => {
                if (Throwing(operation) is not { } method) return;

                IMethodSymbol? candidate = siblings.GetOrAdd(method, Sibling);
                if (candidate is null && !IsInSource(method)) return;

                ISymbol within = analysis.ContainingSymbol.ContainingType ?? (ISymbol)host.Compilation.Assembly;
                ISymbol caller = EnclosingMember(analysis.ContainingSymbol);
                DataFlow flow = host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken);
                void Report(IMethodSymbol sibling) {
                    if (!IsSame(caller, sibling) && !(Parsed(method) && caller is IMethodSymbol outer && Parsed(outer))
                        && host.Compilation.IsSymbolAccessibleWithin(sibling, within))
                        analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.TrySibling, operation.Syntax.GetLocation(), operation.Syntax, sibling.Name));
                }

                if (candidate is { } sibling && Refused(operation, method, flow))
                    Report(sibling);
                else if (operation is IInvocationOperation { SemanticModel: { } model } called && IsInSource(method) && IsNonVirtual(method)
                    && called.Arguments.Any(argument => Incoming(argument.Value, flow))) {
                    if (!Local(method, called))
                        across.Held.Enqueue((called.Syntax.GetReference(), method.OriginalDefinition, within, caller));
                    else if (refusals.GetOrAdd(method.OriginalDefinition, held =>
                        Forwarding(held, tree => tree == model.SyntaxTree ? model : null, analysis.CancellationToken).FirstOrDefault()) is { } tried)
                        Report(tried);
                }
            }),
            new AnalyzerAction.CompilationEnd(() => across),
        ];
    }

    private static IEnumerable<IMethodSymbol> Forwarding(IMethodSymbol method, Func<SyntaxTree, SemanticModel?> model, CancellationToken token)
        => (from reference in method.DeclaringSyntaxReferences
            let declaration = model(reference.SyntaxTree)?.GetOperation(reference.GetSyntax(token), token) as IMethodBodyOperation
            select declaration?.BlockBody ?? declaration?.ExpressionBody)
            .OfType<IBlockOperation>().Select(body => RefusesWith(body, method)).OfType<IMethodSymbol>();

    private sealed class Across(CompilationStart host) : CompilationAnalyzer {
        internal ConcurrentQueue<(SyntaxReference Site, IMethodSymbol Method, ISymbol Within, ISymbol Caller)> Held { get; } = new();

        internal override ImmutableArray<OperationKind> Kinds => [];

        internal override void Analyze(IOperation found, OperationAnalysisContext analysis) { }

        internal override void End(CompilationAnalysisContext end) {
            foreach (Diagnostic finding in
                from groupRows in Held.GroupBy(static row => row.Method, SymbolEqualityComparer.Default)
                let method = groupRows.First().Method
                from sibling in Forwarding(method, host.Model, end.CancellationToken).Take(1)
                from row in groupRows
                where !IsSame(row.Caller, sibling) && end.Compilation.IsSymbolAccessibleWithin(sibling, row.Within)
                let site = row.Site.GetSyntax(end.CancellationToken)
                select Diagnostic.Create(Descriptors.TrySiblingAcross, site.GetLocation(), site, sibling.Name))
                end.ReportDiagnostic(finding);
        }
    }

    private static IMethodSymbol? Sibling(IMethodSymbol method)
        => (from candidate in method.ContainingType.GetMembers(method.MethodKind is MethodKind.PropertyGet
            ? nameof(IDictionary<,>.TryGetValue) : $"Try{method.Name}").OfType<IMethodSymbol>()
            where candidate.Arity == method.Arity && candidate.IsStatic == method.IsStatic
            let tried = candidate.IsGenericMethod ? candidate.Construct([.. method.TypeArguments]) : candidate
            where Compatible(method, tried) || (tried.Parameters.Length == method.Parameters.Length && Takes(method, tried)
                && SymbolEqualityComparer.Default.Equals(method.ReturnType, method.ContainingType) && SymbolEqualityComparer.Default.Equals(tried.ReturnType, method.ReturnType))
            select tried).FirstOrDefault();

    private static bool Compatible(IMethodSymbol method, IMethodSymbol tried)
        => tried is { ReturnType.SpecialType: SpecialType.System_Boolean, Parameters: [.., { RefKind: RefKind.Out, Type: var result }] }
        && tried.Parameters.Length == method.Parameters.Length + 1 && SymbolEqualityComparer.Default.Equals(result, method.ReturnType) && Takes(method, tried);

    private static bool Takes(IMethodSymbol method, IMethodSymbol tried)
        => method.Parameters.Zip(tried.Parameters, static (held, other) => held.RefKind == other.RefKind && SymbolEqualityComparer.Default.Equals(held.Type, other.Type))
            .All(static same => same);

    private static bool Incoming(IOperation value, DataFlow flow)
        => flow.ReachingDefinitions(SkipConversions(value)).Any(static origin => origin is IParameterReferenceOperation {
            Parameter.ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.Ordinary }
                or IMethodSymbol { MethodKind: MethodKind.Constructor, DeclaredAccessibility: not Accessibility.Private },
        });

    private static IInvocationOperation? Fed(IAnonymousFunctionOperation function)
        => function.Parent is IDelegateCreationOperation { Parent: IArgumentOperation { Parent: IInvocationOperation call } } ? call : null;

    private static IOperation? Drawn(IOperation element)
        => element switch {
            IVariableDeclaratorOperation { Parent: IForEachLoopOperation { Collection: var rows } } => rows,
            IParameterReferenceOperation { Parameter: { Ordinal: 0, ContainingSymbol: var owner } }
                when FirstAncestor<IAnonymousFunctionOperation>(element, held => IsSame(held.Symbol, owner)) is { } taker && Fed(taker) is { } step => Receiver(step),
            _ => null,
        };

    private static IOperation? Passed(IOperation rows, bool filtered)
        => rows is IInvocationOperation call && call.Arguments.All(argument => argument.Parameter?.Type is not INamedTypeSymbol { DelegateInvokeMethod: { } chosen }
            || (filtered && chosen.ReturnType.SpecialType is SpecialType.System_Boolean))
            ? Receiver(call) : null;

    private static bool SameOperand(IOperation first, IOperation second, DataFlow flow)
        => (SkipConversions(first), SkipConversions(second)) switch {
            ( { ConstantValue: { HasValue: true, Value: var a }, Type: var firstType }, { ConstantValue: { HasValue: true, Value: var b }, Type: var secondType })
                => SymbolEqualityComparer.Default.Equals(firstType, secondType) && Equals(a, b),
            (var a, var b) => flow.SameOrigin(a, b, static _ => true),
        };

    private static bool AtLeast(IOperation length, IOperation threshold, IOperation supplied, BinaryOperatorKind test, bool holds, int width, DataFlow flow)
        => length is IPropertyReferenceOperation { Instance: { } measured, Property.Name: nameof(ReadOnlySpan<>.Length) }
        && threshold.ConstantValue is { HasValue: true, Value: int limit }
        && SameOperand(supplied, measured, flow) && (test, holds) switch {
            (BinaryOperatorKind.GreaterThanOrEqual, true) or (BinaryOperatorKind.LessThan, false) => limit >= width,
            (BinaryOperatorKind.GreaterThan, true) or (BinaryOperatorKind.LessThanOrEqual, false) => limit >= width - 1,
            (BinaryOperatorKind.Equals, true) or (BinaryOperatorKind.NotEquals, false) => limit >= width,
            _ => false,
        };

    private static BinaryOperatorKind Reversed(BinaryOperatorKind test)
        => test switch {
            BinaryOperatorKind.GreaterThanOrEqual => BinaryOperatorKind.LessThanOrEqual,
            BinaryOperatorKind.GreaterThan => BinaryOperatorKind.LessThan,
            BinaryOperatorKind.LessThanOrEqual => BinaryOperatorKind.GreaterThanOrEqual,
            BinaryOperatorKind.LessThan => BinaryOperatorKind.GreaterThan,
            _ => test,
        };

    private static IMethodSymbol? RefusesWith(IBlockOperation body, IMethodSymbol method)
        => body.Operations switch {
            [IReturnOperation { ReturnedValue: { } value }] when SkipConversions(value) is IConditionalOperation choice => (choice, choice.WhenFalse),
            [IConditionalOperation branch, var next] when branch.WhenFalse is null => (branch, next),
            [IConditionalOperation branch] => (branch, branch.WhenFalse),
            _ => default,
        } is ( { Condition: var test, WhenTrue: var yes }, { } no)
        && (SkipConversions(test) is IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var negated }
            ? (negated, no, yes) : (test, yes, no)) is (IInvocationOperation {
                Instance: null or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }, TargetMethod: var tried,
            } condition, var result, var refusal)
        && tried.IsStatic == method.IsStatic && (tried.IsStatic || IsSame(tried.ContainingType, method.ContainingType)) && Compatible(method, tried)
        && Branch(refusal) is IThrowOperation
        && condition.Arguments.FirstOrDefault(argument => argument.Parameter?.Ordinal == method.Parameters.Length) is { Value: var output }
        && IsSame(Variable(Branch(result)), Variable(output is IDeclarationExpressionOperation declared ? declared.Expression : output))
        && condition.Arguments.All(argument => argument.Parameter?.Ordinal == method.Parameters.Length
            || (SkipConversions(argument.Value) is IParameterReferenceOperation held
                && held.Parameter.Ordinal == argument.Parameter?.Ordinal && IsSame(held.Parameter.ContainingSymbol, method)))
            ? tried
            : null;

    private static IOperation Branch(IOperation operation)
        => operation switch {
            IBlockOperation { Operations: [var only] } => Branch(only),
            IReturnOperation { ReturnedValue: { } value } => SkipConversions(value),
            _ => SkipConversions(operation),
        };
}
