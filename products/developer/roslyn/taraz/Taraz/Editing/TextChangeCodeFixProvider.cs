using System.Collections.Immutable;
using System.Globalization;
using System.Reflection;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CodeActions;
using Microsoft.CodeAnalysis.CodeFixes;

namespace Taraz;

// --- [COMPOSITION] ---------------------------------------------------------------------

public abstract class TextChangeCodeFixProvider : CodeFixProvider {
    private static readonly FixAllProvider s_fixAllProvider = new FindingFixAllProvider();

    private static readonly ImmutableArray<string> s_fixableDiagnosticIds = [
        .. typeof(Descriptors).GetFields(BindingFlags.Static | BindingFlags.Public).Select(static field => field.GetValue(null)).OfType<DiagnosticDescriptor>()
            .Where(static rule => rule.CustomTags.Contains(Descriptors.Fixable, StringComparer.Ordinal)).Select(static rule => rule.Id),
    ];

    private protected TextChangeCodeFixProvider() { }

    public sealed override ImmutableArray<string> FixableDiagnosticIds => s_fixableDiagnosticIds;

    public sealed override FixAllProvider GetFixAllProvider() => s_fixAllProvider;

    public sealed override Task RegisterCodeFixesAsync(CodeFixContext context) {
        foreach ((Diagnostic diagnostic, CodeAction action) in
            from diagnostic in context.Diagnostics from action in CreateActions(context.Document.Project.Solution, [diagnostic]) select (diagnostic, action))
            context.RegisterCodeFix(action, diagnostic);
        return Task.CompletedTask;
    }

    private static IEnumerable<CodeAction> CreateActions(Solution solution, IEnumerable<Diagnostic> findings) {
        ImmutableArray<(Diagnostic Finding, ImmutableArray<Edit> Edits)> fixes = [
            .. from finding in findings.OrderBy(static finding => finding.Location.SourceTree?.FilePath, StringComparer.Ordinal)
                   .ThenBy(static finding => finding.Location.SourceSpan)
               let edits = TextChanges.Read(finding)
               where !edits.IsEmpty && finding.AdditionalLocations.All(location => solution.GetDocumentId(location.SourceTree) is not null)
               select (finding, edits),
        ];
        return fixes is [(var first, _), ..]
            ? [CodeAction.Create(first.Descriptor.Title.ToString(CultureInfo.InvariantCulture), token => Task.FromResult(ApplyEdits(solution, fixes.Select(static row => row.Edits), token)), first.Id)]
            : [];
    }

    private static Solution ApplyEdits(Solution solution, IEnumerable<ImmutableArray<Edit>> groups, CancellationToken token)
        => TextChanges.ToTextChanges(TextChanges.Merge(groups, token), token).Aggregate(solution, (edited, change)
            => edited.WithDocumentText(solution.GetDocumentId(change.Tree)!, change.Tree.GetText(token).WithChanges(change.Changes)));

    private sealed class FindingFixAllProvider : FixAllProvider {
        private static readonly FixAllProvider s_documentProvider = Create(
            static (context, document, findings) => Task.FromResult(ApplyEdits(
                document.Project.Solution,
                findings.Where(finding => IsSelected(context, finding) && finding.AdditionalLocations.All(location => location.SourceTree == finding.Location.SourceTree))
                    .OrderBy(static finding => finding.Location.SourceSpan)
                    .Select(TextChanges.Read),
                context.CancellationToken).GetDocument(document.Id)),
            [FixAllScope.ContainingMember, FixAllScope.ContainingType]);

        public override IEnumerable<FixAllScope> GetSupportedFixAllScopes()
            => [FixAllScope.Document, FixAllScope.Project, FixAllScope.Solution, FixAllScope.ContainingMember, FixAllScope.ContainingType];

        public override async Task<CodeAction?> GetFixAsync(FixAllContext fixAllContext) {
            if (fixAllContext.Scope is FixAllScope.ContainingMember or FixAllScope.ContainingType)
                return await s_documentProvider.GetFixAsync(fixAllContext).ConfigureAwait(false);

            IEnumerable<Task<ImmutableArray<Diagnostic>>> requests = fixAllContext switch {
                { Scope: FixAllScope.Document, Document: { } document } => [fixAllContext.GetDocumentDiagnosticsAsync(document)],
                { Scope: FixAllScope.Project } => [fixAllContext.GetAllDiagnosticsAsync(fixAllContext.Project)],
                { Scope: FixAllScope.Solution } => fixAllContext.Solution.Projects
                    .Where(project => string.Equals(project.Language, fixAllContext.Project.Language, StringComparison.Ordinal))
                    .Select(fixAllContext.GetAllDiagnosticsAsync),
                _ => [],
            };
            ImmutableArray<Diagnostic>[] diagnostics = await Task.WhenAll(requests).ConfigureAwait(false);
            return CreateActions(fixAllContext.Solution, diagnostics.SelectMany(static project => project).Where(finding => IsSelected(fixAllContext, finding))).FirstOrDefault();
        }

        private static bool IsSelected(FixAllContext context, Diagnostic finding) => string.Equals(finding.Id, context.CodeActionEquivalenceKey, StringComparison.Ordinal);
    }
}
