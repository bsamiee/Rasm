using System.Runtime.CompilerServices;
using Rasm.Editing;

namespace Rasm.Skia;

// --- [VALUES] --------------------------------------------------------------------------

internal static class Slots {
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
    internal static Key Menu { get; } = Named();

    private static Key.Slot Named([CallerMemberName] string name = "") => new(name);
}
