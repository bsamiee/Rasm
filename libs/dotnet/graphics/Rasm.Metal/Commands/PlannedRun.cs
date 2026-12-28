using System.ComponentModel;
using Rasm.ClangSharp;

namespace Rasm.Metal.Commands;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PlannedRun {
    [Description("Settings of a plan, held in place with all they point to until the plan has read them")]
    internal static unsafe Func<(nint Address, IDisposable Owner)> Pinned<T>(Func<PinnedMemory, T> record) where T : unmanaged
        => () => {
            PinnedMemory pins = new();
            return ((nint)pins.Of<T>(new[] { record(pins) }), pins);
        };
}
