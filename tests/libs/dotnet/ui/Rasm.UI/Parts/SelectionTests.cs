using Rasm.UI.Editing;
using Rasm.UI.Interfaces;
using Rasm.UI.Parts;
using Xunit;

namespace Rasm.UI.Tests.Parts;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SelectionTests {

    // --- [PRESSES]

    [Fact]
    public void SelectionSupportsSingleToggleShiftSpanAndRename() {
        Seq<Key> ordered = [new Key.Named("a"), new Key.Named("b"), new Key.Named("c"), new Key.Named("d")];

        Selection start = Selection.Unselected.Pressed(ordered, ordered[1], KeyModifiers.None, clicked: true);
        Assert.True(start.Holds(ordered[1]));
        Assert.Equal(Some(ordered[1]), start.Lead);

        Selection toggled = start.Pressed(ordered, ordered[3], KeyModifiers.Primary, clicked: true);
        Assert.True(toggled.Holds(ordered[1]));
        Assert.True(toggled.Holds(ordered[3]));

        Selection untoggled = toggled.Pressed(ordered, ordered[1], KeyModifiers.Primary, clicked: true);
        Assert.False(untoggled.Holds(ordered[1]));
        Assert.True(untoggled.Holds(ordered[3]));

        Selection spanned = start.Pressed(ordered, ordered[3], KeyModifiers.Shift, clicked: true);
        Assert.True(spanned.Holds(ordered[1]));
        Assert.True(spanned.Holds(ordered[2]));
        Assert.True(spanned.Holds(ordered[3]));
        Assert.False(spanned.Holds(ordered[0]));

        Selection keptOnDrag = spanned.Pressed(ordered, ordered[2], KeyModifiers.None, clicked: false);
        Assert.True(keptOnDrag.Holds(ordered[1]));
        Assert.True(keptOnDrag.Holds(ordered[3]));
        Assert.Equal(Some(ordered[2]), keptOnDrag.Lead);

        Selection renamed = spanned.Renamed(HashMap((ordered[1], Some<Key>(new Key.Named("a1"))), (ordered[2], Option<Key>.None)));
        Assert.True(renamed.Holds(new Key.Named("a1")));
        Assert.False(renamed.Holds(ordered[2]));
        Assert.True(renamed.Holds(ordered[3]));

        Selection one = new Selection.One(None).Pressed(ordered, ordered[0], KeyModifiers.Primary, clicked: true);
        Assert.Equal(new Selection.One(Some(ordered[0])), one);
        Assert.Equal(one, one.All(ordered));
    }

    // --- [ENCLOSURES]

    [Fact]
    public void SelectionEnclosedIgnoresStrayKeysAbsentFromOrderedItems() {
        Seq<Key> ordered = [new Key.Named("a"), new Key.Named("b"), new Key.Named("c")];
        Key stray = new Key.Named("ghost");
        HashSet<Key> covered = [ordered[1], stray];

        Selection.Many plain = Assert.IsType<Selection.Many>(Selection.Unselected.Enclosed(ordered, covered, KeyModifiers.None));
        Assert.Equal(HashSet(ordered[1]), plain.Chosen);
        Assert.False(plain.Holds(stray));

        Selection.Many added = Assert.IsType<Selection.Many>(new Selection.Many([ordered[0]]).Enclosed(ordered, covered, KeyModifiers.Shift));
        Assert.Equal(HashSet(ordered[0], ordered[1]), added.Chosen);
        Assert.False(added.Holds(stray));

        Selection.Many toggled = Assert.IsType<Selection.Many>(new Selection.Many([ordered[1]]).Enclosed(ordered, covered, KeyModifiers.Primary));
        Assert.True(toggled.Chosen.IsEmpty);
        Assert.False(toggled.Holds(stray));
    }
}
