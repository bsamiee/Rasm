using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Rhino.RhinoCommon;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MeshesShadedRule() : CompilationStartAnalyzer(Descriptors.MeshesShaded) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ImmutableArray<ISymbol> single = host.Members("M:Rhino.Display.DisplayPipeline.DrawMeshShaded(Rhino.Geometry.Mesh,Rhino.Display.GrasshopperDisplayMaterial)");
        ISymbol? batch = host.Members(
            "M:Rhino.Display.DisplayPipeline.DrawMeshesShaded(System.Collections.Generic.IEnumerable{Rhino.Geometry.Mesh},Rhino.Display.GrasshopperDisplayMaterial)")
            .FirstOrDefault();
        ImmutableArray<ISymbol> repeats = host.Members($"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Repeat)}");

        return batch is null || single.IsEmpty ? [] : [
            new AnalyzerAction.Operation([OperationKind.Loop], (found, analysis) => {
                if (found is not IForEachLoopOperation {
                    LoopControlVariable: IVariableDeclaratorOperation { Symbol: var variable },
                    Collection: var collection, Body: var body, SemanticModel: { } model,
                } loop || (body is IBlockOperation block ? Sole(block) : body is IExpressionStatementOperation state ? state.Operation : body)
                        is not IInvocationOperation { Instance: { } pipeline } call
                    || !Among(call.TargetMethod, single) || Argument(call, 0) is not { } element || !Same(Variable(Stripped(element)), variable)
                    || Argument(call, 1) is not { } material || !Stable(pipeline) || !Stable(material)
                    || !(Stripped(collection) switch {
                        IInvocationOperation repeated => Among(repeated.TargetMethod, repeats)
                            && Argument(repeated, 1)?.ConstantValue is { HasValue: true, Value: int and > 1 },
                        IArrayCreationOperation { Initializer.ElementValues: [var first, var second, .. var remaining] }
                            => Stable(first) && Same(Variable(Stripped(first)), Variable(Stripped(second)))
                                && remaining.All(part => Same(Variable(Stripped(first)), Variable(Stripped(part)))),
                        _ => false,
                    })) return;

                analysis.ReportDiagnostic(Descriptors.MeshesShaded.With(
                    loop.Syntax.GetLocation(), model, [Edits.Replace(loop.Syntax, $"{pipeline}.{batch}({collection}, {material});")],
                    analysis.CancellationToken, loop.Syntax, Label(batch)));
            }),
        ];

        static bool Stable(IOperation value) => Stripped(value) is ILocalReferenceOperation { Local.RefKind: RefKind.None }
            or IParameterReferenceOperation { Parameter.RefKind: RefKind.None };
    }
}
