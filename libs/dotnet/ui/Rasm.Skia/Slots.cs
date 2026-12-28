using System.Runtime.CompilerServices;
using Rasm.Editing;
using Rasm.Editing.Fields;

namespace Rasm.Skia;

// --- [TYPES] ---------------------------------------------------------------------------

public static class Slots {
    public static Key Handle { get; } = Named();
    internal static Key Edge { get; } = Named();
    internal static Key Tools { get; } = Named();
    internal static Key Notices { get; } = Named();
    internal static Key Question { get; } = Named();
    internal static Key Search { get; } = Named();
    internal static Key Switches { get; } = Named();
    internal static Key Scrim { get; } = Named();
    internal static Key Help { get; } = Named();
    internal static Key Refusal { get; } = Named();
    internal static Key Flight { get; } = Named();
    internal static Key Fragment { get; } = Named();
    internal static Key Grid { get; } = Named();
    internal static Key Guides { get; } = Named();
    internal static Key Grips { get; } = Named();
    internal static Key Overflow { get; } = Named();

    private static Key.Slot Named([CallerMemberName] string name = "") => new(name);
}
