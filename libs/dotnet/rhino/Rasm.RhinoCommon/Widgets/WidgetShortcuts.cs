using System.Runtime.Versioning;
using AppKit;
using Microsoft.VisualStudio.Threading;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Viewport;
using Rasm.Skia.Input;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.Input;

namespace Rasm.RhinoCommon.Widgets;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record WidgetShortcuts(uint Document, Func<Guid, Option<Key>> Focused, Func<Guid, bool> Hovered,
    Func<Guid, IO<bool>> Admitted, Func<WidgetShortcuts.Stroke, IO<Option<WidgetShortcuts.Match>>> Offer) {
    internal readonly record struct Stroke(Guid Viewport, KeyEquivalent Key, KeyModifiers Modifiers) {
        internal bool PlainText => Modifiers is KeyModifiers.None or KeyModifiers.Shift && Key.IsTextKey(Modifiers, ModifierConvention.Current);

        internal bool Available(rhino_input_state_flags state)
            => !state.HasFlag(rhino_input_state_flags.overlay_focused) || Modifiers.HasFlag(KeyModifiers.Primary)
                || (!PlainText && Key.Canonical is not (ConsoleKey.Tab or ConsoleKey.Enter or ' '
                    or ConsoleKey.LeftArrow or ConsoleKey.RightArrow or ConsoleKey.UpArrow or ConsoleKey.DownArrow));
    }

    internal sealed record Match(IO<Unit> Run, Option<Func<Stroke, IO<Option<Match>>>> Next);

    private sealed record Route(WidgetShortcuts Mount, Guid Viewport, Option<Key> Focus, bool Hovered, Func<Stroke, IO<Option<Match>>> Offer) {
        internal bool Owns(Guid viewport) => Viewport == viewport && s_routing.Value.Contains(Mount)
            && ReferenceEquals(Focus.ValueUnsafe(), Mount.Focused(viewport).ValueUnsafe()) && (Focus.IsSome || !Hovered || Mount.Hovered(viewport));

        internal IO<bool> Admitted => Owns(Viewport) ? Mount.Admitted(Viewport).OnMainThread : IO.pure(value: false);

        internal IO<Option<(Route Route, Match Match)>> At(Stroke stroke)
            => from admitted in Admitted
               from offered in admitted && Owns(stroke.Viewport) ? Offer(stroke).OnMainThread : IO.pure(Option<Match>.None)
               select offered.Map(match => (Route: this, Match: match));
    }

    private sealed record Routing(Seq<WidgetShortcuts> Mounts, Option<Route> Pending, ulong Revision = 0ul) {
        internal bool Contains(WidgetShortcuts mount) => Mounts.Exists(candidate => ReferenceEquals(candidate, mount));
    }

    private static readonly Atom<Routing> s_routing = Atom(new Routing([], None));
    private static readonly AsyncSemaphore s_turn = new(1);

    // --- [LISTENING]

    internal IO<Unit> Listen()
        => Scopes.Acquired(
            (from first in IO.lift(static () => s_routing.Value.Mounts.IsEmpty)
             from attached in when(first, IO.lift(Attach)).As()
             from opened in s_routing.SwapIO(held => held with { Mounts = held.Mounts.Add(this) })
             select this).OnMainThread,
            static mount => (from closed in s_routing.SwapIO(held => held with {
                Mounts = held.Mounts.Filter(candidate => !ReferenceEquals(candidate, mount)).Strict(),
                Pending = held.Pending.Filter(route => !ReferenceEquals(route.Mount, mount)),
            })
                             from detached in when(closed.Mounts.IsEmpty, IO.lift(Detach)).As()
                             select unit).OnMainThread).Map(unit);

    private static void Attach() {
        RhinoApp.KeyboardEvent += Keyed;
        RhinoApp.EscapeKeyPressed += Reset;
        RhinoDoc.ActiveDocumentChanged += Reset;
        RhinoView.SetActive += Reset;
        RhinoPageView.PageViewSpaceChange += Reset;
        Rhino.Commands.Command.BeginCommand += Reset;
    }

    private static void Detach() {
        RhinoApp.KeyboardEvent -= Keyed;
        RhinoApp.EscapeKeyPressed -= Reset;
        RhinoDoc.ActiveDocumentChanged -= Reset;
        RhinoView.SetActive -= Reset;
        RhinoPageView.PageViewSpaceChange -= Reset;
        Rhino.Commands.Command.BeginCommand -= Reset;
    }

    private static void Reset(object? sender, EventArgs args) {
        Clear();
        if (args is Rhino.Commands.CommandEventArgs { Document: { } document }) ignore(Input(document));
    }

    private static void Clear() => ignore(s_routing.Swap(static held => held with { Pending = None, Revision = unchecked(held.Revision + 1ul) }));

    // --- [INPUT]

    internal static bool Accepts(RhinoDoc document) => Input(document).IsSome;

    private static unsafe Option<rhino_input_state_flags> Input(RhinoDoc document)
        => (Native.Available
                ? Native.Value<rhino_input_state>(document, state => HostNative.rhino_input_state_read(document.RuntimeSerialNumber, state)).Map(static state => state.flags).ToOption()
                : Some(rhino_input_state_flags.none))
            .Filter(state => (state & (rhino_input_state_flags.overlay_entering | rhino_input_state_flags.in_command | rhino_input_state_flags.prompt_active))
                    is rhino_input_state_flags.none
                && !document.IsCommandRunning && !RhinoGet.InGet(document) && RhinoDoc.ActiveDoc?.RuntimeSerialNumber == document.RuntimeSerialNumber
                && (!OperatingSystem.IsMacOS() || ReceivesKeys(document)));

    [SupportedOSPlatform("macos")]
    private static bool ReceivesKeys(RhinoDoc document)
        => NSApplication.SharedApplication.KeyWindow is { FirstResponder: { } responder } window
            && responder is not (NSText or INSTextInputClient { HasMarkedText: true })
            && NSTextInputContext.CurrentInputContext?.Client?.HasMarkedText is not true
            && document.Views.ActiveView is { } view
            && (Native.Available ? Viewports.Content(view).Bind(Viewports.Viewed).Exists(content => window.Equals(content.Window))
                : Rhino.UI.RhinoEtoApp.MainWindowForDocument(document) is { } main && main.NativeHandle == window.Handle);

    internal static Guid ViewportOf(RhinoDoc document) => document.Views.ActiveView?.ActiveViewportID ?? Guid.Empty;

    // --- [DISPATCH]

    private static void Keyed(int key)
        => (from document in Optional(RhinoDoc.ActiveDoc)
            from input in Input(document)
            from viewport in Conversions.Present(ViewportOf(document))
            let routing = s_routing.Value
            select OperatingSystem.IsMacOS() ? Pressed(document, viewport, input, routing)
                : Enum.IsDefined((ConsoleKey)key) && (ConsoleKey)key is not ConsoleKey.Escape
                    ? HeldKeys.Read.Bind(keys => Dispatched(document, new Stroke(viewport, (ConsoleKey)key, keys.Modifiers), routing))
                    : unitIO)
            .Match(Some: work => ignore(Session.Run(work.OnMainThread, nameof(WidgetShortcuts))), None: Clear);

    [SupportedOSPlatform("macos")]
    private static IO<Unit> Pressed(RhinoDoc document, Guid viewport, rhino_input_state_flags input, Routing routing)
        => NSApplication.SharedApplication.CurrentEvent switch {
            { Type: NSEventType.FlagsChanged or NSEventType.KeyUp } => unitIO,
            { Type: NSEventType.KeyDown, Window.IsKeyWindow: true } current
                when current.Characters is [var character] && !char.IsSurrogate(character) && current.CharactersIgnoringModifiers is [_] => Struck(current)
                    .Map(key => new Stroke(viewport, key, MacKeys.Modifiers((ulong)current.ModifierFlags)))
                    .Filter(stroke => stroke.Key.Canonical is not ConsoleKey.Escape && stroke.Available(input))
                    .Map(stroke => Dispatched(document, stroke, routing)).IfNone(IO.lift(Clear)),
            _ => IO.lift(Clear),
        };

    [SupportedOSPlatform("macos")]
    private static Option<KeyEquivalent> Struck(NSEvent current)
        => MacKeys.Of((current.ModifierFlags.HasFlag(NSEventModifierMask.CommandKeyMask)
            ? current.GetCharacters(NSEventModifierFlags.Command | (NSEventModifierFlags)(current.ModifierFlags & NSEventModifierMask.ShiftKeyMask))
            : current.CharactersIgnoringModifiers) ?? "", current.KeyCode);

    private static IO<Unit> Dispatched(RhinoDoc document, Stroke stroke, Routing routing) {
        bool Active() => s_routing.Value.Revision == routing.Revision && Input(document).Exists(stroke.Available) && ViewportOf(document) == stroke.Viewport;
        bool Owns((Route Route, Match Match) found) => found.Route.Owns(stroke.Viewport) && Active();

        Seq<Route> available = routing.Mounts.Filter(mount => mount.Document == document.RuntimeSerialNumber)
            .Map(mount => new Route(mount, stroke.Viewport, mount.Focused(stroke.Viewport), mount.Hovered(stroke.Viewport), mount.Offer)).Strict();
        return (from environment in IO.env
                from turn in Scopes.Acquired(IO.liftAsync(() => s_turn.EnterAsync(environment.Token)))
                from chosen in IO.lift(Active).Bind(active => active
                    ? Chosen(available, stroke) : IO.pure(Option<(Route Route, Match Match)>.None)).OnMainThread
                from eligible in chosen.Map(static found => found.Route.Admitted).IfNone(IO.pure(value: false))
                from admitted in IO.lift(() => chosen.Filter(found => eligible && Owns(found))).OnMainThread
                from published in s_routing.SwapIO(held => held.Revision != routing.Revision ? held : held with {
                    Pending = from found in admitted
                              where held.Contains(found.Route.Mount)
                              from next in found.Match.Next
                              select found.Route with { Offer = next },
                })
                select admitted).Bracket()
            .Bind(chosen => IO.lift(() => chosen.Filter(Owns))
                .Bind(static current => current.Map(static found => found.Match.Run).IfNone(unitIO)).OnMainThread);
    }

    private static IO<Option<(Route Route, Match Match)>> Chosen(Seq<Route> available, Stroke stroke) {
        bool focused = available.Exists(static route => route.Focus.IsSome);
        return (s_routing.Value.Pending.Filter(route => route.Owns(stroke.Viewport) && (!focused || route.Focus.IsSome)
                    && available.Exists(candidate => ReferenceEquals(candidate.Mount, route.Mount))).ToSeq()
                + toSeq(available.Filter(route => route.Focus.IsSome || route.Hovered || (!focused && !stroke.PlainText))
                    .OrderByDescending(static route => route.Focus.IsSome).ThenByDescending(static route => route.Hovered)))
            .FoldWhileM(Option<(Route Route, Match Match)>.None, (absent, route) => route.At(stroke)
                .Map<Next<Option<(Route Route, Match Match)>, Option<(Route Route, Match Match)>>>(found => found.IsSome ? Pure(found) : Loop(absent)));
    }
}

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
