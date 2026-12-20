using System.Collections.Immutable;
using System.Text.RegularExpressions;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.RhinoCommon;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ScriptedMemberRule() : CompilationStartAnalyzer(Descriptors.ScriptedMember) {
    private const char Unknown = '\0';

    private static readonly char[] s_prefixes = ['_', '-', '\''];

    private static readonly char[] s_pathSeparators = ['/', '\\'];

    private static readonly Regex s_word = new("\\G\\s*(?<word>(?:\"[^\"]*\"|[^\\s\"])+)", RegexOptions.Compiled | RegexOptions.CultureInvariant | RegexOptions.ExplicitCapture);

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static start => new RhinoCommonSymbols(start));
        if (sdk.Edits.Scripts.IsEmpty) return [];

        INamedTypeSymbol? viewport = host.Type("T:Rhino.Display.RhinoViewport");
        ImmutableArray<(string Name, ImmutableArray<IMethodSymbol> Members)> replacements = [
            .. ImmutableArray.Create("Import", "Save", "SaveAs", "Purge", "Undo", "Redo").Select(name => (name, GetMethods(sdk.Document, name))),
            ("Export", GetMethods(sdk.Document, "ExportSelected", "Export")),
            ("SelNone", GetMethods(host.Type("T:Rhino.DocObjects.Tables.ObjectTable"), "UnselectAll")),
            ("Zoom Extents", GetMethods(viewport, "ZoomExtents")),
            ("Zoom Selected", GetMethods(viewport, "ZoomExtentsSelected")),
        ];
        ImmutableDictionary<string, (string Members, bool ReadsFile, bool Prompts)> commands = replacements.Where(static row => !row.Members.IsEmpty)
            .ToImmutableDictionary(static row => row.Name, static row => (
                string.Join("` or `", row.Members.Select(DisplayName).Distinct(StringComparer.Ordinal)),
                row.Members.Any(static member => member.Parameters is [{ Type.SpecialType: SpecialType.System_String }, ..]),
                row.Members.All(static member => !member.Parameters.IsEmpty)), StringComparer.OrdinalIgnoreCase);
        int longest = commands.Keys.Select(static name => name.Count(char.IsWhiteSpace) + 1).DefaultIfEmpty().Max();

        (string? Name, string? Members) ReplacedCommand(ImmutableArray<string> words)
            => Enumerable.Range(1, Math.Min(longest, words.Length)).Reverse()
                .Select(count => string.Join(" ", words.Take(count).Select(static word => word.TrimStart(s_prefixes))) is var name
                    && commands.TryGetValue(name, out (string Members, bool ReadsFile, bool Prompts) entry)
                    && (!entry.Prompts || words[0].TrimStart('_', '\'') is ['-', ..])
                    && words.RemoveRange(0, count) is var rest
                    && (!entry.ReadsFile || (rest is [var file, ..] && IsSupportedFile(name, file)))
                    && rest.Skip(entry.ReadsFile ? 1 : 0).All(static word => string.Equals(word.TrimStart(s_prefixes), "Enter", StringComparison.OrdinalIgnoreCase))
                    ? (Name: (string?)name, Members: (string?)entry.Members)
                    : default)
                .FirstOrDefault(static match => match.Name is not null);

        return commands.IsEmpty ? [] : [
            new AnalyzerAction.MemberReference(sdk.Edits.Scripts, (operation, _)
                => operation is IInvocationOperation call
                    && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Type.SpecialType is SpecialType.System_Boolean)
                        is { Value.ConstantValue: { HasValue: true, Value: false } }
                    && call.Arguments.Where(static argument => argument.Parameter?.Type.SpecialType is SpecialType.System_String)
                        .OrderBy(static argument => argument.Parameter?.Ordinal).ToImmutableArray() is [{ Value: var script }, .. var history]
                    && history.All(static argument => argument.Value.ConstantValue is { HasValue: true, Value: "" or null })
                    && string.Concat(TextParts(script)).TrimEnd() is var text && s_word.Matches(text) is { Count: > 0 } matches
                    && matches[^1] is var last && last.Index + last.Length == text.Length
                    && ReplacedCommand([.. matches.Cast<Match>().Select(static match => match.Groups["word"].Value)]) is ({ } name, { } members)
                    ? [Diagnostic.Create(Descriptors.ScriptedMember, script.Syntax.GetLocation(), DisplayName(call.TargetMethod), name, members)]
                    : []),
        ];
    }

    private static bool IsSupportedFile(string command, string word)
        => (word is ['"', _, .., '"'] || (word is [not ('_' or '-'), ..] && word.IndexOf('.') >= 0 && word.IndexOf(Unknown) < 0))
        && (!string.Equals(command, "SaveAs", StringComparison.OrdinalIgnoreCase)
            || ((word is ['"', .. var inner, '"'] ? inner : word) is var path
                && path.LastIndexOf('.') is var dot
                && (dot <= path.LastIndexOfAny(s_pathSeparators) || dot < path.LastIndexOf(Unknown) || path.EndsWith(".3dm", StringComparison.OrdinalIgnoreCase))));

    private static IEnumerable<string> TextParts(IOperation script)
        => SkipConversions(script) switch {
            { ConstantValue: { HasValue: true, Value: string text } } => [text],
            IBinaryOperation { OperatorKind: BinaryOperatorKind.Add, OperatorMethod: null, Type.SpecialType: SpecialType.System_String } concatenation
                => TextParts(concatenation.LeftOperand).Concat(TextParts(concatenation.RightOperand)),
            IInterpolatedStringOperation interpolation => interpolation.Parts.Select(static part => part switch {
                IInterpolatedStringTextOperation { Text.ConstantValue.Value: string text } => text,
                IInterpolationOperation { Alignment: null, FormatString: null, Expression.ConstantValue: { HasValue: true, Value: string text } } => text,
                _ => $"{Unknown}",
            }),
            _ => [$"{Unknown}"],
        };
}
