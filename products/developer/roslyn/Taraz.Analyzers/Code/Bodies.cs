using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Collections.Immutable;
using System.Reflection;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DuplicateBodyAnalyzer() : RuleAnalyzer(Descriptors.s_duplicateBody) {

    // --- [MATCHING]

    private protected override IEnumerable<Rule> Rules(Compilation compilation) => [new Bodies(compilation.GetEntryPoint(default),
        Members(WellKnownTypeProvider.GetOrCreate(compilation).Resolved(typeof(MethodBase)), nameof(MethodBase.GetCurrentMethod)).SingleOrDefault())];

    private sealed record Bodies(IMethodSymbol? Entry, IMethodSymbol? CurrentMethod) : Rule {
        internal override void Register(CompilationStartAnalysisContext start)
            => start.RegisterSymbolStartAction(type => {
                if (type.Symbol is not INamedTypeSymbol owner || !owner.GetMembers().OfType<IMethodSymbol>().Where(Candidate).Skip(1).Any()) return;

                ConcurrentBag<Body> bodies = [];
                type.RegisterOperationBlockAction(block => {
                    if (block.OwningSymbol is IMethodSymbol method && !Same(method, Entry)
                        && Same(method.ContainingType, type.Symbol) && Read(method, block.OperationBlocks, CurrentMethod) is { } body)
                        bodies.Add(body);
                });
                type.RegisterSymbolEndAction(end => Emit(
                    from bucket in bodies.GroupBy(static body => (body.Method.IsStatic, body.Method.Parameters.Length, body.Steps.Length, body.Hash))
                    let ordered = bucket.OrderBy(static body => body.Method.Locations[0].SourceTree?.FilePath, StringComparer.Ordinal)
                        .ThenBy(static body => body.Method.Locations[0].SourceSpan.Start).ToArray()
                    from copy in ordered.Select(static (item, index) => (Item: item, Index: index))
                    let origin = ordered.Take(copy.Index).FirstOrDefault(other => copy.Item.Matches(other))
                    where origin is not null
                    select Diagnostic.Create(Descriptors.s_duplicateBody, copy.Item.Method.Locations[0], [origin.Method.Locations[0]], copy.Item.Method.Name, origin.Method.Name),
                    end.ReportDiagnostic));
            }, SymbolKind.NamedType);
    }

    private sealed record Body(IMethodSymbol Method, ImmutableArray<Step> Steps, int Hash) {
        internal bool Matches(Body other)
            => !string.Equals(Method.Name, other.Method.Name, StringComparison.Ordinal)
            && Method.IsReadOnly == other.Method.IsReadOnly
            && SymbolEqualityComparer.IncludeNullability.Equals(Method.ReturnType, other.Method.ReturnType)
            && Method.ReturnNullableAnnotation == other.Method.ReturnNullableAnnotation
            && Method.Parameters.Zip(other.Method.Parameters, static (left, right) => left.NullableAnnotation == right.NullableAnnotation
                && SymbolEqualityComparer.IncludeNullability.Equals(left.Type, right.Type))
                .All(static same => same)
            && Steps.SequenceEqual(other.Steps);
    }

    private readonly record struct Step(OperationKind Kind, int Children, ITypeSymbol? Type, ISymbol? Member, object? Detail) {
        public bool Equals(Step other)
            => Kind == other.Kind && Children == other.Children && SymbolEqualityComparer.IncludeNullability.Equals(Type, other.Type)
            && SymbolEqualityComparer.IncludeNullability.Equals(Member, other.Member) && Equals(Detail, other.Detail);

        public override int GetHashCode()
            => (Kind, Children, SymbolEqualityComparer.IncludeNullability.GetHashCode(Type), SymbolEqualityComparer.IncludeNullability.GetHashCode(Member), Detail).GetHashCode();
    }

    // --- [BINDINGS]

    private static bool Candidate(IMethodSymbol method)
        => method is {
            MethodKind: MethodKind.Ordinary, DeclaredAccessibility: Accessibility.Private or Accessibility.Internal,
            IsAsync: false, IsVirtual: false, IsOverride: false, IsPartialDefinition: false, PartialDefinitionPart: null, Arity: 0,
            ReturnsByRef: false, ReturnsByRefReadonly: false, ExplicitInterfaceImplementations.IsEmpty: true, IsImplicitlyDeclared: false
        };

    private static Body? Read(IMethodSymbol method, ImmutableArray<IOperation> blocks, IMethodSymbol? currentMethod)
        => Candidate(method)
        && method.GetAttributes().IsEmpty && method.GetReturnTypeAttributes().IsEmpty
        && method.Parameters.All(static parameter => parameter is { RefKind: RefKind.None, ScopedKind: ScopedKind.None, IsParams: false, IsOptional: false } && parameter.GetAttributes().IsEmpty)
        && blocks is [var held] && (held is IMethodBodyOperation body ? body.BlockBody ?? body.ExpressionBody : held as IBlockOperation) is { } root
        && root.DescendantsAndSelf().ToImmutableArray() is var operations
        && operations.Where(static step => step is IBinaryOperation or IUnaryOperation or IInvocationOperation or IObjectCreationOperation or IConditionalOperation or ISwitchExpressionOperation or IAssignmentOperation or IWithOperation or IInterpolationOperation)
            .Skip(1).Any()
        && method.Parameters.Cast<ISymbol>().Concat(operations.SelectMany(static operation => operation switch {
            IAnonymousFunctionOperation function => function.Symbol.Parameters.Cast<ISymbol>(),
            IVariableDeclaratorOperation local => [local.Symbol],
            ILocalReferenceOperation { IsDeclaration: true, Local: var local } => [local],
            IDeclarationPatternOperation { DeclaredSymbol: { } local } => [local],
            IRecursivePatternOperation { DeclaredSymbol: { } local } => [local],
            IListPatternOperation { DeclaredSymbol: { } local } => [local],
            _ => [],
        })).Distinct(SymbolEqualityComparer.Default).Select(static (item, index) => (Item: item, Index: index))
            .ToImmutableDictionary(static pair => pair.Item, static pair => pair.Index, SymbolEqualityComparer.Default) is var bindings
        && operations.Select(operation => Describe(operation, bindings, currentMethod)).ToImmutableArray() is var steps
        && steps.All(static step => step.Kind is not OperationKind.None)
            ? new Body(method, steps, steps.Aggregate(0, static (hash, step) => (hash, step).GetHashCode()))
            : null;

    private static Step Describe(IOperation operation, ImmutableDictionary<ISymbol, int> bindings, IMethodSymbol? currentMethod) {
        Step With(ISymbol? member = null, object? detail = null)
            => new(operation.Kind, operation.ChildOperations.Count, operation is IPatternOperation pattern ? pattern.NarrowedType : operation.Type, member, detail);
        Step Bound(ISymbol symbol, ITypeSymbol type, RefKind reference)
            => bindings.TryGetValue(symbol, out int ordinal) ? With(type, (ordinal, reference)) : default;
        return operation switch {
            IParameterReferenceOperation { Parameter: var held } => Bound(held, held.Type, held.RefKind),
            ILocalReferenceOperation { Local: var held } => Bound(held, held.Type, held.RefKind),
            IVariableDeclaratorOperation { Symbol: var held } => Bound(held, held.Type, held.RefKind),
            IInvocationOperation call when call.ConstrainedToType is null && !Same(call.TargetMethod, currentMethod) => With(call.TargetMethod, call.IsVirtual),
            IArgumentOperation { Parameter: { } parameter, InConversion.IsIdentity: true, OutConversion.IsIdentity: true } argument
                => With(parameter.Type, (parameter.Ordinal, parameter.RefKind, argument.ArgumentKind, argument.Syntax is ArgumentSyntax supplied ? supplied.RefKindKeyword.RawKind : 0)),
            IMemberReferenceOperation reference when reference is not IMethodReferenceOperation => With(reference.Member),
            IObjectCreationOperation { Constructor: { } constructor } => With(constructor),
            IWithOperation copy => With(copy.CloneMethod),
            IInstanceReferenceOperation instance => With(detail: (instance.ReferenceKind, instance.Syntax is BaseExpressionSyntax)),
            IBinaryOperation binary when binary.ConstrainedToType is null => With(binary.OperatorMethod, (binary.OperatorKind, binary.IsChecked, binary.IsLifted)),
            IUnaryOperation unary when unary.ConstrainedToType is null => With(unary.OperatorMethod, (unary.OperatorKind, unary.IsChecked, unary.IsLifted)),
            IConversionOperation { ConstrainedToType: null, Operand: not IAnonymousFunctionOperation } conversion
                => With(conversion.OperatorMethod, (conversion.IsChecked, conversion.IsTryCast)),
            ICoalesceOperation coalesce when coalesce.ValueConversion.IsIdentity => With(),
            IConditionalOperation conditional => With(detail: conditional.IsRef),
            ISimpleAssignmentOperation assignment => With(detail: assignment.IsRef),
            IAnonymousFunctionOperation { Symbol: { IsAsync: false } } => With(),
            ITypeOfOperation type => With(type.TypeOperand),
            IIsTypeOperation type => With(type.TypeOperand, type.IsNegated),
            IDeclarationPatternOperation { DeclaredSymbol: ILocalSymbol local } pattern => With(pattern.MatchedType, (bindings[local], pattern.MatchesNull)),
            IRecursivePatternOperation pattern
                => With(pattern.DeconstructSymbol, (pattern.MatchedType, pattern.DeclaredSymbol is { } symbol ? bindings[symbol] : -1, pattern.PropertySubpatterns.Length)),
            IListPatternOperation pattern
                => With(pattern.LengthSymbol, (pattern.IndexerSymbol, pattern.DeclaredSymbol is { } symbol ? bindings[symbol] : -1)),
            ISlicePatternOperation pattern => With(pattern.SliceSymbol),
            IRelationalPatternOperation pattern => With(detail: pattern.OperatorKind),
            IBinaryPatternOperation pattern => With(detail: pattern.OperatorKind),
            ITypePatternOperation pattern => With(pattern.MatchedType),
            ICollectionExpressionOperation collection => With(collection.ConstructMethod),
            IInterpolationOperation interpolation => With(detail: (interpolation.Alignment is not null, interpolation.FormatString is not null)),
            ILiteralOperation or INameOfOperation when operation.ConstantValue is { HasValue: true, Value: var constant } => With(detail: Literal(constant)),
            IBlockOperation or IReturnOperation or IExpressionStatementOperation
                or IVariableDeclarationGroupOperation or IVariableDeclarationOperation or IVariableInitializerOperation
                or IObjectOrCollectionInitializerOperation or IDefaultValueOperation or IArrayElementReferenceOperation
                or IArrayCreationOperation or IArrayInitializerOperation or IConditionalAccessOperation or IConditionalAccessInstanceOperation
                or IDelegateCreationOperation or ITranslatedQueryOperation or ITupleOperation or IIsPatternOperation or ISwitchExpressionOperation or ISwitchExpressionArmOperation
                or IDiscardPatternOperation or INegatedPatternOperation or IConstantPatternOperation or IPropertySubpatternOperation or IDeclarationExpressionOperation
                or IThrowOperation or IInterpolatedStringOperation or IInterpolatedStringTextOperation
                => With(),
            _ => default,
        };
    }

    private static object? Literal(object? value)
        => value switch {
            double number => BitConverter.DoubleToInt64Bits(number),
            float number => BitConverter.DoubleToInt64Bits(number),
            decimal number => decimal.GetBits(number) is [var a, var b, var c, var flags] ? (a, b, c, flags) : null,
            _ => value,
        };
}
