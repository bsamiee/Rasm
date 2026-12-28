using Rasm.Skia.Documents;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using Rasm.Testing;
using SkiaSharp;
using Xunit;
using static Rasm.Testing.DrawnViews;

namespace Rasm.Skia.Tests.Documents;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DocumentTests(ViewFixture ui) : IClassFixture<ViewFixture> {
    [Fact]
    public void OutOfOrderDiffHunksStillAlignRowsAfterAnInsertionAndADeletion() {
        BuildContext context = ui.Context;
        CodeView left = new("anchor\nold\nmiddle\nremoved\ntail") { Numbered = false };
        CodeView right = new("anchor\nnew\ninserted\nmiddle\ntail") { Numbered = false };
        Diff diff = new(left, right) { Hunks = Seq((3..4, 4..4), (1..2, 1..3)) };

        Seq<View.List> panes = toSeq(Flattened(diff, context).OfType<View.List>());
        Seq<string> Lines(View.List pane) => pane.Keys.Map(key => string.Concat(Texts(Flattened(pane.Element(key), context))));

        Assert.Equal<(string Left, string Right)>([
            ("anchor", "anchor"), ("old", "new"), ("", "inserted"), ("middle", "middle"), ("removed", ""), ("tail", "tail"),
        ], Lines(panes[0]).Zip(Lines(panes[1])).Select(static pair => (pair.First, pair.Second)));
    }

    [Theory]
    [InlineData("[Read](https://example.com/terms) and [Read](https://example.com/privacy)", new[] { "https://example.com/terms", "https://example.com/privacy" })]
    [InlineData("<user@example.org>", new[] { "mailto:user@example.org" })]
    public void ActivatingEachLinkFollowsItsOwnDestination(string markdown, string[] destinations) {
        Atom<Seq<Uri>> followed = Atom(Seq<Uri>());
        DocumentView document = new(markdown) { Followed = Some(Observe(followed)) };
        Seq<Interaction.Press> links = toSeq(Flattened(document, ui.Context).OfType<View.Text>()
            .SelectMany(static text => text.Spans).Where(static span => span.Role == Some(StyleRole.Link))
            .SelectMany(static span => span.Interaction.ToSeq()).OfType<Interaction.Press>());

        links.Iter(static link => link.Run(SKRect.Empty).Run());

        Assert.Equal(destinations.Select(static destination => new Uri(destination)), followed.Value);
    }
}
