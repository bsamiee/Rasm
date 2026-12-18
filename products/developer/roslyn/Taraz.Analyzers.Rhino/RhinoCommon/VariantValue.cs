using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Rhino.RhinoCommon;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class VariantCastRule() : CompilationStartAnalyzer(Descriptors.VariantCast) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ImmutableArray<ISymbol> direct = host.Members("O:Rhino.Render.RenderContent.GetParameter");
        ImmutableArray<ISymbol> slots = host.Members("O:Rhino.Render.RenderContent.GetChildSlotParameter");
        ImmutableArray<ISymbol> forwarded = host.Members("O:Rhino.Render.RenderContent.GetExtraRequirementParameter");
        bool ReadsVariant(IOperation origin)
            => origin is IInvocationOperation read && (Among(read.TargetMethod, direct) || Among(read.TargetMethod, slots)
                || (Among(read.TargetMethod, forwarded) && !slots.Any(slot => Bases(read.Instance?.Type).SelectMany(type => type.GetMembers(slot.Name))
                    .OfType<IMethodSymbol>().Any(method => method.IsOverride && Overridden(method).Any(held => Same(held, slot))))));

        return direct.IsEmpty && slots.IsEmpty && forwarded.IsEmpty ? [] : [
            new AnalyzerAction.Operation([OperationKind.Conversion], (found, analysis) => {
                if (found is IConversionOperation { IsImplicit: false, Operand: { Type.SpecialType: SpecialType.System_Object } operand } cast
                    && cast.GetConversion().IsUnboxing
                    && host.Flow(cast, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(operand) is [IInvocationOperation call, ..] origins
                    && origins.All(ReadsVariant))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.VariantCast, cast.Syntax.GetLocation(), Label(call.TargetMethod), cast.Syntax));
            }),
        ];
    }
}
