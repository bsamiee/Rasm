using System.Collections.Immutable;
using System.Globalization;
using System.Runtime.CompilerServices;
using System.Text;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Taraz;

// --- [TYPES] ---------------------------------------------------------------------------

[InterpolatedStringHandler]
internal readonly ref struct Rewrite(int literalLength, int formattedCount) {
    private readonly StringBuilder _text = new(literalLength + formattedCount);

    private readonly ImmutableArray<Location>.Builder _operands = ImmutableArray.CreateBuilder<Location>(formattedCount);

    private readonly ImmutableArray<ISymbol>.Builder _members = ImmutableArray.CreateBuilder<ISymbol>();

    private readonly ImmutableArray<ITypeSymbol>.Builder _types = ImmutableArray.CreateBuilder<ITypeSymbol>();

    public void AppendLiteral(string text) => _text.Append(TextChanges.Literal(text));

    public void AppendFormatted(SyntaxNode operand) => AppendFormatted(operand.GetLocation());

    public void AppendFormatted(SyntaxToken token) => AppendFormatted(token.GetLocation());

    public void AppendFormatted(IOperation operand) => AppendFormatted(operand.Syntax);

    public void AppendFormatted(Location operand) {
        _text.Append(Edit.Operand);
        _operands.Add(operand);
    }

    public void AppendFormatted(IArgumentOperation argument) => AppendFormatted(argument.Syntax as ArgumentSyntax ?? argument.Value.Syntax);

    public void AppendFormatted((IArgumentOperation Argument, IParameterSymbol Target) pair) {
        if (pair.Argument.Syntax is ArgumentSyntax { NameColon: { } name } syntax && !IsSame(pair.Argument.Parameter, pair.Target)) {
            AppendFormatted(pair.Target);
            AppendFormatted(Location.Create(syntax.SyntaxTree, TextSpan.FromBounds(name.Name.Span.End, syntax.Span.End)));
        } else {
            AppendFormatted(pair.Argument);
        }
    }

    public void AppendFormatted(ITypeSymbol type) {
        _text.Append(Edit.Type);
        _types.Add(type);
    }

    public void AppendFormatted(ISymbol member) {
        _text.Append(Identifier(member));
        _members.Add(member);
    }

    public void AppendFormatted(IEnumerable<(IArgumentOperation Argument, IParameterSymbol Target)> items, string? format) {
        string? separator = Delimiter(format);
        using IEnumerator<(IArgumentOperation Argument, IParameterSymbol Target)> sequence = items.GetEnumerator();
        if (!sequence.MoveNext()) return;
        AppendFormatted(sequence.Current);
        while (sequence.MoveNext()) {
            _text.Append(separator);
            AppendFormatted(sequence.Current);
        }
    }

    public void AppendFormatted(IEnumerable<ITypeSymbol> items, string? format) => Append(items, format, _types, static _ => Edit.Type.ToString());

    public void AppendFormatted(IEnumerable<ISymbol> items, string? format) => Append(items, format, _members, Identifier);

    public void AppendFormatted(IEnumerable<IArgumentOperation> items, string? format)
        => Append(items.Select(static argument => (argument.Syntax as ArgumentSyntax ?? argument.Value.Syntax).GetLocation()), format, _operands, static _ => Edit.Operand.ToString());

    public void AppendFormatted(IEnumerable<IOperation> items, string? format)
        => Append(items.Select(static item => item.Syntax.GetLocation()), format, _operands, static _ => Edit.Operand.ToString());

    public void AppendFormatted(IEnumerable<SyntaxNode> items, string? format)
        => Append(items.Select(static item => item.GetLocation()), format, _operands, static _ => Edit.Operand.ToString());

    private void Append<T>(IEnumerable<T> items, string? format, ImmutableArray<T>.Builder target, Func<T, string> render) {
        int start = target.Count;
        target.AddRange(items);
        _text.Append(string.Join(Delimiter(format), target.Skip(start).Select(render)));
    }

    internal Edit.Replacement ToEdit(Location target)
        => new(target, _text.ToString(), _operands.ToImmutable()) { Members = _members.ToImmutable(), Types = _types.ToImmutable() };

    internal static string Identifier(ISymbol member) => SyntaxFacts.GetKeywordKind(member.Name) is SyntaxKind.None ? member.Name : "@" + member.Name;

    private static string? Delimiter(string? separator)
        => separator is [.., var last] && last is not '.' && char.GetUnicodeCategory(last) is not UnicodeCategory.OpenPunctuation ? separator + " " : separator;
}
