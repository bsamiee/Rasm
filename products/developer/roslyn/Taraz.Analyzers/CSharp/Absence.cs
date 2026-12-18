using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Analyzers.LanguageExt;
using Taraz.Analyzers.Thinktecture;

namespace Taraz.Analyzers.CSharp;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SentinelRule() : CompilationStartAnalyzer(Descriptors.Sentinel, Descriptors.SentinelRecord) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        Sentinels known = host.Table(static held => new Sentinels(held));
        return [
            new AnalyzerAction.Operation([OperationKind.Coalesce, OperationKind.Invocation], (found, analysis) => {
                if (known.Fallback(found) is { } absent)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.Sentinel, found.Syntax.GetLocation(), found.Syntax, absent.Syntax));
            }),
            new AnalyzerAction.OperationBlock(block => {
                foreach (IParameterInitializerOperation initializer in block.OperationBlocks.OfType<IParameterInitializerOperation>().Where(held
                    => known.Decoded(held, block.OperationBlocks)))
                    block.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.Sentinel, initializer.Parameter.Locations.FirstOrDefault(), initializer.Parameter.ContainingSymbol.Name, initializer.Value.Syntax));
            }),
            new AnalyzerAction.CompilationEnd(() => new Records(known)),
        ];
    }

    private abstract record Reach {
        internal sealed record Absent(SyntaxReference Value, bool Text) : Reach;

        internal sealed record Follow(ISymbol Member) : Reach;
    }

    private sealed class Sentinels(CompilationStart host) {
        private readonly ConcurrentDictionary<INamedTypeSymbol, bool> _data = new(SymbolEqualityComparer.Default);

        private readonly ThinktectureSymbols _generated = host.Table(static held => new ThinktectureSymbols(held));

        private readonly INamedTypeSymbol _text = host.Compilation.GetSpecialType(SpecialType.System_String);

        private LanguageExtSymbols Package { get; } = host.Table(static held => new LanguageExtSymbols(held));

        private ImmutableArray<IParameterSymbol> Fallbacks { get; } = Fallen(host.Table(static held => new LanguageExtSymbols(held)).Option);

        private ImmutableArray<INamedTypeSymbol> Moments { get; } =
            [.. new[] { host.Type(typeof(Guid)), host.Type(typeof(DateTime)), host.Type(typeof(DateTimeOffset)) }.OfType<INamedTypeSymbol>()];

        private ImmutableArray<ISymbol> Earliest { get; } = host.Members(
            $"F:{typeof(Guid).FullName}.{nameof(Guid.Empty)}", $"F:{typeof(DateTime).FullName}.{nameof(DateTime.MinValue)}",
            $"F:{typeof(DateTimeOffset).FullName}.{nameof(DateTimeOffset.MinValue)}");

        private ImmutableArray<ISymbol> Undefined { get; } = host.Members($"F:{typeof(double).FullName}.{nameof(double.NaN)}", $"F:{typeof(float).FullName}.{nameof(float.NaN)}");

        private ImmutableArray<ISymbol> Blank { get; } = host.Members("F:System.String.Empty");

        private ImmutableArray<ISymbol> Length { get; } = host.Members($"P:{typeof(string).FullName}.{nameof(string.Length)}");

        private ImmutableArray<IMethodSymbol> Blanks { get; }
            = Members(host.Compilation.GetSpecialType(SpecialType.System_String), nameof(string.IsNullOrEmpty), nameof(string.IsNullOrWhiteSpace));

        private ImmutableArray<IMethodSymbol> Concats { get; } = Members(host.Compilation.GetSpecialType(SpecialType.System_String), nameof(string.Concat));

        private ImmutableArray<INamedTypeSymbol> Callers { get; } = [
            .. new[] { host.Type(typeof(CallerArgumentExpressionAttribute)), host.Type(typeof(CallerMemberNameAttribute)), host.Type(typeof(CallerFilePathAttribute)) }
                .OfType<INamedTypeSymbol>(),
        ];

        // --- [FALLBACKS]

        internal IOperation? Fallback(IOperation found)
            => found switch {
                ICoalesceOperation { Value: var value, WhenNull: var otherwise } when Empty(otherwise) && !Spliced(found) && !Converted(found, value) => otherwise,
                IInvocationOperation call when call.Arguments.FirstOrDefault(argument
                    => Among(argument.Parameter, Fallbacks) && Yielded(argument.Value)) is { Value: var otherwise }
                    && !Spliced(call) && !Converted(call, Receiver(call)) => otherwise,
                _ => null,
            };

        private bool Yielded(IOperation value) => Empty(value) || (Lambda(value) is { Body: var body } && Sole(body) is { } returned && Empty(returned));

        private bool Spliced(IOperation value)
            => Conjoined(value)
            || (Consumer(value) is IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol: { RefKind: RefKind.None } local } }
                && References(value, local).OfType<ILocalReferenceOperation>().All(Conjoined));

        private bool Conjoined(IOperation use)
            => Chain(use.Parent, static held => held.Parent)
                .FirstOrDefault(static held => held is not (IConversionOperation { OperatorMethod: null } or IConditionalOperation or IParenthesizedOperation)) switch {
                    IInterpolationOperation { Parent: IInterpolatedStringOperation { Type.SpecialType: SpecialType.System_String } }
                        or IBinaryOperation { OperatorKind: BinaryOperatorKind.Add, OperatorMethod: null, Type.SpecialType: SpecialType.System_String } => true,
                    IArgumentOperation { Parent: IInvocationOperation { TargetMethod: { Parameters.Length: > 1 } concat } } => Among(concat, Concats),
                    _ => false,
                };

        private static bool Converted(IOperation value, IOperation? receiver)
            => value.Parent is IReturnOperation { Parent: IBlockOperation { Operations.Length: 1, Parent: IMethodBodyOperation } }
            && receiver is not null && Stripped(receiver) is IParameterReferenceOperation { Parameter.ContainingSymbol: IMethodSymbol { Parameters.Length: 1 } };

        private static ImmutableArray<IParameterSymbol> Fallen(INamedTypeSymbol? option)
            => [
                .. Members(option, "IfNone").SelectMany(static method => method.Parameters),
                .. Members(option, "Match").SelectMany(static method => method.Parameters)
                    .Where(static parameter => parameter.Type is not INamedTypeSymbol { DelegateInvokeMethod.Parameters.Length: > 0 }),
            ];

        // --- [DEFAULTS]

        internal bool Decoded(IParameterInitializerOperation initializer, ImmutableArray<IOperation> blocks)
            => initializer.Parameter is { ContainingSymbol: IMethodSymbol { IsOverride: false, ExplicitInterfaceImplementations.IsEmpty: true } } parameter
            && !Null(initializer.Value)
            && !Same(parameter.Type, Package.Option)
            && !parameter.GetAttributes().Any(attribute => Among(attribute.AttributeClass, Callers))
            && Decodes(parameter, initializer.Value, [
                .. blocks.Where(static root => root is not (IAttributeOperation or IParameterInitializerOperation)).SelectMany(static root => root.DescendantsAndSelf()),
            ]);

        private bool Decodes(IParameterSymbol parameter, IOperation fallback, ImmutableArray<IOperation> body)
            => body.OfType<IConditionalOperation>().Any(conditional => Extent(conditional) == Root(conditional)
                    && conditional.WhenFalse is { } alternative
                    && AbsentWhen(conditional.Condition, parameter, fallback) is { } absent
                    && Missing(absent ? conditional.WhenTrue : alternative)
                    && Held(absent ? alternative : conditional.WhenTrue, parameter))
                && !body.OfType<IParameterReferenceOperation>().Any(reference => Same(reference.Parameter, parameter)
                    && (Written(reference) || reference.Parent is IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol.RefKind: not RefKind.None } }));

        private bool? AbsentWhen(IOperation condition, IParameterSymbol parameter, IOperation fallback)
            => Stripped(condition) switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals } test
                    when (test.OperatorMethod is null || Among(test.OperatorMethod.ContainingType, Moments))
                    && fallback.ConstantValue is not { HasValue: true, Value: double.NaN or float.NaN }
                    && ((Reads(test.LeftOperand, parameter) && Defaulted(test.RightOperand, fallback))
                        || (Reads(test.RightOperand, parameter) && Defaulted(test.LeftOperand, fallback)))
                    => test.OperatorKind is BinaryOperatorKind.Equals,
                IIsPatternOperation { Value: var value, Pattern: IConstantPatternOperation constant } when Reads(value, parameter) && Defaulted(constant.Value, fallback) => true,
                IIsPatternOperation { Value: var value, Pattern: INegatedPatternOperation { Pattern: IConstantPatternOperation constant } }
                    when Reads(value, parameter) && Defaulted(constant.Value, fallback) => false,
                IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var test } => !AbsentWhen(test, parameter, fallback),
                IInvocationOperation { Arguments: [var argument] } call when Among(call.TargetMethod, Blanks) && Reads(argument.Value, parameter) && Empty(fallback) => true,
                _ => null,
            };

        private bool Missing(IOperation value)
            => Null(value)
            || (Same(value.Type, Package.Option) && Stripped(value) switch {
                IDefaultValueOperation => true,
                IConversionOperation { Operand: IMemberReferenceOperation { Member: var member } } => Among(member, Package.Nones),
                IMemberReferenceOperation { Member: var member } => Among(member, Package.Nones),
                _ => false,
            });

        private bool Held(IOperation value, IParameterSymbol parameter)
            => Reads(value, parameter)
            || (Same(value.Type, Package.Option) && Stripped(value) switch {
                IConversionOperation { Operand: var source, OperatorMethod.ContainingType: var owner } when Same(owner, Package.Option) => Reads(source, parameter),
                IInvocationOperation { Arguments: [var argument] } call when Among(call.TargetMethod, Package.Somes) => Reads(argument.Value, parameter),
                _ => false,
            });

        private static bool Reads(IOperation value, IParameterSymbol parameter) => Same(Variable(Stripped(value)), parameter);

        private static bool Defaulted(IOperation compared, IOperation fallback)
            => SymbolEqualityComparer.Default.Equals(compared.Type, fallback.Type)
            && (compared.ConstantValue is { HasValue: true, Value: var actual } && fallback.ConstantValue is { HasValue: true, Value: var expected }
                ? Equals(actual, expected)
                : (Stripped(compared), Stripped(fallback)) is (IDefaultValueOperation, IDefaultValueOperation));

        // --- [RECORDS]

        internal bool Data(INamedTypeSymbol made)
            => _data.GetOrAdd(made, held => held.IsRecord || Containers(held.ContainingType).OfType<INamedTypeSymbol>().Any(_generated.RegularUnion));

        internal ISymbol? Tested(IOperation found)
            => found switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right } when Empty(right)
                    => Compared(left),
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right } when Empty(left)
                    => Compared(right),
                IBinaryOperation {
                    OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals,
                    LeftOperand: IPropertyReferenceOperation { Property: var measured, Instance: { } instance }, RightOperand.ConstantValue: { HasValue: true, Value: 0 },
                } when Among(measured, Length) => Compared(instance),
                IBinaryOperation {
                    OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals,
                    RightOperand: IPropertyReferenceOperation { Property: var measured, Instance: { } instance }, LeftOperand.ConstantValue: { HasValue: true, Value: 0 },
                } when Among(measured, Length) => Compared(instance),
                IInvocationOperation { Arguments: [{ Value: var tested }, ..] } call when Among(call.TargetMethod, Blanks) => Compared(tested),
                IIsPatternOperation {
                    Value: IPropertyReferenceOperation { Property: var measured, Instance: { } instance },
                    Pattern: IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: 0 } }
                        or INegatedPatternOperation { Pattern: IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: 0 } } }
                        or IRelationalPatternOperation { Value.ConstantValue: { HasValue: true, Value: 0 } },
                } when Among(measured, Length) => Compared(instance),
                IIsPatternOperation { Pattern: IConstantPatternOperation { Value: var constant }, Value: var tested } when Empty(constant) => Compared(tested),
                IPropertySubpatternOperation { Pattern: IConstantPatternOperation { Value: var constant }, Member: IMemberReferenceOperation { Member: var member } }
                    when Empty(constant) => member,
                _ => null,
            };

        internal ImmutableArray<Reach> Behind(IOperation value, OperationAnalysisContext analysis)
            => [.. Reached([value], held => Earlier(held, analysis)).SelectMany(Ending)];

        private IEnumerable<IOperation> Earlier(IOperation held, OperationAnalysisContext analysis)
            => Stripped(held) switch {
                var value when Absence(value) is not null => [],
                ILocalReferenceOperation read => host.Flow(read, analysis.GetControlFlowGraph(), analysis.CancellationToken).Definitions(read).Select(Given).OfType<IOperation>(),
                ICoalesceOperation { WhenNull: var otherwise } => [otherwise],
                IConditionalOperation { WhenTrue: var chosen, WhenFalse: { } otherwise } => [chosen, otherwise],
                ISwitchExpressionOperation { Arms: var arms } => arms.Select(static arm => arm.Value),
                IInvocationOperation { Arguments: var arguments } => arguments.Where(argument => Among(argument.Parameter, Fallbacks)).Select(static argument => argument.Value),
                IDelegateCreationOperation { Target: IAnonymousFunctionOperation { Body: var body } }
                    when held.Parent is IArgumentOperation { Parameter: var parameter } && Among(parameter, Fallbacks)
                    => [body],
                IBlockOperation body when Sole(body) is { } returned => [returned],
                _ => [],
            };

        private IEnumerable<Reach> Ending(IOperation held)
            => Stripped(held) switch {
                var value when Absence(value) is { } text => [new Reach.Absent(value.Syntax.GetReference(), text)],
                IMemberReferenceOperation { Member: var member } => [new Reach.Follow(member.OriginalDefinition)],
                _ => [],
            };

        private bool? Absence(IOperation value)
            => value switch {
                _ when Empty(value) => true,
                IMemberReferenceOperation { Member: var member }
                    when Among(member, Earliest) || (Among(member, Undefined) && Consumer(value) is ICoalesceOperation { WhenNull: var otherwise } && Stripped(otherwise) == value)
                    => false,
                IDefaultValueOperation or IObjectCreationOperation { Arguments.IsEmpty: true, Initializer: null } when Among(value.Type, Moments) => false,
                _ => null,
            };

        private bool Empty(IOperation value)
            => Stripped(value) switch {
                { ConstantValue: { HasValue: true, Value: "" } } => true,
                IFieldReferenceOperation { Field: var field } => Among(field, Blank),
                _ => false,
            };

        private static ISymbol? Compared(IOperation value) => Stripped(value) is IMemberReferenceOperation { Member: var member } ? member : null;

        private static IOperation? Given(IOperation write)
            => write switch {
                IVariableDeclaratorOperation { Initializer.Value: var value } => value,
                ISimpleAssignmentOperation { Value: var value } => value,
                _ => null,
            };
    }

    private sealed class Records(Sentinels known) : CompilationAnalyzer {
        private readonly ConcurrentDictionary<ISymbol, byte> _tested = new(SymbolEqualityComparer.Default);

        private readonly ConcurrentQueue<(ISymbol Member, ISymbol Parameter)> _holders = new();

        private readonly ConcurrentQueue<(ISymbol Member, ImmutableArray<Reach> Reaches)> _bodies = new();

        private readonly ConcurrentQueue<(SyntaxReference Site, ISymbol Made, int Order, ISymbol? Member, ImmutableArray<Reach> Reaches)> _values = new();

        internal override ImmutableArray<OperationKind> Kinds => [
            OperationKind.Binary, OperationKind.Invocation, OperationKind.IsPattern, OperationKind.PropertySubpattern, OperationKind.ObjectCreation, OperationKind.With,
            OperationKind.FieldInitializer, OperationKind.PropertyInitializer, OperationKind.Return, OperationKind.SimpleAssignment,
        ];

        internal override void Analyze(IOperation found, OperationAnalysisContext analysis) {
            if (known.Tested(found) is { } member) _tested.TryAdd(member.OriginalDefinition, 0);
            foreach ((ISymbol Member, ISymbol Parameter) held in Held(found, analysis.ContainingSymbol)) _holders.Enqueue(held);
            foreach ((ISymbol Member, ImmutableArray<Reach> Reaches) body in Bodies(found, analysis.ContainingSymbol)
                .Select(row => (row.Member, Reaches: known.Behind(row.Value, analysis))).Where(static row => !row.Reaches.IsEmpty))
                _bodies.Enqueue(body);
            foreach ((SyntaxReference Site, ISymbol Made, int Order, ISymbol? Member, ImmutableArray<Reach> Reaches) value in Sites(found)
                .Select(row => (row.Site, row.Made, row.Order, row.Member, Reaches: known.Behind(row.Value, analysis))).Where(static row => !row.Reaches.IsEmpty))
                _values.Enqueue(value);
        }

        internal override void End(CompilationAnalysisContext end) {
            ILookup<ISymbol, Reach> bodies = _bodies.SelectMany(static row => row.Reaches.Select(reach => (row.Member, Reach: reach)))
                .ToLookup(static row => row.Member, static row => row.Reach, SymbolEqualityComparer.Default);
            ILookup<ISymbol, ISymbol> holders = _holders.ToLookup(static row => row.Parameter, static row => row.Member, SymbolEqualityComparer.Default);
            foreach ((SyntaxReference site, ISymbol made, Reach.Absent absent) in _values.GroupBy(static row => row.Site).SelectMany(rows => rows.OrderBy(static row => row.Order)
                .SelectMany(row => Reached(row.Reaches, reach => reach is Reach.Follow { Member: var member } ? bodies[member] : [])
                    .OfType<Reach.Absent>().Where(held => !held.Text || Tested(row.Member, holders)).Select(held => (row.Site, row.Made, held)))
                .Take(1)))
                end.ReportDiagnostic(Diagnostic.Create(
                    Descriptors.SentinelRecord, site.GetSyntax(end.CancellationToken).GetLocation(), made.Name, absent.Value.GetSyntax(end.CancellationToken)));
        }

        private bool Tested(ISymbol? member, ILookup<ISymbol, ISymbol> holders)
            => member is IParameterSymbol parameter
                ? parameter.ContainingType.GetMembers().Where(held => held is IFieldSymbol or IPropertySymbol && Declares(held, parameter))
                    .Concat(holders[parameter]).Any(held => _tested.ContainsKey(held.OriginalDefinition))
                : member is not null && _tested.ContainsKey(member);

        private static bool Declares(ISymbol held, IParameterSymbol parameter)
            => held.DeclaringSyntaxReferences.Any(declared => parameter.DeclaringSyntaxReferences.Any(own => own.SyntaxTree == declared.SyntaxTree && own.Span == declared.Span));

        private static IEnumerable<(ISymbol Member, ISymbol Parameter)> Held(IOperation found, ISymbol owner)
            => found switch {
                IFieldInitializerOperation { InitializedFields: var fields, Value: var value } when Stripped(value) is IParameterReferenceOperation { Parameter: var parameter }
                    => fields.Select(field => ((ISymbol)field.OriginalDefinition, (ISymbol)parameter.OriginalDefinition)),
                IPropertyInitializerOperation { InitializedProperties: var properties, Value: var value }
                    when Stripped(value) is IParameterReferenceOperation { Parameter: var parameter }
                    => properties.Select(property => ((ISymbol)property.OriginalDefinition, (ISymbol)parameter.OriginalDefinition)),
                ISimpleAssignmentOperation {
                    Target: IMemberReferenceOperation {
                        Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }, Member: var member,
                    }, Value: var value
                } when owner is IMethodSymbol { MethodKind: MethodKind.Constructor }
                    && Stripped(value) is IParameterReferenceOperation { Parameter: var parameter }
                    => [(member.OriginalDefinition, parameter.OriginalDefinition)],
                _ => [],
            };

        private static IEnumerable<(ISymbol Member, IOperation Value)> Bodies(IOperation found, ISymbol owner)
            => found switch {
                IFieldInitializerOperation { InitializedFields: var fields, Value: var value } => fields.Select(field => ((ISymbol)field.OriginalDefinition, value)),
                IPropertyInitializerOperation { InitializedProperties: var properties, Value: var value }
                    => properties.Select(property => ((ISymbol)property.OriginalDefinition, value)),
                IReturnOperation { ReturnedValue: { } value } when owner is IMethodSymbol { MethodKind: MethodKind.PropertyGet, AssociatedSymbol: { } property }
                    && !Inside<IAnonymousFunctionOperation>(found) && !Inside<ILocalFunctionOperation>(found) => [(property.OriginalDefinition, value)],
                _ => [],
            };

        private IEnumerable<(SyntaxReference Site, ISymbol Made, int Order, ISymbol? Member, IOperation Value)> Sites(IOperation found)
            => found is IObjectCreationOperation or IWithOperation && found.Type is INamedTypeSymbol made && known.Data(made)
                && found.Syntax.GetReference() is var site ? Values(found).Select((value, order) => (site, (ISymbol)made, order, value.Member, value.Value)) : [];

        private static IEnumerable<(ISymbol? Member, IOperation Value)> Values(IOperation site)
            => site.ChildOperations.OfType<IArgumentOperation>().Where(static argument => !argument.IsImplicit)
                .Select(static argument => ((ISymbol?)argument.Parameter?.OriginalDefinition, argument.Value))
                .Concat(
                    from assignment in site.ChildOperations.OfType<IObjectOrCollectionInitializerOperation>().SelectMany(static initializer
                        => initializer.Initializers).OfType<ISimpleAssignmentOperation>()
                    let member = (assignment.Target as IMemberReferenceOperation)?.Member.OriginalDefinition
                    where member is not null
                    select (member, assignment.Value));
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class NullForgivingRule() : CompilationStartAnalyzer(Descriptors.NullForgiving) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        string remedy = host.Table(static held => new LanguageExtSymbols(held)).Prelude is null
            ? "test it for null where it is read"
            : "lift it through `Optional` into `Option` or `Fin` with the failure it stands for";
        return [new AnalyzerAction.SyntaxNode([SyntaxKind.SuppressNullableWarningExpression], (node, analysis) => {
            if (node is PostfixUnaryExpressionSyntax { Operand: var operand } forgiven && Annotated(operand, analysis) && !Hosted(forgiven, analysis))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.NullForgiving, forgiven.GetLocation(), forgiven, remedy));
        })];
    }

    private static bool Annotated(ExpressionSyntax operand, SyntaxNodeAnalysisContext analysis)
        => analysis.SemanticModel.GetSymbolInfo(Chain(operand, static expression
            => (expression as ParenthesizedExpressionSyntax)?.Expression).Last(), analysis.CancellationToken).Symbol
            switch {
                IMethodSymbol method => method.ReturnNullableAnnotation is NullableAnnotation.Annotated,
                IPropertySymbol property => property.NullableAnnotation is NullableAnnotation.Annotated,
                _ => false,
            };

    private static bool Hosted(PostfixUnaryExpressionSyntax forgiven, SyntaxNodeAnalysisContext analysis)
        => Chain(forgiven.Parent, static parent => parent is ParenthesizedExpressionSyntax ? parent.Parent : null).LastOrDefault() switch {
            AssignmentExpressionSyntax { Left: var left, Right: var right } when right.Span.Contains(forgiven.Span)
                && analysis.SemanticModel.GetSymbolInfo(left, analysis.CancellationToken).Symbol
                    is IParameterSymbol { RefKind: RefKind.Out, ContainingSymbol: var owner, Ordinal: var ordinal }
                => Barred(owner, signature => signature.Parameters.ElementAtOrDefault(ordinal) is { NullableAnnotation: not NullableAnnotation.Annotated }),
            ReturnStatementSyntax or ArrowExpressionClauseSyntax
                => Barred(analysis.SemanticModel.GetEnclosingSymbol(forgiven.SpanStart, analysis.CancellationToken), static signature
                    => signature.ReturnNullableAnnotation is not NullableAnnotation.Annotated),
            _ => false,
        };

    private static bool Barred(ISymbol? member, Func<IMethodSymbol, bool> barsNull)
        => member is IMethodSymbol method && Fulfills(method, contract => contract is IMethodSymbol signature
            && (!Same(signature, method) || method.IsOverride || !method.ExplicitInterfaceImplementations.IsEmpty)
            && barsNull(signature));
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DefaultComparisonRule() : CompilationStartAnalyzer(Descriptors.DefaultComparison) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        Comparisons compared = host.Table(static held => new Comparisons(held));
        return [
            new AnalyzerAction.Operation([OperationKind.Binary], (found, analysis) => {
                if (found is IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right }
                    && ((compared.Generic(Stripped(left).Type) && compared.Absent(right, analysis)) || (compared.Generic(Stripped(right).Type) && compared.Absent(left, analysis))))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.DefaultComparison, found.Syntax.GetLocation(), found.Syntax));
            }),
            new AnalyzerAction.MemberReference(compared.Members, (found, analysis) => {
                if (found is IInvocationOperation call && compared.Generic(call) && call.Arguments.Any(argument => compared.Absent(argument.Value, analysis)))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.DefaultComparison, call.Syntax.GetLocation(), call.Syntax));
            }),
        ];
    }

    private sealed class Comparisons(CompilationStart host) {
        private readonly ImmutableArray<INamedTypeSymbol> _numbers = [.. host.Members("T:System.Numerics.INumberBase`1").OfType<INamedTypeSymbol>()];

        internal ImmutableArray<ISymbol> Members { get; } = [
            .. SymbolFacts.Members(host.Compilation.GetSpecialType(SpecialType.System_Object), nameof(Equals), nameof(ReferenceEquals)),
            .. SymbolFacts.Members(host.Type(typeof(EqualityComparer<>)), nameof(EqualityComparer<>.Equals)),
            .. SymbolFacts.Members(host.Type(typeof(Comparer<>)), nameof(Comparer<>.Compare)),
            .. SymbolFacts.Members(host.Type(typeof(IEquatable<>)), nameof(IEquatable<>.Equals)),
            .. SymbolFacts.Members(host.Type(typeof(IEqualityComparer<>)), nameof(IEqualityComparer<>.Equals)),
            .. SymbolFacts.Members(host.Type(typeof(IComparer<>)), nameof(IComparer<>.Compare)),
        ];

        internal bool Generic(ITypeSymbol? type)
            => type is ITypeParameterSymbol { HasReferenceTypeConstraint: false } parameter
            && !parameter.ConstraintTypes.Any(constraint => Among(constraint, _numbers) || constraint.AllInterfaces.Any(contract => Among(contract, _numbers)));

        internal bool Generic(IInvocationOperation call)
            => (call.TargetMethod.ContainingType is { TypeArguments: [var element] } && Generic(element))
            || (call.Instance is { } instance && Generic(Stripped(instance).Type)) || call.Arguments.Any(argument => Generic(Stripped(argument.Value).Type));

        internal bool Absent(IOperation value, OperationAnalysisContext analysis)
            => host.Flow(value, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(value) is { IsEmpty: false } origins
            && origins.All(origin => origin is IDefaultValueOperation { Type: var type } && Generic(type));
    }
}
