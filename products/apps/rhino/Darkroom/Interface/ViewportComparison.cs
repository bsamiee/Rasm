using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Display.Styles;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.Display;

namespace Darkroom.Interface;

// --- [MODELS] --------------------------------------------------------------------------

internal static class ComparisonPage {
    internal const int Length = 6;

    internal static int Count(int items) => int.Max(1, (items + Length - 1) / Length);

    internal static Seq<T> Of<T>(Seq<T> items, int page)
        => items.Skip(int.Clamp(page, 0, Count(items.Count) - 1) * Length).Take(Length).Strict();
}

internal sealed record ViewportStyleChoice(Guid Id, string Name, Option<DisplayModeDefinition> Style) {
    internal IO<Unit> Select(RhinoDoc doc, Guid owner, ViewportTarget target)
        => Viewports.Edit(doc, new ViewportSet.One(target),
            viewport => Style.Map(style => DisplayModes.Ensure(owner, style with { InMenu = false }))
                .IfNone(() => IO.pure(Id)).Bind(mode => DisplayModes.Select(viewport, mode)), new Redraw.AllViews()).OnMainThread.Map(unit);
}

internal sealed record ViewportComparison(Guid Owner, ViewportTarget.Id Target, Guid ViewportId, ViewportStyleChoice Current, Seq<ViewportStyleChoice> Styles) {
    public int Page { get; init; }

    internal bool Stands(DarkroomState room) => room.Picture.LiveViewport == Some(ViewportId);

    internal int PageCount => ComparisonPage.Count(Styles.Count);

    internal Seq<ViewportStyleChoice> Choices => Current.Cons(ComparisonPage.Of(Styles, Page));

    internal static IO<Unit> Open(DarkroomState room)
        => from closed in DarkroomState.Write(room.Document, view => (room with { View = view }).ShutWall()
               .Tooled(None).View)
           from options in Read(room.Document)
           from shown in DarkroomState.Write(room.Document, view => view with {
               ViewportComparison = Some(options with { Styles = options.Styles.Filter(static style => style.Id != DisplayModeDescription.RaytracedId) }),
           })
           select unit;

    internal static IO<ViewportComparison> Read(RhinoDoc doc)
        => from owner in IO.lift(static () => Conversions.Identified(typeof(DarkroomPlugIn).Assembly))
           from active in Viewports.With(doc, new ViewportTarget.Active(), static row =>
               use(Calls.Of(() => row.Viewport.DisplayMode))
                   .Map(mode => (Target: new ViewportTarget.Id(row.View is RhinoPageView { ActiveDetailId: var detail } && detail != Guid.Empty
                           ? detail : row.Viewport.Id),
                       ViewportId: row.Viewport.Id, Mode: new ViewportStyleChoice(mode.Id, mode.LocalName, None))).Bracket()).OnMainThread
           from installed in DisplayModes.Available
           let presets = ViewportStyles.Architectural.Map(style => new ViewportStyleChoice(DisplayModes.Id(owner, style), style.Name, Some(style))).Strict()
           let styles = presets + installed.Filter(mode => !presets.Exists(style => style.Id == mode.Id))
               .Map(static mode => new ViewportStyleChoice(mode.Id, mode.Name, None))
           select new ViewportComparison(owner, active.Target, active.ViewportId, active.Mode, styles.Filter(style => style.Id != active.Mode.Id).Strict());

    internal IO<Unit> Apply(DarkroomState room, ViewportStyleChoice choice)
        => DarkroomState.Write(room.Document, static view => view with { Tool = None, Preview = None })
           >> choice.Select(room.Document, Owner, Target)
           >> DarkroomState.Write(room.Document, static view => view with { ViewportComparison = None, ShowViewport = true })
           >> ViewRows.Page(room, DarkroomInterface.Views);
}
