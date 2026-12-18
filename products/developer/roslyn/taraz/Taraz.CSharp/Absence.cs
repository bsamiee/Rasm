using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.LanguageExt;
using Taraz.CSharp.Thinktecture;

namespace Taraz.CSharp;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SentinelRule() : CompilationStartAnalyzer(Descriptors.Sentinel, Descriptors.SentinelRecord) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        Sentinels known = host.Table(static held => new Sentinels(held));
        return [
            new AnalyzerAction.Operation([OperationKind.Coalesce, OperationKind.Invocation], (found, analysis) => {
                if (known.Fallback(found) is { } absent)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.Sentinel, found.Syntax.GetLocation(), found.Syntax, absent.Syntax, known.Remedy));
            }),
            new AnalyzerAction.OperationBlock(block => {
                foreach (IParameterInitializerOperation initializer in block.OperationBlocks.OfType<IParameterInitializerOperation>().Where(held
                    => known.Decoded(held, block.OperationBlocks)))
                    block.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.Sentinel, initializer.Parameter.Locations.FirstOrDefault(), initializer.Parameter.ContainingSymbol.Name, initializer.Value.Syntax,
                        known.Remedy));
            }),
            new AnalyzerAction.CompilationEnd(() => new Records(known)),
        ];
    }

    private abstract record Reach {
        internal sealed record Absent(SyntaxReference Value) : Reach;

        internal sealed record Follow(ISymbol Member) : Reach;
    }

    private sealed class Sentinels(CompilationStart host) {
        private readonly ConcurrentDictionary<INamedTypeSymbol, bool> _data = new(SymbolEqualityComparer.Default);

        private readonly ThinktectureSymbols _generated = host.Table(static held => new ThinktectureSymbols(held));

        private LanguageExtSymbols Package { get; } = host.Table(static held => new LanguageExtSymbols(held));

        internal string Remedy
            => Package.Option is null
                ? "a nullable or a case holding only the facts its path supplies"
                : "`Option`, a nullable, or a case holding only the facts its path supplies";

        private ImmutableArray<IParameterSymbol> Fallbacks { get; } = Fallen(host.Table(static held => new LanguageExtSymbols(held)).Option);

        private ImmutableArray<INamedTypeSymbol> Moments { get; } =
            [.. new[] { host.Type(typeof(Guid)), host.Type(typeof(DateTime)), host.Type(typeof(DateTimeOffset)) }.OfType<INamedTypeSymbol>()];

        private ImmutableArray<ISymbol> Earliest { get; } = host.Members(
            $"F:{typeof(Guid).FullName}.{nameof(Guid.Empty)}", $"F:{typeof(DateTime).FullName}.{nameof(DateTime.MinValue)}",
            $"F:{typeof(DateTimeOffset).FullName}.{nameof(DateTimeOffset.MinValue)}");

        private ImmutableArray<ISymbol> Undefined { get; } = host.Members($"F:{typeof(double).FullName}.{nameof(double.NaN)}", $"F:{typeof(float).FullName}.{nameof(float.NaN)}");

        private ImmutableArray<ISymbol> Blank { get; } = host.Members("F:System.String.Empty");

        private ImmutableArray<ISymbol> Length { get; } = host.Members($"P:{typeof(string).FullName}.{nameof(string.Length)}");

        private ImmutableArray<ISymbol> Blanks { get; } = host.Members(
            $"O:{typeof(string).FullName}.{nameof(string.IsNullOrEmpty)}", $"O:{typeof(string).FullName}.{nameof(string.IsNullOrWhiteSpace)}");

        private ImmutableArray<ISymbol> Concats { get; } = host.Members($"O:{typeof(string).FullName}.{nameof(string.Concat)}");

        private ImmutableArray<ISymbol> NaNTests { get; } = host.Members(
            $"O:{typeof(double).FullName}.{nameof(double.IsNaN)}", $"O:{typeof(float).FullName}.{nameof(float.IsNaN)}");

        private ImmutableArray<ISymbol> Defaulting { get; } = host.Members("M:System.Nullable`1.GetValueOrDefault");

        private ImmutableArray<INamedTypeSymbol> Callers { get; } = [
            .. new[] { host.Type(typeof(CallerArgumentExpressionAttribute)), host.Type(typeof(CallerMemberNameAttribute)), host.Type(typeof(CallerFilePathAttribute)) }
                .OfType<INamedTypeSymbol>(),
        ];

        // --- [FALLBACKS]

        internal IOperation? Fallback(IOperation found)
            => found switch {
                ICoalesceOperation { Value: var value, WhenNull: var otherwise } when Empty(otherwise) && !Spliced(found) && !Converted(found, value) => otherwise,
                IInvocationOperation call when call.Arguments.FirstOrDefault(argument
                    => IsOneOf(argument.Parameter, Fallbacks) && Yielded(argument.Value)) is { Value: var otherwise }
                    && !Spliced(call) && !Converted(call, Receiver(call)) => otherwise,
                _ => null,
            };

        private bool Yielded(IOperation value) => Empty(value) || (Lambda(value) is { Body: var body } && SingleOperation(body) is { } returned && Empty(returned));

        private bool Spliced(IOperation value)
            => Conjoined(value)
            || (ExplicitParent(value) is IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol: { RefKind: RefKind.None } local } }
                && References(value, local).OfType<ILocalReferenceOperation>().All(Conjoined));

        private bool Conjoined(IOperation use)
            => Iterate(use.Parent, static held => held.Parent)
                .FirstOrDefault(static held => held is not (IConversionOperation { OperatorMethod: null } or IConditionalOperation or IParenthesizedOperation)) switch {
                    IInterpolationOperation { Parent: IInterpolatedStringOperation { Type.SpecialType: SpecialType.System_String } }
                        or IBinaryOperation { OperatorKind: BinaryOperatorKind.Add, OperatorMethod: null, Type.SpecialType: SpecialType.System_String } => true,
                    IArgumentOperation { Parent: IInvocationOperation { TargetMethod: { Parameters.Length: > 1 } concat } } => IsOneOf(concat, Concats),
                    _ => false,
                };

        private static bool Converted(IOperation value, IOperation? receiver)
            => value.Parent is IReturnOperation { Parent: IBlockOperation { Operations.Length: 1, Parent: IMethodBodyOperation } }
            && receiver is not null && SkipConversions(receiver) is IParameterReferenceOperation { Parameter.ContainingSymbol: IMethodSymbol { Parameters.Length: 1 } };

        private static ImmutableArray<IParameterSymbol> Fallen(INamedTypeSymbol? option)
            => [
                .. GetMethods(option, "IfNone").SelectMany(static method => method.Parameters),
                .. GetMethods(option, "Match").SelectMany(static method => method.Parameters)
                    .Where(static parameter => parameter.Type is not INamedTypeSymbol { DelegateInvokeMethod.Parameters.Length: > 0 }),
            ];

        // --- [DEFAULTS]

        internal bool Decoded(IParameterInitializerOperation initializer, ImmutableArray<IOperation> blocks)
            => initializer.Parameter is { ContainingSymbol: IMethodSymbol { IsOverride: false, ExplicitInterfaceImplementations.IsEmpty: true } } parameter
            && !IsNullConstant(initializer.Value)
            && !IsSame(parameter.Type, Package.Option)
            && !parameter.GetAttributes().Any(attribute => IsOneOf(attribute.AttributeClass, Callers))
            && Decodes(parameter, initializer.Value, [
                .. blocks.Where(static root => root is not (IAttributeOperation or IParameterInitializerOperation)).SelectMany(static root => root.DescendantsAndSelf()),
            ]);

        private bool Decodes(IParameterSymbol parameter, IOperation fallback, ImmutableArray<IOperation> body)
            => body.OfType<IConditionalOperation>().Any(conditional => ContainingBody(conditional) == Root(conditional)
                    && conditional.WhenFalse is { } alternative
                    && AbsentWhen(conditional.Condition, parameter, fallback) is { } absent
                    && Missing(absent ? conditional.WhenTrue : alternative)
                    && Held(absent ? alternative : conditional.WhenTrue, parameter))
                && !body.OfType<IParameterReferenceOperation>().Any(reference => IsSame(reference.Parameter, parameter)
                    && (IsWrite(reference) || reference.Parent is IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol.RefKind: not RefKind.None } }));

        private bool? AbsentWhen(IOperation condition, IParameterSymbol parameter, IOperation fallback)
            => SkipConversions(condition) switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals } test
                    when (test.OperatorMethod is null || IsOneOf(test.OperatorMethod.ContainingType, Moments))
                    && !NaN(fallback)
                    && ((Reads(test.LeftOperand, parameter) && Defaulted(test.RightOperand, fallback))
                        || (Reads(test.RightOperand, parameter) && Defaulted(test.LeftOperand, fallback)))
                    => test.OperatorKind is BinaryOperatorKind.Equals,
                IIsPatternOperation { Value: var value, Pattern: IConstantPatternOperation constant } when Reads(value, parameter) && Defaulted(constant.Value, fallback) => true,
                IIsPatternOperation { Value: var value, Pattern: INegatedPatternOperation { Pattern: IConstantPatternOperation constant } }
                    when Reads(value, parameter) && Defaulted(constant.Value, fallback) => false,
                IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var test } => !AbsentWhen(test, parameter, fallback),
                IInvocationOperation { Arguments: [var argument] } call when IsOneOf(call.TargetMethod, Blanks) && Reads(argument.Value, parameter) && Empty(fallback) => true,
                _ => null,
            };

        private bool Missing(IOperation value)
            => IsNullConstant(value)
            || (IsSame(value.Type, Package.Option) && SkipConversions(value) switch {
                IDefaultValueOperation => true,
                IConversionOperation { Operand: IMemberReferenceOperation { Member: var member } } => IsOneOf(member, Package.Nones),
                IMemberReferenceOperation { Member: var member } => IsOneOf(member, Package.Nones),
                _ => false,
            });

        private bool Held(IOperation value, IParameterSymbol parameter)
            => Reads(value, parameter)
            || (IsSame(value.Type, Package.Option) && SkipConversions(value) switch {
                IConversionOperation { Operand: var source, OperatorMethod.ContainingType: var owner } when IsSame(owner, Package.Option) => Reads(source, parameter),
                IInvocationOperation { Arguments: [var argument] } call when IsOneOf(call.TargetMethod, Package.Somes) => Reads(argument.Value, parameter),
                _ => false,
            });

        private static bool Reads(IOperation value, IParameterSymbol parameter) => IsSame(Variable(SkipConversions(value)), parameter);

        private static bool Defaulted(IOperation compared, IOperation fallback)
            => SymbolEqualityComparer.Default.Equals(compared.Type, fallback.Type)
            && (compared.ConstantValue is { HasValue: true, Value: var actual } && fallback.ConstantValue is { HasValue: true, Value: var expected }
                ? Equals(actual, expected)
                : (SkipConversions(compared), SkipConversions(fallback)) is (IDefaultValueOperation, IDefaultValueOperation));

        // --- [RECORDS]

        internal bool Data(INamedTypeSymbol made) => _data.GetOrAdd(made, held => held.IsRecord || ContainingSymbols(held.ContainingType).OfType<INamedTypeSymbol>().Any(_generated.RegularUnion));

        internal ISymbol? Tested(IOperation found)
            => found switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right } when Vacant(right)
                    => Compared(left),
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right } when Vacant(left)
                    => Compared(right),
                IBinaryOperation {
                    OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals,
                    LeftOperand: IPropertyReferenceOperation { Property: var measured, Instance: { } instance }, RightOperand.ConstantValue: { HasValue: true, Value: 0 },
                } when IsOneOf(measured, Length) => Compared(instance),
                IBinaryOperation {
                    OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals,
                    RightOperand: IPropertyReferenceOperation { Property: var measured, Instance: { } instance }, LeftOperand.ConstantValue: { HasValue: true, Value: 0 },
                } when IsOneOf(measured, Length) => Compared(instance),
                IInvocationOperation { Arguments: [{ Value: var tested }, ..] } call when IsOneOf(call.TargetMethod, Blanks) || IsOneOf(call.TargetMethod, NaNTests) => Compared(tested),
                IInvocationOperation { Instance: { } tested, Arguments: [{ Value: var other }, ..] } call when IsOneOf(call.TargetMethod.ContainingType, Moments) && Vacant(other)
                    => Compared(tested),
                IIsPatternOperation {
                    Value: IPropertyReferenceOperation { Property: var measured, Instance: { } instance },
                    Pattern: IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: 0 } }
                        or INegatedPatternOperation { Pattern: IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: 0 } } }
                        or IRelationalPatternOperation { Value.ConstantValue: { HasValue: true, Value: 0 } },
                } when IsOneOf(measured, Length) => Compared(instance),
                IIsPatternOperation { Pattern: IConstantPatternOperation { Value: var constant }, Value: var tested } when Empty(constant) || NaN(constant) => Compared(tested),
                IPropertySubpatternOperation { Pattern: IConstantPatternOperation { Value: var constant }, Member: IMemberReferenceOperation { Member: var member } }
                    when Empty(constant) || NaN(constant) => member,
                _ => null,
            };

        internal ImmutableArray<Reach> Behind(IOperation value, OperationAnalysisContext analysis) => [.. TraverseBreadthFirst([value], held => Earlier(held, analysis)).SelectMany(Ending)];

        private IEnumerable<IOperation> Earlier(IOperation held, OperationAnalysisContext analysis)
            => SkipConversions(held) switch {
                var value when Absence(value) => [],
                ILocalReferenceOperation read => host.Flow(read, analysis.GetControlFlowGraph(), analysis.CancellationToken).Definitions(read).Select(Given).OfType<IOperation>(),
                ICoalesceOperation { WhenNull: var otherwise } => [otherwise],
                IConditionalOperation { WhenTrue: var chosen, WhenFalse: { } otherwise } => [chosen, otherwise],
                ISwitchExpressionOperation { Arms: var arms } => arms.Select(static arm => arm.Value),
                IInvocationOperation { Arguments: var arguments } => arguments.Where(argument => IsOneOf(argument.Parameter, Fallbacks)).Select(static argument => argument.Value),
                IDelegateCreationOperation { Target: IAnonymousFunctionOperation { Body: var body } }
                    when held.Parent is IArgumentOperation { Parameter: var parameter } && IsOneOf(parameter, Fallbacks)
                    => [body],
                IBlockOperation body when SingleOperation(body) is { } returned => [returned],
                _ => [],
            };

        private IEnumerable<Reach> Ending(IOperation held)
            => SkipConversions(held) switch {
                var value when Absence(value) => [new Reach.Absent(value.Syntax.GetReference())],
                IMemberReferenceOperation { Member: var member } => [new Reach.Follow(member.OriginalDefinition)],
                _ => [],
            };

        internal bool Collapsed(IOperation value)
            => value.Type?.SpecialType is not SpecialType.System_String && SkipConversions(value) switch {
                ICoalesceOperation => true,
                IInvocationOperation call => IsOneOf(call.TargetMethod, Defaulting) || call.Arguments.Any(argument => IsOneOf(argument.Parameter, Fallbacks)),
                _ => false,
            };

        private bool Absence(IOperation value)
            => Vacant(value) || value switch {
                IMemberReferenceOperation { Member: var member } when IsOneOf(member, Undefined) => ExplicitParent(value) switch {
                    ICoalesceOperation { WhenNull: var otherwise } => SkipConversions(otherwise) == value,
                    IArgumentOperation { Parameter: var parameter } => IsOneOf(parameter, Fallbacks),
                    _ => false,
                },
                IInvocationOperation { TargetMethod: var method, Type: var type } => IsOneOf(method, Defaulting) && IsOneOf(type, Moments),
                _ => false,
            };

        private bool Vacant(IOperation value)
            => Empty(value) || SkipConversions(value) switch {
                IMemberReferenceOperation { Member: var member } => IsOneOf(member, Earliest),
                (IDefaultValueOperation or IObjectCreationOperation { Arguments.IsEmpty: true, Initializer: null }) and { Type: var type } => IsOneOf(type, Moments),
                _ => false,
            };

        private static bool NaN(IOperation value) => value.ConstantValue is { HasValue: true, Value: double.NaN or float.NaN };

        private bool Empty(IOperation value)
            => SkipConversions(value) switch {
                { ConstantValue: { HasValue: true, Value: "" } } => true,
                IFieldReferenceOperation { Field: var field } => IsOneOf(field, Blank),
                _ => false,
            };

        private static ISymbol? Compared(IOperation value) => SkipConversions(value) is IMemberReferenceOperation { Member: var member } ? member : null;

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

        internal override ImmutableArray<OperationKind> Kinds
            => [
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
            foreach ((SyntaxReference site, ISymbol made, Reach.Absent absent) in _values.Where(row => Tested(row.Member, holders)).GroupBy(static row => row.Site)
                .SelectMany(rows => rows.OrderBy(static row => row.Order)
                .SelectMany(row => TraverseBreadthFirst(row.Reaches, reach => reach is Reach.Follow { Member: var member } ? bodies[member] : [])
                    .OfType<Reach.Absent>().Select(held => (row.Site, row.Made, held)))
                .Take(1)))
                end.ReportDiagnostic(Diagnostic.Create(
                    Descriptors.SentinelRecord, site.GetSyntax(end.CancellationToken).GetLocation(), made.Name, absent.Value.GetSyntax(end.CancellationToken), known.Remedy));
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
                IFieldInitializerOperation { InitializedFields: var fields, Value: var value } when SkipConversions(value) is IParameterReferenceOperation { Parameter: var parameter }
                    => fields.Select(field => ((ISymbol)field.OriginalDefinition, (ISymbol)parameter.OriginalDefinition)),
                IPropertyInitializerOperation { InitializedProperties: var properties, Value: var value }
                    when SkipConversions(value) is IParameterReferenceOperation { Parameter: var parameter }
                    => properties.Select(property => ((ISymbol)property.OriginalDefinition, (ISymbol)parameter.OriginalDefinition)),
                ISimpleAssignmentOperation {
                    Target: IMemberReferenceOperation {
                        Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }, Member: var member,
                    }, Value: var value,
                } when owner is IMethodSymbol { MethodKind: MethodKind.Constructor }
                    && SkipConversions(value) is IParameterReferenceOperation { Parameter: var parameter }
                    => [(member.OriginalDefinition, parameter.OriginalDefinition)],
                _ => [],
            };

        private static IEnumerable<(ISymbol Member, IOperation Value)> Bodies(IOperation found, ISymbol owner)
            => found switch {
                IFieldInitializerOperation { InitializedFields: var fields, Value: var value } => fields.Select(field => ((ISymbol)field.OriginalDefinition, value)),
                IPropertyInitializerOperation { InitializedProperties: var properties, Value: var value }
                    => properties.Select(property => ((ISymbol)property.OriginalDefinition, value)),
                IReturnOperation { ReturnedValue: { } value } when owner is IMethodSymbol { MethodKind: MethodKind.PropertyGet, AssociatedSymbol: { } property }
                    && !IsInside<IAnonymousFunctionOperation>(found) && !IsInside<ILocalFunctionOperation>(found) => [(property.OriginalDefinition, value)],
                _ => [],
            };

        private IEnumerable<(SyntaxReference Site, ISymbol Made, int Order, ISymbol? Member, IOperation Value)> Sites(IOperation found)
            => found switch {
                ISimpleAssignmentOperation { Target: IMemberReferenceOperation { Member: var member }, Value: var value, Parent: not IObjectOrCollectionInitializerOperation }
                    when IsInSource(member) && known.Collapsed(value) => [(found.Syntax.GetReference(), member, 0, member.OriginalDefinition, value)],
                (IObjectCreationOperation or IWithOperation) and { Type: INamedTypeSymbol made } when known.Data(made) && found.Syntax.GetReference() is var site
                    => Values(found).Select((value, order) => (site, (ISymbol)made, order, value.Member, value.Value)),
                _ => [],
            };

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
public sealed class DefaultComparisonRule() : CompilationStartAnalyzer(Descriptors.DefaultComparison) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        Comparisons compared = host.Table(static held => new Comparisons(held));
        string remedy = host.Table(static held => new LanguageExtSymbols(held)).Option is null
            ? "return a nullable value from its producer and match `null`"
            : "return absence from its producer as `Option<A>` and match `None`";
        return [
            new AnalyzerAction.Operation([OperationKind.Binary], (found, analysis) => {
                if (found is IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right }
                    && ((compared.Generic(SkipConversions(left).Type) && compared.Absent(right, analysis)) || (compared.Generic(SkipConversions(right).Type) && compared.Absent(left, analysis))))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.DefaultComparison, found.Syntax.GetLocation(), found.Syntax, remedy));
            }),
            new AnalyzerAction.MemberReference(compared.Members, (found, analysis) => {
                if (found is IInvocationOperation call && compared.Generic(call) && call.Arguments.Any(argument => compared.Absent(argument.Value, analysis)))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.DefaultComparison, call.Syntax.GetLocation(), call.Syntax, remedy));
            }),
        ];
    }

    private sealed class Comparisons(CompilationStart host) {
        private readonly ImmutableArray<INamedTypeSymbol> _numbers = [.. host.Members("T:System.Numerics.INumberBase`1").OfType<INamedTypeSymbol>()];

        internal ImmutableArray<ISymbol> Members { get; } = [
            .. SymbolFacts.GetMethods(host.Compilation.GetSpecialType(SpecialType.System_Object), nameof(Equals), nameof(ReferenceEquals)),
            .. SymbolFacts.GetMethods(host.Type(typeof(EqualityComparer<>)), nameof(EqualityComparer<>.Equals)),
            .. SymbolFacts.GetMethods(host.Type(typeof(Comparer<>)), nameof(Comparer<>.Compare)),
            .. SymbolFacts.GetMethods(host.Type(typeof(IEquatable<>)), nameof(IEquatable<>.Equals)),
            .. SymbolFacts.GetMethods(host.Type(typeof(IEqualityComparer<>)), nameof(IEqualityComparer<>.Equals)),
            .. SymbolFacts.GetMethods(host.Type(typeof(IComparer<>)), nameof(IComparer<>.Compare)),
        ];

        internal bool Generic(ITypeSymbol? type)
            => type is ITypeParameterSymbol { IsReferenceType: false } parameter
            && !parameter.ConstraintTypes.Any(constraint => IsOneOf(constraint, _numbers) || constraint.AllInterfaces.Any(contract => IsOneOf(contract, _numbers)));

        internal bool Generic(IInvocationOperation call)
            => (call.TargetMethod.ContainingType is { TypeArguments: [var element] } && Generic(element))
            || (call.Instance is { } instance && Generic(SkipConversions(instance).Type)) || call.Arguments.Any(argument => Generic(SkipConversions(argument.Value).Type));

        internal bool Absent(IOperation value, OperationAnalysisContext analysis)
            => host.Flow(value, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(value) is { IsEmpty: false } origins
            && origins.All(origin => origin is IDefaultValueOperation { Type: var type } && Generic(type));
    }
}
