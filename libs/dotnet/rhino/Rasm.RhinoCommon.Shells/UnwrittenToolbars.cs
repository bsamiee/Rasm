using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Rasm.RhinoCommon.Shells;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnwrittenToolbars : DiagnosticAnalyzer {
    public override ImmutableArray<DiagnosticDescriptor> SupportedDiagnostics { get; } = [ShellDiagnostics.s_unwrittenToolbars];

    public override void Initialize(AnalysisContext context) {
        context.EnableConcurrentExecution();
        context.ConfigureGeneratedCodeAnalysis(GeneratedCodeAnalysisFlags.None);
        context.RegisterCompilationStartAction(static start => {
            if (ShellOptions.Read(start.Options.AnalyzerConfigOptionsProvider.GlobalOptions) is { Kind: HostOutputKind.PlugIn, WritesToolbars: false, Toolbars: var id }
                && DocumentationCommentId.GetFirstSymbolForDeclarationId(id, start.Compilation) is { } toolbars)
                start.RegisterOperationAction(assignment => {
                    if (assignment.Operation is ISimpleAssignmentOperation { Target: IPropertyReferenceOperation target } && SymbolEqualityComparer.Default.Equals(target.Property, toolbars))
                        assignment.ReportDiagnostic(ShellDiagnostics.s_unwrittenToolbars.At(target.Syntax.GetLocation(), toolbars.ToDisplayString(SymbolDisplayFormat.CSharpShortErrorMessageFormat)));
                }, OperationKind.SimpleAssignment);
        });
    }
}
