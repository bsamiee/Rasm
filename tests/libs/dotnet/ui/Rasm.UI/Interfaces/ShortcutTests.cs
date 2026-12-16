using Rasm.UI.Interfaces;
using Xunit;

namespace Rasm.UI.Tests.Interfaces;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ShortcutTests {

    [Fact]
    public void SpelledFormatsModifiersAndKeyNamesForCurrentPlatform() {
        Shortcut enter = new Shortcut.Pressed(ConsoleKey.Enter) { Modifiers = KeyModifiers.Primary | KeyModifiers.Option | KeyModifiers.Shift };
        Shortcut letter = new Shortcut.Pressed(ConsoleKey.K);
        (string expectedEnter, string expectedLetter) = OperatingSystem.IsMacOS()
            ? ("⌥⇧⌘↩", "⌘K")
            : ("Ctrl+Alt+Shift+Enter", "Ctrl+K");
        Assert.Equal(expectedEnter, enter.Spelled, StringComparer.Ordinal);
        Assert.Equal(expectedLetter, letter.Spelled, StringComparer.Ordinal);
    }
}
