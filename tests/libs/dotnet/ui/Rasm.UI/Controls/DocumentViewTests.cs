using System.Globalization;
using Rasm.UI.Accessibility;
using Rasm.UI.Controls;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Parts;
using Rasm.UI.Styling;
using Rasm.UI.Tests.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using Xunit;

namespace Rasm.UI.Tests.Controls;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class DocumentViewTests {

    // --- [FIXTURES]

    private static Seq<View> Flattened(View root, Context context)
        => root.Cons((root switch {
            View.Flex flex => flex.Views,
            View.Grid grid => grid.Rows.Flatten(),
            View.List list => list.Keys.Map(list.Element),
            View.Scroll scroll => [scroll.Content],
            View.Layers layers => layers.Views,
            View.Fitted fitted => fitted.First.Cons(fitted.Others),
            View.Overflowing overflowing => overflowing.Views,
            View.Opening opening => [opening.Owner],
            View.Plotted plotted => plotted.Views.Map(static pinned => pinned.View),
            View.Component component => [component.Drawn(context)],
            View.Mark or View.Text or View.Glyph or View.Image or View.Native => [],
        }).Bind(child => Flattened(child, context)));

    private static Func<T, IO<Unit>> Observe<T>(Atom<Seq<T>> events) where T : notnull => value => events.SwapIO(prior => prior.Add(value)).Map(static _ => unit);

    // --- [MARKDOWN]

    [Fact]
    public void DocumentViewDrawnRendersMarkdownBlocksInlinesLinksAndPipeTables() {
        using Shaping shaping = new();
        Context context = new(ThemeTests.Solved(ThemeTests.Appearance(shaping)), Phase.Of([]), Tier.Panel, new QuantityFormat(CultureInfo.InvariantCulture), 400f);
        Atom<Seq<Uri>> followed = Atom(Seq<Uri>());
        const string Markdown = """
            # Main Title

            Hello *italic* **bold** `code` and [docs](https://example.com/guide).

            ```csharp
            int x = 1;
            ```

            - alpha
            - beta

            | Col | Val |
            | --- | --: |
            | A   |   1 |
            """;
        DocumentView doc = new(Markdown) {
            Followed = Some(Observe(followed)),
            Tokens = static (lang, line) => [new Span(line) { Role = lang == Some("csharp") ? Some(StyleRole.Accent) : None }],
        };

        Seq<View> all = Flattened(doc.Drawn(context), context);
        Assert.True(all.Exists(static view => view.Case<View.Text>().Exists(static text => text.Role == TypeRole.Title)));
        Assert.True(all.Exists(static view => view.Case<View.Grid>().Exists(static grid => grid.Spoken.Role == Some(AccessRole.Grid))));
        Assert.True(all.Exists(static view => view.Spoken.Role == Some(AccessRole.List)));

        Seq<Span> allSpans = all.Choose(static view => view.Case<View.Text>()).Bind(static text => text.Spans);
        Assert.True(allSpans.Exists(static span => span.Role == Some(StyleRole.Emphasis) && string.Equals(span.Text, "italic", StringComparison.Ordinal)));
        Assert.True(allSpans.Exists(static span => span.Role == Some(StyleRole.Strong) && string.Equals(span.Text, "bold", StringComparison.Ordinal)));
        Assert.True(allSpans.Exists(static span => span.Role == Some(StyleRole.Accent) && string.Equals(span.Text, "int x = 1;", StringComparison.Ordinal)));

        Span linkSpan = allSpans.Find(static span => span.Role == Some(StyleRole.Link)).IfNone(static () => throw new InvalidOperationException("Link span missing"));
        Part.Press linkPress = Assert.IsType<Part.Press>(linkSpan.Part.IfNone(static () => throw new InvalidOperationException()));
        linkPress.Run(SKRect.Empty).Run();
        Assert.Equal(new Uri("https://example.com/guide"), Assert.Single(followed.Value));
    }
}
