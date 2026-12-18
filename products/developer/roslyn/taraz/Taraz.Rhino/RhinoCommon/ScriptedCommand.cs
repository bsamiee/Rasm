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

    private static readonly Regex s_token = new("(?:\"[^\"]*\"|[^\\s\"])+", RegexOptions.CultureInvariant, TimeSpan.FromSeconds(1));

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static host => new RhinoCommonSymbols(host));
        ImmutableDictionary<string, (string Target, bool Reads, bool Prompts)> commands = sdk.ScriptedCommands
            .Where(static row => !row.Value.IsEmpty)
            .ToImmutableDictionary(static row => row.Key, static row => (
                string.Join("` or `", row.Value.Select(DisplayName).Distinct(StringComparer.Ordinal)),
                row.Value.Any(static member => member is IMethodSymbol { Parameters: [{ Type.SpecialType: SpecialType.System_String }, ..] }),
                row.Value.All(static member => member is IMethodSymbol { Parameters.IsEmpty: false })), sdk.ScriptedCommands.KeyComparer);
        int length = commands.Keys.Select(static name => name.Count(char.IsWhiteSpace) + 1).DefaultIfEmpty().Max();

        (string? Name, string? Target) Whole(ImmutableArray<string> tokens)
            => (
                from count in Enumerable.Range(1, Math.Min(length, tokens.Length)).Reverse()
                let name = string.Join(" ", tokens.Take(count).Select(static word => word.TrimStart(s_prefixes)))
                where commands.ContainsKey(name)
                let command = commands[name]
                let rest = tokens.RemoveRange(0, count)
                where (!command.Prompts || tokens[0].TrimStart('_', '\'') is ['-', ..])
                    && (!command.Reads || (rest is [var file, ..] && Names(file)))
                    && rest.Skip(command.Reads ? 1 : 0).All(static word => string.Equals(word.TrimStart(s_prefixes), "Enter", StringComparison.OrdinalIgnoreCase))
                select (name, command.Target)).FirstOrDefault();

        return commands.IsEmpty ? [] : [
            new AnalyzerAction.MemberReference(sdk.Scripts, (found, analysis) => {
                if (found is IInvocationOperation call
                    && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Type.SpecialType is SpecialType.System_Boolean)
                        is { Value.ConstantValue: { HasValue: true, Value: false } }
                    && call.Arguments.Where(static argument => argument.Parameter?.Type.SpecialType is SpecialType.System_String)
                        .OrderBy(static argument => argument.Parameter?.Ordinal).ToImmutableArray() is [{ Value: var script }, .. var history]
                    && history.All(static argument => argument.Value.ConstantValue is { HasValue: true, Value: "" })
                    && Whole([.. s_token.Matches(string.Concat(Pieces(script))).Cast<Match>().Select(static match => match.Value)]) is ({ } name, { } target))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.ScriptedMember, script.Syntax.GetLocation(), DisplayName(call.TargetMethod), name, target));
            }),
        ];
    }

    private static bool Names(string word) => word is ['"', _, .., '"'] || (word.Contains('.') && !word.Contains(Unknown) && word[0] is not ('_' or '-'));

    private static IEnumerable<string> Pieces(IOperation script)
        => SkipConversions(script) switch {
            { ConstantValue: { HasValue: true, Value: string text } } => [text],
            IBinaryOperation { OperatorKind: BinaryOperatorKind.Add, OperatorMethod: null, Type.SpecialType: SpecialType.System_String } concat
                => Pieces(concat.LeftOperand).Concat(Pieces(concat.RightOperand)),
            IInterpolatedStringOperation interpolation => interpolation.Parts.Select(static part => part switch {
                IInterpolatedStringTextOperation { Text.ConstantValue.Value: string text } => text,
                IInterpolationOperation { Alignment: null, FormatString: null, Expression.ConstantValue: { HasValue: true, Value: string text } } => text,
                _ => $"{Unknown}",
            }),
            _ => [$"{Unknown}"],
        };
}
