using System.Collections.Immutable;
using System.Globalization;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CodeActions;
using Microsoft.CodeAnalysis.CodeFixes;

namespace Taraz;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract class TextChangeCodeFixProvider : CodeFixProvider {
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
            return CreateAction(fixAllContext.Solution, diagnostics.SelectMany(static project => project).Where(finding => IsSelected(fixAllContext, finding)), fixAllContext.CancellationToken);
        }

        private static bool IsSelected(FixAllContext context, Diagnostic finding) => string.Equals(finding.Id, context.CodeActionEquivalenceKey, StringComparison.Ordinal);
    }

    private static readonly FixAllProvider s_fixAllProvider = new FindingFixAllProvider();

    private protected TextChangeCodeFixProvider() { }

    public sealed override ImmutableArray<string> FixableDiagnosticIds => Descriptors.FixableIds;

    public sealed override FixAllProvider GetFixAllProvider() => s_fixAllProvider;

    public sealed override Task RegisterCodeFixesAsync(CodeFixContext context) {
        foreach (Diagnostic diagnostic in context.Diagnostics)
            if (CreateAction(context.Document.Project.Solution, [diagnostic], context.CancellationToken) is { } action) context.RegisterCodeFix(action, diagnostic);
        return Task.CompletedTask;
    }

    private static CodeAction? CreateAction(Solution solution, IEnumerable<Diagnostic> findings, CancellationToken token) {
        token.ThrowIfCancellationRequested();
        ImmutableArray<(Diagnostic Finding, ImmutableArray<Edit> Edits)> fixes = [
            .. from finding in findings.OrderBy(static finding => finding.Location.SourceTree?.FilePath, StringComparer.Ordinal)
                   .ThenBy(static finding => finding.Location.SourceSpan)
               let edits = TextChanges.Read(finding)
               where !edits.IsEmpty && finding.AdditionalLocations.All(location => solution.GetDocumentId(location.SourceTree) is not null)
               select (finding, edits),
        ];
        return fixes is [(var first, _), ..]
            ? CodeAction.Create(first.Descriptor.Title.ToString(CultureInfo.InvariantCulture), cancellation => Task.FromResult(ApplyEdits(solution, fixes.Select(static row => row.Edits), cancellation)), first.Id)
            : null;
    }

    private static Solution ApplyEdits(Solution solution, IEnumerable<ImmutableArray<Edit>> groups, CancellationToken token)
        => TextChanges.Merge([.. groups], token).GroupBy(static edit => edit.Target.SourceTree!).Aggregate(solution, (edited, document) => edited.WithDocumentText(
            solution.GetDocumentId(document.Key)!, document.Key.GetText(token).WithChanges(document.OrderBy(static edit => edit.Target.SourceSpan).Select(edit => TextChanges.Render(edit, token)))));
}
