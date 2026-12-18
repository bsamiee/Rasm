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
        ImmutableArray<ISymbol> direct = host.Members(
            "O:Rhino.Render.RenderContent.GetParameter", "O:Rhino.FileIO.File3dmRenderContent.GetParameter",
            "O:Rhino.Render.PostEffects.PostEffectData.GetParameter", "O:Rhino.DocObjects.RhinoObject.GetCustomRenderMeshParameter");
        ImmutableArray<ISymbol> slots = host.Members("O:Rhino.Render.RenderContent.GetChildSlotParameter");
        ImmutableArray<ISymbol> forwarded = host.Members("O:Rhino.Render.RenderContent.GetExtraRequirementParameter");
        bool ReadsVariant(IOperation origin)
            => origin is IInvocationOperation read && (IsOneOf(read.TargetMethod, direct) || IsOneOf(read.TargetMethod, slots)
                || (IsOneOf(read.TargetMethod, forwarded) && !slots.Any(slot => BaseTypesAndSelf(read.Instance?.Type).SelectMany(type => type.GetMembers(slot.Name))
                    .OfType<IMethodSymbol>().Any(method => method.IsOverride && OverriddenMembersAndSelf(method).Any(held => IsSame(held, slot))))));

        return direct.IsEmpty && slots.IsEmpty && forwarded.IsEmpty ? [] : [
            new AnalyzerAction.Operation([
                OperationKind.Conversion, OperationKind.IsType, OperationKind.DeclarationPattern, OperationKind.TypePattern, OperationKind.RecursivePattern,
                OperationKind.ConstantPattern, OperationKind.RelationalPattern,
            ], (found, analysis) => {
                if (Narrowed(found) is ({ } value, { } target, var throws) && Excludes(target)
                    && (value is IPatternOperation pattern ? pattern.InputType : value.Type) is { SpecialType: SpecialType.System_Object } or { TypeKind: TypeKind.Interface }
                    && host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && flow.ReachingDefinitions(value) is [IInvocationOperation call, ..] origins && origins.All(ReadsVariant)
                    && (throws
                        ? !flow.Guarded(found, (condition, outcome) => outcome && SkipConversions(condition) switch {
                            IIsTypeOperation test when Excludes(test.TypeOperand) => test.ValueOperand,
                            IIsPatternOperation test when Excludes(test.Pattern.NarrowedType) => test.Value,
                            _ => null,
                        } is { } tested && flow.SameOrigin(tested, value, static _ => false))
                        : origins.SelectMany(origin => flow.Copies(origin)).All(Unconverted)))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.VariantCast, found.Syntax.GetLocation(), DisplayName(call.TargetMethod), found.Syntax));
            }),
        ];
    }

    private static (IOperation? Value, ITypeSymbol? Target, bool Throws) Narrowed(IOperation operation)
        => operation switch {
            IConversionOperation { IsImplicit: false } cast when cast.GetConversion() is { IsUnboxing: true } or { IsReference: true, IsExplicit: true }
                => (cast.Operand, cast.Type, !cast.IsTryCast),
            IIsTypeOperation test => (test.ValueOperand, test.TypeOperand, false),
            IPatternOperation test => (test, test.NarrowedType, false),
            _ => default,
        };

    private static bool Excludes(ITypeSymbol? target)
        => target is { IsValueType: true }
            or { TypeKind: TypeKind.Class or TypeKind.Array or TypeKind.Delegate, SpecialType: not SpecialType.System_Object };

    private static bool Unconverted(IOperation read)
        => ExplicitParent(read) switch {
            IVariableInitializerOperation or IBinaryOperation => true,
            ISimpleAssignmentOperation { Target: ILocalReferenceOperation or IParameterReferenceOperation or IDiscardOperation } => true,
            IConversionOperation cast => Excludes(cast.Type),
            IIsTypeOperation test => Excludes(test.TypeOperand),
            IIsPatternOperation test => Drops(test.Pattern),
            ISwitchExpressionOperation choice => choice.Arms.All(static arm => Drops(arm.Pattern)),
            ISwitchOperation choice => choice.Cases.SelectMany(static section => section.Clauses).OfType<IPatternCaseClauseOperation>().All(static clause => Drops(clause.Pattern)),
            _ => false,
        };

    private static bool Drops(IPatternOperation pattern) => pattern.DescendantsAndSelf().OfType<IPatternOperation>().All(static part => Excludes(part.NarrowedType) || !AssignedVariables(part).Any());
}
