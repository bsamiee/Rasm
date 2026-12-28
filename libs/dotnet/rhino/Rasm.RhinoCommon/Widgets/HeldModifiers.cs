using Rasm.RhinoCommon.Input;
using Rasm.Skia.Input;

namespace Rasm.RhinoCommon.Widgets;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class HeldModifiers {
    private static readonly Seq<(HeldKey Held, KeyModifiers Modifier)> s_modifiers = [
        (HeldKey.Shift, KeyModifiers.Shift), (HeldKey.Option, KeyModifiers.Option),
        .. OperatingSystem.IsMacOS()
            ? Seq((HeldKey.Command, KeyModifiers.Primary), (HeldKey.Control, KeyModifiers.Control))
            : Seq((HeldKey.Control, KeyModifiers.Primary)),
    ];

    extension(HeldKey held) {
        public KeyModifiers Modifiers
            => s_modifiers.Filter(row => held.HasFlag(row.Held)).Fold(KeyModifiers.None, static (keys, row) => keys | row.Modifier);
    }
}
