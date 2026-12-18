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
        Sentinels sentinels = new(host, host.Table(static start => new LanguageExtSymbols(start)), host.Table(static start => new ThinktectureSymbols(start)));
        IEnumerable<Diagnostic> ReportFallback(IOperation operation, OperationAnalysisContext _)
            => sentinels.EmptyFallback(operation) is { } empty
                ? [Diagnostic.Create(Descriptors.Sentinel, operation.Syntax.GetLocation(), operation.Syntax, empty.Syntax, sentinels.Remedy)]
                : [];
        return [
            new AnalyzerAction.Operation([OperationKind.Coalesce], ReportFallback),
            .. sentinels.FallbackMethods.IsEmpty ? [] : new AnalyzerAction[] { new AnalyzerAction.MemberReference(sentinels.FallbackMethods, ReportFallback) },
            new AnalyzerAction.OperationBlock(block =>
                from initializer in block.OperationBlocks.OfType<IParameterInitializerOperation>()
                where sentinels.IsReadAsAbsent(initializer, block.OperationBlocks)
                select Diagnostic.Create(
                    Descriptors.Sentinel, initializer.Parameter.Locations.FirstOrDefault(), initializer.Parameter.ContainingSymbol.Name, initializer.Value.Syntax, sentinels.Remedy)),
            new AnalyzerAction.CompilationEnd(() => new StoredSentinels(sentinels)),
        ];
    }

    private closed record Origin {
        internal sealed record Sentinel(SyntaxReference Value) : Origin;

        internal sealed record Member(ISymbol Symbol) : Origin;
    }

    private closed record Fact {
        internal sealed record Compared(ISymbol Member) : Fact;

        internal sealed record Stored(ISymbol Member, ISymbol Parameter) : Fact;

        internal sealed record Returned(ISymbol Member, ImmutableArray<Origin> Origins) : Fact;

        internal sealed record Created(SyntaxReference Site, string Name, ImmutableArray<(ISymbol? Member, ImmutableArray<Origin> Origins)> Values) : Fact;
    }

    private sealed class Sentinels(CompilationStart host, LanguageExtSymbols package, ThinktectureSymbols generated) {
        internal string Remedy { get; } = package.Option is null
            ? "a nullable or a case holding only the facts its path supplies"
            : "`Option`, a nullable, or a case holding only the facts its path supplies";

        internal ImmutableArray<ISymbol> FallbackMethods { get; } = [
            .. package.Fallbacks.Concat(package.Matches.Where(match => IsSame(match.ContainingType, package.Option))),
        ];

        private ImmutableArray<IParameterSymbol> Fallbacks { get; } = [
            .. package.Fallbacks.Concat(package.Matches.Where(match => IsSame(match.ContainingType, package.Option))).OfType<IMethodSymbol>().SelectMany(static method => method.Parameters)
                .Where(static parameter => parameter.Type is not INamedTypeSymbol { DelegateInvokeMethod.Parameters.Length: > 0 }),
        ];

        private ImmutableArray<INamedTypeSymbol> IdentityTypes { get; } =
            [.. new[] { host.Type(typeof(Guid)), host.Type(typeof(DateTime)), host.Type(typeof(DateTimeOffset)) }.OfType<INamedTypeSymbol>()];

        private ImmutableArray<ISymbol> Minimums { get; } = host.Members(
            $"F:{typeof(Guid).FullName}.{nameof(Guid.Empty)}", $"F:{typeof(DateTime).FullName}.{nameof(DateTime.MinValue)}",
            $"F:{typeof(DateTimeOffset).FullName}.{nameof(DateTimeOffset.MinValue)}");

        private ImmutableArray<ISymbol> EmptyText { get; } = host.Members($"F:{typeof(string).FullName}.Empty");

        private ImmutableArray<ISymbol> TextLength { get; } = host.Members($"P:{typeof(string).FullName}.{nameof(string.Length)}");

        private ImmutableArray<ISymbol> EmptyTests { get; } = host.Members(
            $"O:{typeof(string).FullName}.{nameof(string.IsNullOrEmpty)}", $"O:{typeof(string).FullName}.{nameof(string.IsNullOrWhiteSpace)}");

        private ImmutableArray<ISymbol> NaNTests { get; } = host.Members(
            $"O:{typeof(double).FullName}.{nameof(double.IsNaN)}", $"O:{typeof(float).FullName}.{nameof(float.IsNaN)}");

        private ImmutableArray<ISymbol> Concatenations { get; } = host.Members($"O:{typeof(string).FullName}.{nameof(string.Concat)}");

        private ImmutableArray<ISymbol> DefaultingReads { get; } = host.Members($"O:{typeof(Nullable<>).FullName}.{nameof(Nullable<>.GetValueOrDefault)}");

        private ImmutableArray<ISymbol> SentinelEquals { get; } = [
            .. GetMethods(host.Compilation.GetSpecialType(SpecialType.System_Object), nameof(Equals)),
            .. GetMethods(host.Type(typeof(IEquatable<>)), nameof(IEquatable<>.Equals)),
            .. host.Members(
                $"O:{typeof(string).FullName}.{nameof(string.Equals)}", $"O:{typeof(DateTime).FullName}.{nameof(DateTime.Equals)}",
                $"O:{typeof(DateTimeOffset).FullName}.{nameof(DateTimeOffset.Equals)}",
                $"O:{typeof(EqualityComparer<>).FullName}.{nameof(EqualityComparer<>.Equals)}", $"O:{typeof(IEqualityComparer<>).FullName}.{nameof(IEqualityComparer<>.Equals)}"),
        ];

        private ImmutableArray<INamedTypeSymbol> CallerAttributes { get; } = [
            .. new[] { host.Type(typeof(CallerArgumentExpressionAttribute)), host.Type(typeof(CallerMemberNameAttribute)), host.Type(typeof(CallerFilePathAttribute)) }
                .OfType<INamedTypeSymbol>(),
        ];

        // --- [FALLBACKS]

        internal IOperation? EmptyFallback(IOperation operation)
            => operation switch {
                ICoalesceOperation { Value: var value, WhenNull: var otherwise } when IsEmptyText(otherwise) && !IsConcatenated(operation) && !IsBoundaryConversion(operation, value)
                    => otherwise,
                IInvocationOperation call when call.Arguments.FirstOrDefault(argument => IsOneOf(argument.Parameter, Fallbacks)
                        && (Lambda(argument.Value) is { Body: var body } ? SingleOperation(body) : argument.Value) is { } result && IsEmptyText(result)) is { Value: var otherwise }
                    && !IsConcatenated(call) && !IsBoundaryConversion(call, Receiver(call))
                    => otherwise,
                _ => null,
            };

        private bool IsConcatenated(IOperation value)
            => IsTextOperand(value)
            || (ExplicitParent(value) is IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol: { RefKind: RefKind.None } local } }
                && References(value, local).OfType<ILocalReferenceOperation>().ToImmutableArray() is { IsEmpty: false } reads && reads.All(IsTextOperand));

        private bool IsTextOperand(IOperation value)
            => Iterate(value.Parent, static operation => operation.Parent)
                .FirstOrDefault(static operation => operation is not (IConversionOperation { OperatorMethod: null } or IConditionalOperation or IParenthesizedOperation)) switch {
                    IInterpolationOperation { Parent: IInterpolatedStringOperation { Type.SpecialType: SpecialType.System_String } }
                        or IBinaryOperation { OperatorKind: BinaryOperatorKind.Add, OperatorMethod: null, Type.SpecialType: SpecialType.System_String } => true,
                    IArgumentOperation { Parent: IInvocationOperation { TargetMethod: { Parameters.Length: > 1 } method } } => IsOneOf(method, Concatenations),
                    _ => false,
                };

        private static bool IsBoundaryConversion(IOperation value, IOperation? source)
            => value.Parent is IReturnOperation { Parent: IBlockOperation { Operations.Length: 1, Parent: IMethodBodyOperation } }
            && source is not null && SkipConversions(source) is IParameterReferenceOperation { Parameter.ContainingSymbol: IMethodSymbol { Parameters.Length: 1 } };

        private bool IsFallback(IOperation value)
            => ExplicitParent(value) switch {
                ICoalesceOperation { WhenNull: var otherwise } => SkipConversions(otherwise) == value,
                IArgumentOperation { Parameter: var parameter, Parent: var parent }
                    => IsOneOf(parameter, Fallbacks) || (parent is IInvocationOperation { TargetMethod: var method } && IsOneOf(method, DefaultingReads)),
                IReturnOperation result => FirstAncestor<IAnonymousFunctionOperation>(result, static _ => true)?.Parent is IDelegateCreationOperation handler && IsFallback(handler),
                _ => false,
            };

        // --- [DEFAULTS]

        internal bool IsReadAsAbsent(IParameterInitializerOperation initializer, ImmutableArray<IOperation> blocks)
            => initializer is {
                Parameter: { ContainingSymbol: IMethodSymbol { IsOverride: false } method } parameter, Value: var defaultValue,
            }
            && !ImplementsInterfaceMember(method)
            && !IsNullConstant(defaultValue)
            && !IsSame(parameter.Type, package.Option)
            && !parameter.GetAttributes().Any(attribute => IsOneOf(attribute.AttributeClass, CallerAttributes))
            && blocks.Where(static block => block is not (IAttributeOperation or IParameterInitializerOperation)).SelectMany(static block => block.DescendantsAndSelf())
                .ToImmutableArray() is var body
            && body.OfType<IConditionalOperation>().Any(conditional => conditional is { WhenTrue: var whenTrue, WhenFalse: { } whenFalse }
                && ContainingBody(conditional) == Root(conditional)
                && IsAbsentWhen(conditional.Condition, parameter, defaultValue) switch {
                    true => IsMissing(whenTrue) && IsCarried(whenFalse, parameter),
                    false => IsMissing(whenFalse) && IsCarried(whenTrue, parameter),
                    null => false,
                })
            && !body.OfType<IParameterReferenceOperation>().Any(reference => IsSame(reference.Parameter, parameter)
                && (IsWrite(reference) || reference.Parent is IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol.RefKind: not RefKind.None } }));

        private bool? IsAbsentWhen(IOperation condition, IParameterSymbol parameter, IOperation defaultValue)
            => SkipConversions(condition) switch {
                IBinaryOperation { OperatorKind: (BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals) and var kind, LeftOperand: var left, RightOperand: var right } test
                    when (test.OperatorMethod is null || IsOneOf(test.OperatorMethod.ContainingType, IdentityTypes))
                    && !Numeric.IsNaN(defaultValue)
                    && ((IsRead(left, parameter) && IsSameConstant(right, defaultValue)) || (IsRead(right, parameter) && IsSameConstant(left, defaultValue)))
                    => kind is BinaryOperatorKind.Equals,
                IIsPatternOperation { Value: var value, Pattern: var pattern } when IsRead(value, parameter)
                    && (pattern is INegatedPatternOperation negated ? negated.Pattern : pattern) is IConstantPatternOperation constant && IsSameConstant(constant.Value, defaultValue)
                    => pattern is IConstantPatternOperation,
                IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var operand } => !IsAbsentWhen(operand, parameter, defaultValue),
                IInvocationOperation { Arguments: [{ Value: var argument }], TargetMethod: var method }
                    when IsOneOf(method, EmptyTests) && IsRead(argument, parameter) && IsEmptyText(defaultValue) => true,
                _ => null,
            };

        private bool IsMissing(IOperation value)
            => IsNullConstant(value)
            || (IsSame(value.Type, package.Option) && SkipConversions(value) switch {
                IDefaultValueOperation => true,
                IConversionOperation { Operand: IMemberReferenceOperation { Member: var member } } => IsOneOf(member, package.Nones),
                IMemberReferenceOperation { Member: var member } => IsOneOf(member, package.Nones),
                _ => false,
            });

        private bool IsCarried(IOperation value, IParameterSymbol parameter)
            => IsRead(value, parameter)
            || (IsSame(value.Type, package.Option) && SkipConversions(value) switch {
                IConversionOperation { Operand: var operand, OperatorMethod.ContainingType: var owner } when IsSame(owner, package.Option) => IsRead(operand, parameter),
                IInvocationOperation { Arguments: [{ Value: var argument }], TargetMethod: var method } when IsOneOf(method, package.Somes) => IsRead(argument, parameter),
                _ => false,
            });

        private static bool IsRead(IOperation value, IParameterSymbol parameter) => IsSame(Variable(SkipConversions(value)), parameter);

        private bool IsSameConstant(IOperation value, IOperation defaultValue)
            => SymbolEqualityComparer.Default.Equals(value.Type, defaultValue.Type)
            && (value.ConstantValue is { HasValue: true, Value: var actual } && defaultValue.ConstantValue is { HasValue: true, Value: var expected }
                ? Equals(actual, expected)
                : (SkipConversions(value), SkipConversions(defaultValue)) is (IDefaultValueOperation, IDefaultValueOperation)
                    || (IsEmptyText(value) && IsEmptyText(defaultValue))
                    || (IsIdentityDefault(value) && IsIdentityDefault(defaultValue)));

        // --- [RECORDS]

        internal bool IsData(INamedTypeSymbol type) => type.IsRecord || ContainingSymbols(type.ContainingType).OfType<INamedTypeSymbol>().Any(generated.IsRegularUnion);

        internal bool ReplacesMissing(IOperation value)
            => value.Type?.SpecialType is not SpecialType.System_String && SkipConversions(value) switch {
                ICoalesceOperation => true,
                IInvocationOperation call => IsOneOf(call.TargetMethod, DefaultingReads) || call.Arguments.Any(argument => IsOneOf(argument.Parameter, Fallbacks)),
                _ => false,
            };

        internal ISymbol? ComparedMember(IOperation operation)
            => operation switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right }
                    => ComparedMember(left, right) ?? ComparedMember(right, left),
                IBinaryOperation { OperatorKind: BinaryOperatorKind.GreaterThan, LeftOperand: var left, RightOperand: var right } => LengthCompared(left, right),
                IBinaryOperation { OperatorKind: BinaryOperatorKind.LessThan, LeftOperand: var left, RightOperand: var right } => LengthCompared(right, left),
                IInvocationOperation { Instance: { } value, Arguments: [{ Value: var other }, ..] arguments, TargetMethod: var method }
                    when (arguments.Length is 1 || method.ContainingType.SpecialType is SpecialType.System_String)
                        && (method.Name is nameof(Equals) || !method.ExplicitInterfaceImplementations.IsEmpty)
                        && OverriddenOrImplementedMembers(method).Any(contract => IsOneOf(contract, SentinelEquals))
                    => ComparedMember(value, other),
                IInvocationOperation { Arguments: [{ Value: var first }, { Value: var second }, ..], TargetMethod: var method }
                    when (method.Name is nameof(Equals) || !method.ExplicitInterfaceImplementations.IsEmpty)
                        && OverriddenOrImplementedMembers(method).Any(contract => IsOneOf(contract, SentinelEquals))
                    => ComparedMember(first, second) ?? ComparedMember(second, first),
                IInvocationOperation { Arguments: [{ Value: var value }, ..], TargetMethod: var method } when IsOneOf(method, EmptyTests) || IsOneOf(method, NaNTests)
                    => ReferencedMember(value),
                IConstantPatternOperation { Value: var constant } pattern when MatchedValue(pattern) is { } value => ComparedMember(value, constant),
                IRelationalPatternOperation { OperatorKind: BinaryOperatorKind.GreaterThan or BinaryOperatorKind.LessThanOrEqual, Value: var constant } pattern
                    when MatchedValue(pattern) is { } value => ComparedMember(value, constant),
                _ => null,
            };

        private ISymbol? ComparedMember(IOperation value, IOperation other)
            => LengthCompared(value, other)
                ?? (IsEmptyText(other) || Numeric.IsNaN(other) || IsIdentityDefault(other) ? ReferencedMember(value) : null);

        private ISymbol? LengthCompared(IOperation value, IOperation other)
            => SkipConversions(value) is IPropertyReferenceOperation { Property: var property, Instance: { } text } && IsOneOf(property, TextLength)
                && other.ConstantValue is { HasValue: true, Value: 0 }
                    ? ReferencedMember(text)
                    : null;

        private static ISymbol? ReferencedMember(IOperation value) => (SkipConversions(value) as IMemberReferenceOperation)?.Member.OriginalDefinition;

        internal ImmutableArray<Origin> Origins(IOperation value, OperationAnalysisContext analysis)
            => (SkipConversions(value).Type is INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T, TypeArguments: [var underlying] }
                    ? underlying : SkipConversions(value).Type) is { } type
                && (type.SpecialType is SpecialType.System_String or SpecialType.System_Double or SpecialType.System_Single or SpecialType.System_Object
                    || type is ITypeParameterSymbol || IsOneOf(type, IdentityTypes))
                ? [
                    .. TraverseBreadthFirst([value], source => Sources(source, analysis)).Select(SkipConversions).SelectMany<IOperation, Origin>(source
                        => IsSentinel(source) ? [new Origin.Sentinel(source.Syntax.GetReference())]
                            : ReferencedMember(source) is { } member ? [new Origin.Member(member)]
                            : []),
                ]
                : [];

        private IEnumerable<IOperation> Sources(IOperation value, OperationAnalysisContext analysis)
            => SkipConversions(value) switch {
                var source when IsSentinel(source) => [],
                ILocalReferenceOperation local => host.Flow(local, analysis.GetControlFlowGraph(), analysis.CancellationToken).Definitions(local),
                IVariableDeclaratorOperation { Initializer.Value: var initial } => [initial],
                ISimpleAssignmentOperation { Value: var assigned } => [assigned],
                ICoalesceOperation { WhenNull: var otherwise } => [otherwise],
                IConditionalOperation { WhenTrue: var whenTrue, WhenFalse: { } whenFalse } => [whenTrue, whenFalse],
                ISwitchExpressionOperation { Arms: var arms } => arms.Select(static arm => arm.Value),
                IInvocationOperation { TargetMethod: var method, Arguments: [{ Value: var fallback }] } when IsOneOf(method, DefaultingReads) => [fallback],
                IInvocationOperation { Arguments: var arguments } => arguments.Where(argument => IsOneOf(argument.Parameter, Fallbacks)).Select(static argument => argument.Value),
                IDelegateCreationOperation { Target: IAnonymousFunctionOperation { Body: var body } } handler when IsFallback(handler) && SingleOperation(body) is { } result => [result],
                _ => [],
            };

        private bool IsSentinel(IOperation value)
            => IsIdentityDefault(value)
            || ((IsEmptyText(value) || Numeric.IsNaN(value)) && IsFallback(value))
            || (value is IInvocationOperation { TargetMethod: var method, Arguments.IsEmpty: true, Type: var type } && IsOneOf(method, DefaultingReads) && IsOneOf(type, IdentityTypes));

        private bool IsIdentityDefault(IOperation value)
            => SkipConversions(value) switch {
                IMemberReferenceOperation { Member: var member } => IsOneOf(member, Minimums),
                (IDefaultValueOperation or IObjectCreationOperation { Arguments.IsEmpty: true, Initializer: null }) and { Type: var type } => IsOneOf(type, IdentityTypes),
                _ => false,
            };

        private bool IsEmptyText(IOperation value)
            => SkipConversions(value) switch {
                { ConstantValue: { HasValue: true, Value: "" } } => true,
                IFieldReferenceOperation { Field: var field } => IsOneOf(field, EmptyText),
                _ => false,
            };
    }

    private sealed class StoredSentinels(Sentinels sentinels) : ScopeAnalyzer<Fact, CompilationAnalysisContext> {
        internal override ImmutableArray<OperationKind> Kinds
            => [
                OperationKind.Binary, OperationKind.Invocation, OperationKind.ConstantPattern, OperationKind.RelationalPattern, OperationKind.ObjectCreation, OperationKind.With,
                OperationKind.FieldInitializer, OperationKind.PropertyInitializer, OperationKind.Return, OperationKind.SimpleAssignment,
            ];

        protected override IEnumerable<Fact> Facts(IOperation operation, OperationAnalysisContext analysis)
            => operation switch {
                IFieldInitializerOperation { InitializedFields: var fields, Value: var value } => fields.Select(field => Initialized(field, value, analysis)),
                IPropertyInitializerOperation { InitializedProperties: var properties, Value: var value } => properties.Select(property => Initialized(property, value, analysis)),
                IReturnOperation { ReturnedValue: { } value } => analysis.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.PropertyGet, AssociatedSymbol: { } property }
                    && ContainingBody(operation) == Root(operation) ? [Initialized(property, value, analysis)] : [],
                ISimpleAssignmentOperation {
                    Target: IMemberReferenceOperation { Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }, Member: var member },
                    Value: var value,
                } when analysis.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.Constructor } && SkipConversions(value) is IParameterReferenceOperation
                    => [Initialized(member, value, analysis)],
                ISimpleAssignmentOperation { Target: IMemberReferenceOperation { Member: var member }, Value: var value, Parent: not IObjectOrCollectionInitializerOperation }
                    when IsInSource(member) && sentinels.ReplacesMissing(value) => Created(operation, member, [(member, value)], analysis),
                (IObjectCreationOperation or IWithOperation) and { Type: INamedTypeSymbol type } when sentinels.IsData(type) => Created(operation, type, [
                    .. operation.ChildOperations.OfType<IArgumentOperation>().Where(static argument => !argument.IsImplicit)
                        .Select(static argument => (argument.Parameter, argument.Value)),
                    .. operation.ChildOperations.OfType<IObjectOrCollectionInitializerOperation>().SelectMany(static initializer => initializer.Initializers)
                        .OfType<ISimpleAssignmentOperation>().Select(static assignment => (TargetSymbol(assignment.Target), assignment.Value)),
                ], analysis),
                _ => sentinels.ComparedMember(operation) is { } member ? [new Fact.Compared(member)] : [],
            };

        private Fact Initialized(ISymbol member, IOperation value, OperationAnalysisContext analysis)
            => SkipConversions(value) is IParameterReferenceOperation { Parameter: var parameter }
                ? new Fact.Stored(member.OriginalDefinition, parameter.OriginalDefinition)
                : new Fact.Returned(member.OriginalDefinition, sentinels.Origins(value, analysis));

        private IEnumerable<Fact> Created(
            IOperation operation, ISymbol target, ImmutableArray<(ISymbol? Member, IOperation Value)> values, OperationAnalysisContext analysis)
            => values.Select(value => (value.Member?.OriginalDefinition, Origins: sentinels.Origins(value.Value, analysis))).Where(static value => !value.Origins.IsEmpty)
                .ToImmutableArray() is { IsEmpty: false } traced
                ? [new Fact.Created(operation.Syntax.GetReference(), target.Name, traced)]
                : [];

        protected override IEnumerable<Diagnostic> Find(ImmutableArray<Fact> facts, CompilationAnalysisContext end) {
            ImmutableHashSet<ISymbol> compared = [with(SymbolEqualityComparer.Default), .. facts.OfType<Fact.Compared>().Select(static fact => fact.Member)];
            ILookup<ISymbol, ISymbol> stored = facts.OfType<Fact.Stored>().ToLookup(static fact => fact.Parameter, static fact => fact.Member, SymbolEqualityComparer.Default);
            ILookup<ISymbol, Origin> returned = facts.OfType<Fact.Returned>().SelectMany(static fact => fact.Origins.Select(origin => (fact.Member, Origin: origin)))
                .ToLookup(static row => row.Member, static row => row.Origin, SymbolEqualityComparer.Default);
            bool IsCompared(ISymbol? member)
                => member is IParameterSymbol parameter
                    ? parameter.ContainingType.GetMembers()
                        .Where(declared => declared.Locations.Any(location => location.IsInSource && parameter.Locations.Contains(location)))
                        .Concat(stored[parameter]).Any(compared.Contains)
                    : member is not null && compared.Contains(member);
            return
                from site in facts.OfType<Fact.Created>()
                from sentinel in site.Values.Where(value => IsCompared(value.Member))
                    .SelectMany(value => TraverseBreadthFirst(value.Origins, origin => origin is Origin.Member { Symbol: var member } ? returned[member] : []))
                    .OfType<Origin.Sentinel>().Take(1)
                select Diagnostic.Create(
                    Descriptors.SentinelRecord, site.Site.GetSyntax(end.CancellationToken).GetLocation(), site.Name, sentinel.Value.GetSyntax(end.CancellationToken), sentinels.Remedy);
        }
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DefaultComparisonRule() : CompilationStartAnalyzer(Descriptors.DefaultComparison) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? numberBase = host.Type("T:System.Numerics.INumberBase`1");
        string remedy = host.Table(static start => new LanguageExtSymbols(start)).Option is null
            ? "return a nullable value from its producer and match `null`"
            : "return absence from its producer as `Option<A>` and match `None`";
        bool CanBeValueType(ITypeSymbol? type)
            => type is ITypeParameterSymbol { IsReferenceType: false } parameter
            && (numberBase is null || !parameter.ConstraintTypes.Any(constraint => IsSame(constraint, numberBase) || constraint.AllInterfaces.Any(contract => IsSame(contract, numberBase))));
        IEnumerable<Diagnostic> Compared(IOperation comparison, ImmutableArray<IOperation> operands, OperationAnalysisContext analysis)
            => operands.Any(static operand => SkipConversions(operand).Type is ITypeParameterSymbol)
            && operands.Any(operand => SkipConversions(operand) switch {
                IDefaultValueOperation direct => CanBeValueType(direct.Type),
                ILocalReferenceOperation or IParameterReferenceOperation or IConditionalOperation or ICoalesceOperation or ISwitchExpressionOperation
                    or IConditionalAccessOperation or IConversionOperation { OperatorMethod: null }
                    => host.Flow(operand, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(operand) is { IsEmpty: false } origins
                        && origins.All(origin => origin is IDefaultValueOperation && CanBeValueType(origin.Type)),
                _ => false,
            })
                ? [Diagnostic.Create(Descriptors.DefaultComparison, comparison.Syntax.GetLocation(), comparison.Syntax, remedy)]
                : [];
        return [
            new AnalyzerAction.Operation([OperationKind.Binary], (operation, analysis)
                => operation is IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right }
                    ? Compared(operation, [left, right], analysis)
                    : []),
            new AnalyzerAction.MemberReference(
                host.Members(
                    $"O:{typeof(object).FullName}.{nameof(object.Equals)}", $"O:{typeof(object).FullName}.{nameof(ReferenceEquals)}",
                    $"O:{typeof(EqualityComparer<>).FullName}.{nameof(EqualityComparer<>.Equals)}", $"O:{typeof(Comparer<>).FullName}.{nameof(Comparer<>.Compare)}",
                    $"O:{typeof(IEquatable<>).FullName}.{nameof(IEquatable<>.Equals)}", $"O:{typeof(IEqualityComparer<>).FullName}.{nameof(IEqualityComparer<>.Equals)}",
                    $"O:{typeof(IComparer<>).FullName}.{nameof(IComparer<>.Compare)}"),
                (operation, analysis) => operation is IInvocationOperation call
                    ? Compared(
                        call,
                        call is { Instance: { } instance, Arguments: [{ Value: var other }] } ? [instance, other] : [.. call.Arguments.Select(static argument => argument.Value)],
                        analysis)
                    : []),
        ];
    }
}
