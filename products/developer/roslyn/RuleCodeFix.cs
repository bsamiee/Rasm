using System.Collections.Immutable;
using System.Globalization;
using System.Reflection;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CodeActions;
using Microsoft.CodeAnalysis.CodeFixes;

namespace Taraz.Analyzers.CodeFixes;

// --- [COMPOSITION] ---------------------------------------------------------------------

public abstract class RuleCodeFix : CodeFixProvider {
    private static readonly FixAllProvider s_findings = new Findings();

    private protected RuleCodeFix(Type descriptors)
        => FixableDiagnosticIds = [
            .. descriptors.GetFields(BindingFlags.Static | BindingFlags.NonPublic).Select(static field => field.GetValue(null)).OfType<DiagnosticDescriptor>()
                .Where(static rule => rule.CustomTags.Contains(RulePages.Fixed, StringComparer.Ordinal)).Select(static rule => rule.Id),
        ];

    public sealed override ImmutableArray<string> FixableDiagnosticIds { get; }

    public sealed override FixAllProvider GetFixAllProvider() => s_findings;

    public sealed override Task RegisterCodeFixesAsync(CodeFixContext context) {
        foreach (Diagnostic diagnostic in context.Diagnostics) {
            if (Applied(context.Document.Project.Solution, [diagnostic]) is { } action)
                context.RegisterCodeFix(action, diagnostic);
        }

        return Task.CompletedTask;
    }

    private static CodeAction? Applied(Solution solution, ImmutableArray<Diagnostic> findings)
        => findings.FirstOrDefault(static finding => !Changes.Read(finding).IsEmpty) is { } first
            ? CodeAction.Create(first.Descriptor.Title.ToString(CultureInfo.InvariantCulture), token => Task.FromResult(Changed(solution, findings, token)), first.Id)
            : null;

    private static Solution Changed(Solution solution, IEnumerable<Diagnostic> findings, CancellationToken token) {
        ImmutableArray<Edit> edits = Changes.Joined(findings, token);
        return edits.Select(static edit => edit.Target.SourceTree).OfType<SyntaxTree>().Distinct().Aggregate(solution, (changed, tree) =>
            solution.GetDocumentId(tree) is { } document ? changed.WithDocumentText(document, tree.GetText(token).WithChanges(Changes.Composed(tree, edits, token))) : changed);
    }

    private sealed class Findings : FixAllProvider {
        private static readonly FixAllProvider s_spanned = Create(
            static (context, document, findings) => Task.FromResult(Changed(
                document.Project.Solution,
                findings.Where(finding => Chosen(context, finding) && finding.AdditionalLocations.All(held => held.SourceTree == finding.Location.SourceTree)),
                context.CancellationToken).GetDocument(document.Id)),
            [FixAllScope.ContainingMember, FixAllScope.ContainingType]);

        public override IEnumerable<FixAllScope> GetSupportedFixAllScopes() => WellKnownFixAllProviders.BatchFixer.GetSupportedFixAllScopes();

        public override async Task<CodeAction?> GetFixAsync(FixAllContext fixAllContext) {
            if (fixAllContext.Scope is FixAllScope.ContainingMember or FixAllScope.ContainingType)
                return await s_spanned.GetFixAsync(fixAllContext).ConfigureAwait(false);

            IEnumerable<Task<ImmutableArray<Diagnostic>>> reads = fixAllContext switch {
                { Scope: FixAllScope.Document, Document: { } document } => [fixAllContext.GetDocumentDiagnosticsAsync(document)],
                { Scope: FixAllScope.Project } => [fixAllContext.GetAllDiagnosticsAsync(fixAllContext.Project)],
                _ => fixAllContext.Solution.Projects.Where(project => string.Equals(project.Language, fixAllContext.Project.Language, StringComparison.Ordinal)).Select(fixAllContext.GetAllDiagnosticsAsync),
            };
            ImmutableArray<Diagnostic>[] found = await Task.WhenAll(reads).ConfigureAwait(false);
            return Applied(fixAllContext.Solution, [.. found.SelectMany(static findings => findings).Where(finding => Chosen(fixAllContext, finding))]);
        }

        private static bool Chosen(FixAllContext context, Diagnostic finding) => string.Equals(finding.Id, context.CodeActionEquivalenceKey, StringComparison.Ordinal);
    }
}
