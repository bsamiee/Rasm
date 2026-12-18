using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Rhino.RhinoCommon;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ScriptedMemberRule() : CompilationStartAnalyzer(Descriptors.ScriptedMember) {
    private static readonly char[] s_prefixes = ['_', '-', '\''];

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static host => new RhinoCommonSymbols(host));
        ImmutableDictionary<string, string> alternatives = sdk.ScriptedCommands
            .Where(static row => !row.Value.IsEmpty)
            .ToImmutableDictionary(static row => row.Key, static row
                => string.Join("` or `", row.Value.Select(Label).Distinct(StringComparer.Ordinal)), sdk.ScriptedCommands.KeyComparer);
        int length = alternatives.Keys.Select(static name => name.Count(char.IsWhiteSpace) + 1).DefaultIfEmpty().Max();

        return alternatives.IsEmpty ? [] : [
            new AnalyzerAction.MemberReference(sdk.Scripts, (found, analysis) => {
                if (found is not IInvocationOperation call
                    || call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Type.SpecialType is SpecialType.System_Boolean)
                        is not { Value.ConstantValue: { HasValue: true, Value: false } }
                    || call.Arguments.Where(static argument => argument.Parameter?.Type.SpecialType is SpecialType.System_String)
                        .OrderBy(static argument => argument.Parameter?.Ordinal).ToImmutableArray() is not [var plan, .. var history]
                    || history.Any(static argument => argument.Value.ConstantValue is not { HasValue: true, Value: "" })) return;

                IOperation script = plan.Value;
                ImmutableArray<string?> parts = [.. Pieces(script)];
                int unknown = parts.IndexOf(null);
                string known = string.Concat(unknown < 0 ? parts : parts[..unknown]);
                ImmutableArray<string> tokens = [.. known.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries)];
                ImmutableArray<string> words = [
                    .. (unknown < 0 || known.Length is 0 || char.IsWhiteSpace(known[^1]) ? tokens : tokens.RemoveAt(tokens.Length - 1))
                        .Select(static word => word.TrimStart(s_prefixes)).Where(static word => word.Length > 0).Take(length),
                ];
                (string? Name, string? Target) match = Enumerable.Range(1, words.Length).Reverse()
                    .Select(count => string.Join(" ", words.Take(count)))
                    .Select(name => alternatives.TryGetValue(name, out string? target) ? (Name: name, Target: target) : default)
                    .FirstOrDefault(static row => row.Target is not null);
                if (match.Target is not null)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.ScriptedMember, script.Syntax.GetLocation(), Label(call.TargetMethod), match.Name, match.Target));
            }),
        ];
    }

    private static IEnumerable<string?> Pieces(IOperation script)
        => Stripped(script) switch {
            { ConstantValue: { HasValue: true, Value: string text } } => [text],
            IBinaryOperation { OperatorKind: BinaryOperatorKind.Add, OperatorMethod: null, Type.SpecialType: SpecialType.System_String } concat
                => Pieces(concat.LeftOperand).Concat(Pieces(concat.RightOperand)),
            IInterpolatedStringOperation interpolation => interpolation.Parts.Select(static part => part switch {
                IInterpolatedStringTextOperation { Text.ConstantValue.Value: string text } => text,
                IInterpolationOperation { Alignment: null, FormatString: null, Expression.ConstantValue: { HasValue: true, Value: string text } } => text,
                _ => null,
            }),
            _ => [null],
        };
}
