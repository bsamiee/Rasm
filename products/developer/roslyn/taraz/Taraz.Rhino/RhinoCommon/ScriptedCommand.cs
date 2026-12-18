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

    private static readonly Regex s_word = new("(?:\"[^\"]*\"|[^\\s\"])+", RegexOptions.CultureInvariant, TimeSpan.FromSeconds(1));

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static start => new RhinoCommonSymbols(start));
        ImmutableDictionary<string, (string Members, bool ReadsFile, bool Prompts)> commands = sdk.ScriptedCommands
            .Where(static row => !row.Value.IsEmpty)
            .ToImmutableDictionary(static row => row.Key, static row => (
                string.Join("` or `", row.Value.Select(DisplayName).Distinct(StringComparer.Ordinal)),
                row.Value.Any(static member => member is IMethodSymbol { Parameters: [{ Type.SpecialType: SpecialType.System_String }, ..] }),
                row.Value.All(static member => member is IMethodSymbol { Parameters.IsEmpty: false })), sdk.ScriptedCommands.KeyComparer);
        int longest = commands.Keys.Select(static name => name.Count(char.IsWhiteSpace) + 1).DefaultIfEmpty().Max();

        (string? Name, string? Members) ReplacedCommand(ImmutableArray<string> words)
            => (
                from count in Enumerable.Range(1, Math.Min(longest, words.Length)).Reverse()
                let name = string.Join(" ", words.Take(count).Select(static word => word.TrimStart(s_prefixes)))
                where commands.ContainsKey(name)
                let command = commands[name]
                let rest = words.RemoveRange(0, count)
                where (!command.Prompts || words[0].TrimStart('_', '\'') is ['-', ..])
                    && (!command.ReadsFile || (rest is [var file, ..] && IsFileName(file)))
                    && rest.Skip(command.ReadsFile ? 1 : 0).All(static word => string.Equals(word.TrimStart(s_prefixes), "Enter", StringComparison.OrdinalIgnoreCase))
                select (name, command.Members)).FirstOrDefault();

        return commands.IsEmpty ? [] : [
            new AnalyzerAction.MemberReference(sdk.Scripts, (operation, _)
                => operation is IInvocationOperation call
                    && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Type.SpecialType is SpecialType.System_Boolean)
                        is { Value.ConstantValue: { HasValue: true, Value: false } }
                    && call.Arguments.Where(static argument => argument.Parameter?.Type.SpecialType is SpecialType.System_String)
                        .OrderBy(static argument => argument.Parameter?.Ordinal).ToImmutableArray() is [{ Value: var script }, .. var history]
                    && history.All(static argument => argument.Value.ConstantValue is { HasValue: true, Value: "" })
                    && ReplacedCommand([.. s_word.Matches(string.Concat(TextParts(script))).Cast<Match>().Select(static match => match.Value)]) is ({ } name, { } members)
                    ? [Diagnostic.Create(Descriptors.ScriptedMember, script.Syntax.GetLocation(), DisplayName(call.TargetMethod), name, members)]
                    : []),
        ];
    }

    private static bool IsFileName(string word) => word is ['"', _, .., '"'] || (word.Contains('.') && !word.Contains(Unknown) && word[0] is not ('_' or '-'));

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
