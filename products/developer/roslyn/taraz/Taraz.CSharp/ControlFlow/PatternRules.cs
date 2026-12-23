using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.CSharp.ControlFlow;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TypeParameterTestRule() : CompilationStartAnalyzer(Descriptors.TypeParameterTest) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? typeClass = host.Type(typeof(Type));
        ImmutableArray<IMethodSymbol> typeReads = GetMethods(host.Compilation.GetSpecialType(SpecialType.System_Object), nameof(GetType));

        ITypeParameterSymbol? Parameter(IOperation value)
            => SkipConversions(value) switch {
                ITypeOfOperation { TypeOperand: ITypeParameterSymbol parameter } => parameter,
                IInvocationOperation { Instance: { } instance } call when IsOneOf(call.TargetMethod, typeReads) && SkipConversions(instance).Type is ITypeParameterSymbol parameter => parameter,
                _ => null,
            };

        (IOperation Site, ITypeSymbol? Input, ITypeSymbol? Target) Test(IOperation operation, OperationAnalysisContext analysis)
            => operation switch {
                IPatternOperation pattern => (pattern.Parent is IIsPatternOperation test ? test : pattern, pattern.InputType, TypePatterns.MatchedType(pattern)),
                IIsTypeOperation test => (test, SkipConversions(test.ValueOperand).Type, test.TypeOperand),
                IConversionOperation { IsTryCast: true } cast => (cast, SkipConversions(cast.Operand).Type, cast.Type),
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right }
                    when IsSame(left.Type, typeClass) && IsSame(right.Type, typeClass)
                    && ((SkipConversions(left), SkipConversions(right)) switch {
                        (ITypeOfOperation { TypeOperand: INamedTypeSymbol type }, var other) => (type, other),
                        (var other, ITypeOfOperation { TypeOperand: INamedTypeSymbol type }) => (type, other),
                        _ => default,
                    }) is ( { } target, { } compared) && IsInSource(target)
                    => (operation, Parameter(compared) ?? (host.Flow(compared, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(compared)
                        .Select(Parameter).Distinct(SymbolEqualityComparer.Default).Take(2).ToArray() is [ITypeParameterSymbol single] ? single : null), target),
                _ => (operation, null, null),
            };
        return [
            new AnalyzerAction.Operation([
                OperationKind.DeclarationPattern, OperationKind.TypePattern, OperationKind.RecursivePattern, OperationKind.IsType, OperationKind.Conversion, OperationKind.Binary,
            ], (operation, analysis) => Test(operation, analysis) is (var site, ITypeParameterSymbol parameter,
                INamedTypeSymbol { TypeKind: TypeKind.Class or TypeKind.Struct, IsAbstract: false } type)
                && IsInSource(type) && !IsCapturedAsSyntax(site, host) && parameter.ConstraintTypes.Any(constraint => IsInSource(constraint)
                    && BaseTypesAndSelf(type).Concat(type.AllInterfaces).Contains(constraint, SymbolEqualityComparer.Default))
                && OverriddenOrImplementedMembers(AssociatedMember(EnclosingMember(analysis.ContainingSymbol))).All(IsInSource)
                    ? [Diagnostic.Create(Descriptors.TypeParameterTest, site.Syntax.GetLocation(), site.Syntax, parameter.Name, type.Name)]
                    : []),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class NamedValueRule() : CompilationStartAnalyzer(Descriptors.NamedValue) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [
            new AnalyzerAction.Operation([OperationKind.SwitchExpression], (operation, analysis) => operation is ISwitchExpressionOperation {
                IsExhaustive: true, Arms: [{ Guard: null } arm], Value: var subject, SemanticModel: { } model,
                Syntax: SwitchExpressionSyntax { GoverningExpression: var governing, Arms: [{ Expression: var result }] } choice,
            } && !IsCapturedAsSyntax(operation, host) && (arm switch {
                { Pattern: IDiscardPatternOperation } when IsSideEffectFree(subject)
                    => Descriptors.NamedValue.TryWith(choice.GetLocation(), model, [Edits.Replace(choice, $"{result}")], analysis.CancellationToken, governing, "write the arm"),
                { Pattern: IDeclarationPatternOperation { MatchesNull: true }, Locals: [var local] }
                    when arm.Value.DescendantsAndSelf().OfType<ILocalReferenceOperation>().Where(read => IsSame(read.Local, local)).Take(2).ToArray() is [var read]
                        && !IsCapturedAsSyntax(read, host) && EvaluatedFirst(read, arm.Value)
                    => Descriptors.NamedValue.TryWith(choice.GetLocation(), model, [Edits.Replace(choice, $"{result}"), Edits.Replace(read.Syntax, $"{governing}")],
                        analysis.CancellationToken, governing, $"write the value where `{local.Name}` is read"),
                _ => null,
            }) is { } diagnostic ? [diagnostic] : []),
        ];

    private static bool EvaluatedFirst(IOperation read, IOperation result)
        => Iterate(read, static operand => operand.Parent).TakeWhile(operand => operand != result).All(static operand =>
            operand.Parent is { } parent && parent.ChildOperations.First() == operand && !IsConditionallyEvaluated(operand)
            && parent is not (IAnonymousFunctionOperation or INameOfOperation or IAssignmentOperation or IIncrementOrDecrementOperation
                or IArgumentOperation { Parameter.RefKind: not RefKind.None } or IInterpolatedStringHandlerCreationOperation)
            && !(operand.Type is { IsValueType: true, IsReadOnly: false } && parent is IInvocationOperation { TargetMethod.IsReadOnly: false }
                or IPropertyReferenceOperation { Property.GetMethod.IsReadOnly: false }));
}
