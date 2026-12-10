using System.Globalization;
using Eto.Drawing;
using Eto.Forms;
using Rasm.UI.Automation;
using Rasm.UI.Controls.Primitives;
using Rasm.UI.Hosting;
using Rasm.UI.Input;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using Xunit;

namespace Rasm.UI.Eto.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ProjectionTests {

    // --- [KEYS]

    public static TheoryData<Keys, ConsoleKey> ShortcutKeys => new() {
        { Keys.A, ConsoleKey.A }, { Keys.Z, ConsoleKey.Z },
        { Keys.D0, ConsoleKey.D0 }, { Keys.D9, ConsoleKey.D9 },
        { Keys.F1, ConsoleKey.F1 }, { Keys.F12, ConsoleKey.F12 },
        { Keys.F13, ConsoleKey.F13 }, { Keys.F24, ConsoleKey.F24 },
        { Keys.Minus, ConsoleKey.OemMinus }, { Keys.Equal, ConsoleKey.OemPlus },
        { Keys.Comma, ConsoleKey.OemComma }, { Keys.Semicolon, ConsoleKey.Oem1 },
        { Keys.Backslash, ConsoleKey.Oem5 }, { Keys.Quote, ConsoleKey.Oem7 },
        { Keys.Space, ConsoleKey.Spacebar }, { Keys.Left, ConsoleKey.LeftArrow },
    };

    [Theory]
    [TraitAttribute("Platform", "macOS")]
    [MemberData(nameof(ShortcutKeys))]
    public Task MappedPhysicalKeyTargetsItsDeclaredShortcut(Keys key, ConsoleKey expected) =>
        Application.Instance.InvokeAsync(() => {
            using Shaping shaping = new();
            KeyModifiers modifiers = new(Primary: true, Alternate: false, Shift: true);
            Shortcut shortcut = new(expected, modifiers);
            Key.Named id = new("command");
            View view = new Part.Press(static _ => IO.pure(unit)).Drawn(new View.Box {
                Key = id,
                Accessible = new Accessible { Shortcut = shortcut },
            });
            Host host = new(new SKSize(80f, 40f), Projection.Themed().ThrowIfFail(), Visibility.Active, StyleRole.Panel, CultureInfo.InvariantCulture);
            Mount mount = Mount.Create(host, StyleSheet.Empty, new View.Flex(PhysicalAxis.Vertical, [view]), shaping).ThrowIfFail();

            Option<InputEvent> actual = Projection.Keyed(Some(mount), new KeyEventArgs(key | Keys.Application | Keys.Shift, KeyEventType.KeyDown));

            InputEvent.Perform press = Assert.IsType<InputEvent.Perform>(actual.IfNone(static () => throw new InvalidOperationException("Shortcut was not dispatched.")));
            Assert.Equal(Act.Press, press.Act);
            Target.Element target = Assert.IsType<Target.Element>(press.Target);
            Assert.Equal(Seq<Key>(id), target.Id);
            Assert.Equal(modifiers, press.Modifiers);
        });

    [Theory]
    [InlineData(Keys.None)]
    [InlineData(Keys.Application)]
    [InlineData(Keys.PrintScreen)]
    [InlineData(Keys.Keypad0)]
    [InlineData(Keys.Keypad9)]
    public void UnmappedPhysicalKeyProducesNoInput(Keys key) =>
        Assert.True(Projection.Keyed(None, new KeyEventArgs(key, KeyEventType.KeyDown)).IsNone);

    [Theory]
    [TraitAttribute("Platform", "macOS")]
    [InlineData(Keys.Keypad0, ConsoleKey.NumPad0, ConsoleKey.D0)]
    [InlineData(Keys.Keypad9, ConsoleKey.NumPad9, ConsoleKey.D9)]
    public Task KeypadDigitsDoNotActivateEitherNumberShortcut(Keys key, ConsoleKey keypad, ConsoleKey digit) =>
        Application.Instance.InvokeAsync(() => {
            using Shaping shaping = new();
            View root = new View.Flex(PhysicalAxis.Vertical, Seq(keypad, digit).Map(static number => new Part.Press(static _ => IO.pure(unit)).Drawn(new View.Box {
                Key = new Key.Named(number.ToString()),
                Accessible = new Accessible { Shortcut = new Shortcut(number, KeyModifiers.Empty) },
            })));
            Host host = new(new SKSize(80f, 40f), Projection.Themed().ThrowIfFail(), Visibility.Active, StyleRole.Panel, CultureInfo.InvariantCulture);
            Mount mount = Mount.Create(host, StyleSheet.Empty, root, shaping).ThrowIfFail();
            Assert.Equal(2, mount.Tree.Count(static element => element.Accessible.Shortcut.IsSome));

            Assert.True(Projection.Keyed(Some(mount), new KeyEventArgs(key, KeyEventType.KeyDown)).IsNone);
        });

    [Theory]
    [TraitAttribute("Platform", "macOS")]
    [InlineData(Keys.None, false, false, false)]
    [InlineData(Keys.Application, true, false, false)]
    [InlineData(Keys.Alt, false, true, false)]
    [InlineData(Keys.Shift, false, false, true)]
    [InlineData(Keys.Control, false, false, false)]
    [InlineData(Keys.Application | Keys.Alt | Keys.Shift, true, true, true)]
    public Task ModifiersUseMacCommandAndOptionRatherThanControl(Keys keys, bool primary, bool alternate, bool shift) =>
        Application.Instance.InvokeAsync(() => Assert.Equal(new KeyModifiers(primary, alternate, shift), Projection.Modifiers(keys)));
}
