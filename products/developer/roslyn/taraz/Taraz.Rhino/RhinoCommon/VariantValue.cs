using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.RhinoCommon;

// --- [COMPOSITION] ---------------------------------------------------------------------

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

        bool IsVariant(IOperation origin)
            => origin is IInvocationOperation { TargetMethod: var reader, Instance: var content } && (IsOneOf(reader, readers)
                || (IsOneOf(reader, requirementReaders) && !BaseTypesAndSelf(content?.Type).SelectMany(static type => type.GetMembers())
                    .Any(member => member.IsOverride && OverriddenMembersAndSelf(member).Any(overridden => IsOneOf(overridden, slotReaders)))));

        return readers.IsEmpty && requirementReaders.IsEmpty ? [] : [
            new AnalyzerAction.Operation([
                OperationKind.Conversion, OperationKind.IsType, OperationKind.DeclarationPattern, OperationKind.TypePattern, OperationKind.RecursivePattern,
                OperationKind.ConstantPattern, OperationKind.RelationalPattern,
            ], (operation, analysis) => TypeTest(operation) is ({ } value, { } target, var throws) && ExcludesVariant(target)
                && (value is IPatternOperation pattern ? pattern.InputType : value.Type) is { SpecialType: SpecialType.System_Object } or { TypeKind: TypeKind.Interface }
                && host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                && flow.ReachingDefinitions(value) is [IInvocationOperation call, ..] origins && origins.All(IsVariant)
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

    private static IOperation? TestedValue(IOperation condition)
        => SkipConversions(condition) switch {
            IIsTypeOperation test when ExcludesVariant(test.TypeOperand) => test.ValueOperand,
            IIsPatternOperation test when ExcludesVariant(test.Pattern.NarrowedType) => test.Value,
            _ => null,
        };

    private static bool ExcludesVariant(ITypeSymbol? target)
        => target is { IsValueType: true }
            or { TypeKind: TypeKind.Class or TypeKind.Array or TypeKind.Delegate, SpecialType: not SpecialType.System_Object };

    private static bool IsOnlyTypeTested(IOperation read)
        => ExplicitParent(read) switch {
            IVariableInitializerOperation or IBinaryOperation => true,
            ISimpleAssignmentOperation { Target: ILocalReferenceOperation or IParameterReferenceOperation or IDiscardOperation } => true,
            IConversionOperation cast => ExcludesVariant(cast.Type),
            IIsTypeOperation test => ExcludesVariant(test.TypeOperand),
            IIsPatternOperation test => DropsVariant(test.Pattern),
            ISwitchExpressionOperation choice => choice.Arms.All(static arm => DropsVariant(arm.Pattern)),
            ISwitchOperation choice => choice.Cases.SelectMany(static section => section.Clauses).OfType<IPatternCaseClauseOperation>().All(static clause => DropsVariant(clause.Pattern)),
            _ => false,
        };

    private static bool DropsVariant(IPatternOperation pattern)
        => pattern.DescendantsAndSelf().OfType<IPatternOperation>().All(static part => ExcludesVariant(part.NarrowedType) || !AssignedVariables(part).Any());
}
