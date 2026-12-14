using System.Runtime.Versioning;
using Rhino;
using Rhino.Render;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Render.Content;

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public static class ContentEditors {

    // --- [SELECTION]

    public static unsafe IO<Seq<Guid>> Selection(RhinoDoc document, RenderContentKind kind)
        => (from ids in use(static () => new SimpleArrayGuid())
            from read in Native.Call<Unit>(kind, (_, _) => NativeMethods.rasm_rhino_content_selection_read(document.RuntimeSerialNumber, (rasm_rhino_content_kind)kind, (void*)ids.NonConstPointer()))
            select toSeq(ids.ToArray()).Strict()).Bracket();

    public static unsafe IO<Unit> Select(RhinoDoc document, RenderContentKind kind, Seq<Guid> contents)
        => use(() => new SimpleArrayGuid(contents)).Bind(ids => Native.Call<Unit>(kind, (_, _) => NativeMethods.rasm_rhino_content_selection_set(document.RuntimeSerialNumber, (rasm_rhino_content_kind)kind, (void*)ids.ConstPointer()))).Bracket();

    // --- [BATCHES]

    public static unsafe IO<T> Batch<T>(IO<T> work, bool showWaitCursor, Option<int> expectedChanges = default)
        => Native.Acquire((expectedChanges, showWaitCursor), (session, handle) => NativeMethods.rasm_rhino_content_pause_add(session, expectedChanges.IfNone(-1), showWaitCursor, handle)).Bind(_ => work).Bracket();
}
