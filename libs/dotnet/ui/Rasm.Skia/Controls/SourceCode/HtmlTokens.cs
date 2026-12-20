using AngleSharp.Dom;
using AngleSharp.Html;
using AngleSharp.Html.Parser;
using AngleSharp.Html.Parser.Tokens;
using AngleSharp.Text;

namespace Rasm.Skia.Controls.SourceCode;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class HtmlTokens {
    internal static Seq<HtmlToken> Read(string markup) {
        using TextSource source = new(markup);
        using HtmlTokenizer tokenizer = new(source, HtmlEntityProvider.ResolverExtended);
        return toSeq(LanguageExt.List.unfold(HtmlParseMode.PCData, mode => {
            tokenizer.State = mode;
            HtmlToken token = tokenizer.Get();
            return token.Type is HtmlTokenType.EndOfFile ? Option<(HtmlToken, HtmlParseMode)>.None
                : Some((token, token switch {
                    HtmlTagToken { Type: HtmlTokenType.StartTag, IsSelfClosing: false, Name: var name } => name switch {
                        _ when string.Equals(name, TagNames.Script, StringComparison.Ordinal) => HtmlParseMode.Script,
                        _ when string.Equals(name, TagNames.Style, StringComparison.Ordinal) => HtmlParseMode.Rawtext,
                        _ when string.Equals(name, TagNames.Title, StringComparison.Ordinal) => HtmlParseMode.RCData,
                        _ => mode,
                    },
                    HtmlTagToken { Type: HtmlTokenType.EndTag } => HtmlParseMode.PCData,
                    _ => mode,
                }));
        })).Strict();
    }
}
