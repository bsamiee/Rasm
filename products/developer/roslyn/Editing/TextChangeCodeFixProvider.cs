using System.Collections.Immutable;
using System.Globalization;
using System.Reflection;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CodeActions;
using Microsoft.CodeAnalysis.CodeFixes;

namespace Taraz.Analyzers;

// --- [COMPOSITION] ---------------------------------------------------------------------

public abstract class TextChangeCodeFixProvider : CodeFixProvider {
    private static readonly FixAllProvider s_findings = new Findings();

    private protected TextChangeCodeFixProvider(Type descriptors)
        => FixableDiagnosticIds = [
            .. descriptors.GetFields(BindingFlags.Static | BindingFlags.Public).Select(static field => field.GetValue(null)).OfType<DiagnosticDescriptor>()
                .Where(static rule => rule.CustomTags.Contains(Descriptors.Fixable, StringComparer.Ordinal)).Select(static rule => rule.Id),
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

    private static CodeAction? Applied(Solution solution, IEnumerable<Diagnostic> findings) {
        ImmutableArray<(Diagnostic Finding, ImmutableArray<Edit> Edits)> ready = [
            .. from finding in findings.OrderBy(static finding => finding.Location.SourceTree?.FilePath, StringComparer.Ordinal)
                   .ThenBy(static finding => finding.Location.SourceSpan)
               let edits = TextChanges.Read(finding)
               where !edits.IsEmpty && finding.AdditionalLocations.All(location => solution.GetDocumentId(location.SourceTree) is not null)
               select (finding, edits),
        ];
        return ready is [(var first, _), ..]
            ? CodeAction.Create(first.Descriptor.Title.ToString(CultureInfo.InvariantCulture),
                token => Task.FromResult(Changed(solution, ready.Select(static row => row.Edits), token)), first.Id)
            : null;
    }

    private static Solution Changed(Solution solution, IEnumerable<ImmutableArray<Edit>> groups, CancellationToken token) {
        ImmutableArray<Edit> edits = TextChanges.Joined(groups, token);
        return edits.Select(static edit => edit.Target.SourceTree!).Distinct().Aggregate(solution, (changed, tree) =>
            changed.WithDocumentText(solution.GetDocumentId(tree)!, tree.GetText(token).WithChanges(TextChanges.Composed(tree, edits, token))));
    }

    private sealed class Findings : FixAllProvider {
        private static readonly FixAllProvider s_spanned = Create(
            static (context, document, findings) => Task.FromResult(Changed(
                document.Project.Solution,
                findings.Where(finding => Chosen(context, finding) && finding.AdditionalLocations.All(held => held.SourceTree == finding.Location.SourceTree))
                    .Select(TextChanges.Read),
                context.CancellationToken).GetDocument(document.Id)),
            [FixAllScope.ContainingMember, FixAllScope.ContainingType]);

        public override IEnumerable<FixAllScope> GetSupportedFixAllScopes()
            => [FixAllScope.Document, FixAllScope.Project, FixAllScope.Solution, FixAllScope.ContainingMember, FixAllScope.ContainingType];

        public override async Task<CodeAction?> GetFixAsync(FixAllContext fixAllContext) {
            if (fixAllContext.Scope is FixAllScope.ContainingMember or FixAllScope.ContainingType)
                return await s_spanned.GetFixAsync(fixAllContext).ConfigureAwait(false);

            IEnumerable<Task<ImmutableArray<Diagnostic>>> reads = fixAllContext switch {
                { Scope: FixAllScope.Document, Document: { } document } => [fixAllContext.GetDocumentDiagnosticsAsync(document)],
                { Scope: FixAllScope.Project } => [fixAllContext.GetAllDiagnosticsAsync(fixAllContext.Project)],
                { Scope: FixAllScope.Solution } => fixAllContext.Solution.Projects
                    .Where(project => string.Equals(project.Language, fixAllContext.Project.Language, StringComparison.Ordinal))
                    .Select(fixAllContext.GetAllDiagnosticsAsync),
                _ => [],
            };
            ImmutableArray<Diagnostic>[] found = await Task.WhenAll(reads).ConfigureAwait(false);
            return Applied(fixAllContext.Solution, found.SelectMany(static findings => findings).Where(finding => Chosen(fixAllContext, finding)));
        }

        private static bool Chosen(FixAllContext context, Diagnostic finding) => string.Equals(finding.Id, context.CodeActionEquivalenceKey, StringComparison.Ordinal);
    }
}
