using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.Interop;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class VariantCastRule() : CompilationStartAnalyzer(Descriptors.VariantCast) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ImmutableArray<ISymbol> slotReaders = host.Members("O:Rhino.Render.RenderContent.GetChildSlotParameter");
        ImmutableArray<ISymbol> requirementReaders = host.Members("O:Rhino.Render.RenderContent.GetExtraRequirementParameter");
        ImmutableArray<ISymbol> readers = [
            .. slotReaders,
            .. host.Members(
                "O:Rhino.Render.RenderContent.GetParameter", "O:Rhino.FileIO.File3dmRenderContent.GetParameter",
                "O:Rhino.Render.PostEffects.PostEffectData.GetParameter", "O:Rhino.DocObjects.RhinoObject.GetCustomRenderMeshParameter"),
        ];
        if (readers.IsEmpty && requirementReaders.IsEmpty) return [];

        RhinoCommonSymbols sdk = host.Table(static start => new RhinoCommonSymbols(start));
        bool IsVariant(IOperation origin, DataFlow flow)
            => origin is IInvocationOperation { TargetMethod: var reader } call
            && (IsOneOf(reader, readers) ? MemberDispatch.UsesImplementation(call, flow, reader, exact: true)
                : IsOneOf(reader, requirementReaders) && slotReaders is [IMethodSymbol slot] && MemberDispatch.UsesImplementation(call, flow, slot, exact: true));

        IOperation? TestedValue(IOperation condition)
            => SkipConversions(condition) switch {
                IIsTypeOperation test when sdk.ExcludesVariant(test.TypeOperand) => test.ValueOperand,
                IIsPatternOperation test when sdk.ExcludesVariant(test.Pattern.NarrowedType) => test.Value,
                IPatternOperation test when sdk.ExcludesVariant(test.NarrowedType) => MatchedValue(test),
                _ => null,
            };

        bool DropsVariant(IPatternOperation pattern)
            => pattern.DescendantsAndSelf().OfType<IPatternOperation>().All(part => sdk.ExcludesVariant(part.NarrowedType) || !AssignedVariables(part).Any());

        bool IsOnlyTypeTested(IOperation read)
            => ExplicitParent(read) switch {
                IVariableInitializerOperation or IBinaryOperation => true,
                ISimpleAssignmentOperation { Target: ILocalReferenceOperation or IParameterReferenceOperation or IDiscardOperation } => true,
                IConversionOperation cast => sdk.ExcludesVariant(cast.Type),
                IIsTypeOperation test => sdk.ExcludesVariant(test.TypeOperand),
                IIsPatternOperation test => DropsVariant(test.Pattern),
                ISwitchExpressionOperation choice => choice.Arms.All(arm => DropsVariant(arm.Pattern)),
                ISwitchOperation choice => choice.Cases.SelectMany(static section => section.Clauses).OfType<IPatternCaseClauseOperation>().All(clause => DropsVariant(clause.Pattern)),
                _ => false,
            };

        return [
            new AnalyzerAction.Operation([
                OperationKind.Conversion, OperationKind.IsType, OperationKind.DeclarationPattern, OperationKind.TypePattern, OperationKind.RecursivePattern,
                OperationKind.ConstantPattern, OperationKind.RelationalPattern,
            ], (operation, analysis) => TypeTest(operation) is ({ } value, { } target, var throws) && sdk.ExcludesVariant(target)
                && (value is IPatternOperation pattern ? pattern.InputType : value.Type) is { SpecialType: SpecialType.System_Object } or { TypeKind: TypeKind.Interface }
                && host.Flow(analysis) is var flow
                && flow.ReachingDefinitions(value) is [IInvocationOperation call, ..] origins && origins.All(origin => IsVariant(origin, flow))
                && (throws
                    ? !flow.Guarded(operation, (condition, outcome) => outcome && TestedValue(condition) is { } tested && flow.SameOrigin(tested, value, static _ => false))
                    : origins.SelectMany(origin => flow.Copies(origin)).All(IsOnlyTypeTested))
                ? [Diagnostic.Create(Descriptors.VariantCast, operation.Syntax.GetLocation(), DisplayName(call.TargetMethod), operation.Syntax)]
                : []),
        ];
    }

    private static (IOperation? Value, ITypeSymbol? Target, bool Throws) TypeTest(IOperation operation)
        => operation switch {
            IConversionOperation { IsImplicit: false } cast when cast.GetConversion() is { IsUnboxing: true } or { IsReference: true, IsExplicit: true }
                => (cast.Operand, cast.Type, !cast.IsTryCast),
            IIsTypeOperation test => (test.ValueOperand, test.TypeOperand, false),
            IPatternOperation test => (test, test.NarrowedType, false),
            _ => default,
        };
}
