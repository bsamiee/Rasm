using System.Runtime.CompilerServices;
using Rhino.UI;

namespace Rasm.Rhino.Widgets;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class MouseMoveHook(Action<MouseCallbackEventArgs> deliver) : MouseCallback {
    protected override void OnMouseMove(MouseCallbackEventArgs e) => deliver(e);
}

internal sealed class EndMouseMoveHook(Action<MouseCallbackEventArgs> deliver) : MouseCallback {
    protected override void OnEndMouseMove(MouseCallbackEventArgs e) => deliver(e);
}

internal sealed class MouseDownHook(Action<MouseCallbackEventArgs> deliver) : MouseCallback {
    protected override void OnMouseDown(MouseCallbackEventArgs e) => deliver(e);
}

internal sealed class EndMouseDownHook(Action<MouseCallbackEventArgs> deliver) : MouseCallback {
    protected override void OnEndMouseDown(MouseCallbackEventArgs e) => deliver(e);
}

internal sealed class MouseUpHook(Action<MouseCallbackEventArgs> deliver) : MouseCallback {
    protected override void OnMouseUp(MouseCallbackEventArgs e) => deliver(e);
}

internal sealed class EndMouseUpHook(Action<MouseCallbackEventArgs> deliver) : MouseCallback {
    protected override void OnEndMouseUp(MouseCallbackEventArgs e) => deliver(e);
}

internal sealed class MouseDoubleClickHook(Action<MouseCallbackEventArgs> deliver) : MouseCallback {
    protected override void OnMouseDoubleClick(MouseCallbackEventArgs e) => deliver(e);
}

internal sealed class MouseEnterHook(Action<MouseCallbackEventArgs> deliver) : MouseCallback {
    protected override void OnMouseEnter(MouseCallbackEventArgs e) => deliver(e);
}

internal sealed class MouseHoverHook(Action<MouseCallbackEventArgs> deliver) : MouseCallback {
    protected override void OnMouseHover(MouseCallbackEventArgs e) => deliver(e);
}

internal sealed class MouseLeaveHook(Action<MouseCallbackEventArgs> deliver) : MouseCallback {
    protected override void OnMouseLeave(MouseCallbackEventArgs e) => deliver(e);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Pointer {
    public static readonly DocumentEvent<MouseCallbackEventArgs> MouseMove = Mouse(static deliver => new MouseMoveHook(deliver));
    public static readonly DocumentEvent<MouseCallbackEventArgs> EndMouseMove = Mouse(static deliver => new EndMouseMoveHook(deliver));
    public static readonly DocumentEvent<MouseCallbackEventArgs> MouseDown = Mouse(static deliver => new MouseDownHook(deliver));
    public static readonly DocumentEvent<MouseCallbackEventArgs> EndMouseDown = Mouse(static deliver => new EndMouseDownHook(deliver));
    public static readonly DocumentEvent<MouseCallbackEventArgs> MouseUp = Mouse(static deliver => new MouseUpHook(deliver));
    public static readonly DocumentEvent<MouseCallbackEventArgs> EndMouseUp = Mouse(static deliver => new EndMouseUpHook(deliver));
    public static readonly DocumentEvent<MouseCallbackEventArgs> MouseDoubleClick = Mouse(static deliver => new MouseDoubleClickHook(deliver));
    public static readonly DocumentEvent<MouseCallbackEventArgs> MouseEnter = Mouse(static deliver => new MouseEnterHook(deliver));
    public static readonly DocumentEvent<MouseCallbackEventArgs> MouseHover = Mouse(static deliver => new MouseHoverHook(deliver));
    public static readonly DocumentEvent<MouseCallbackEventArgs> MouseLeave = Mouse(static deliver => new MouseLeaveHook(deliver));

    private static DocumentEvent<MouseCallbackEventArgs> Mouse(Func<Action<MouseCallbackEventArgs>, MouseCallback> hook, [CallerArgumentExpression(nameof(hook))] string label = "") =>
        new(
            label,
            deliver => use(() => {
                MouseCallback callback = hook(args => Session.Run(deliver(args), label));
                callback.Enabled = true;
                return callback;
            }, static callback => callback.Enabled = false).Map(unit),
            static args => Conversions.Serial(args.View.Document));
}
