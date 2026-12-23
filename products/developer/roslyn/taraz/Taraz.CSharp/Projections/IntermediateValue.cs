using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;

namespace Taraz.CSharp.Projections;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed partial class IntermediateValueRule() : CompilationStartAnalyzer(Descriptors.IntermediateValue) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => new AnalyzerAction?[] { Spectra(host), Derivatives(host), Partitions(host), Sequences(host), Rasters(host), Quantities(host), Windows(host) }.OfType<AnalyzerAction>();

    private static AnalyzerAction.MemberReference? PartialReads(
        CompilationStart host, ImmutableArray<ISymbol> members,
        Func<IOperation, OperationAnalysisContext, (Location Site, string Member, string Remedy, ImmutableArray<Edit> Edits)?> read)
        => members.IsEmpty ? null : new(members, (operation, analysis)
            => operation.SemanticModel is { } model && !IsCapturedAsSyntax(operation, host) && read(operation, analysis) is (var site, var member, var remedy, var edits)
                ? [Descriptors.IntermediateValue.With(site, model, edits, analysis.CancellationToken, member, remedy)]
                : []);
}
