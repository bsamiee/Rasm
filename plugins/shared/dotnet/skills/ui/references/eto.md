# [ETO]

Covers Eto.Forms as host of a drawn scene, from handler seams to windows and theme.

## [01]-[HANDLER_SEAMS]

Widgets are platform-neutral objects over one handler each platform creates, and a capability a drawn scene needs takes the same shape:
- Widgets declare `new interface IHandler : Control.IHandler`, and a platform assembly registers one class per interface through `Platform.Add<T>`
- `Widget()` resolves its handler through `Platform.Instance.Create(typeof(IHandler))`, and `Widget(IHandler handler)` takes a prebuilt one
- Handler classes derive from `WidgetHandler<TControl, TWidget, TCallback>`, with the native view as `Control` and the widget as `Widget`
- `CreateShared<T>()` keeps one instance per platform and throws for an unregistered type, and a call at construction fails at launch
- `ThemedControlHandler<TControl, TWidget, TCallback>` builds a control from other Eto controls on a platform that lacks a native one
- `Widget.Properties` holds per-widget data in a `PropertyStore` without fields
- `Platform.Cache<TKey, TValue>(key)` returns one dictionary per key the platform owns, in place of a static
- `IPlatformInitializer.Initialize(platform)` runs once per platform assembly under `[assembly: ExportInitializer(type, PlatformID = ...)]`

Native reach stays in the platform file:
- Eto.Mac `ToNative(attach)` and `ToEto(this NSView)` convert both ways, and `GetContainerView()` answers the outer view of a scrolled control
- `ToNative(attach: true)` fires the load events for a control hosted in a native view
- `Style.Add<THandler>(name, StyleHandler<THandler>)` sets native state Eto exposes no property for where `Style` holds `name`
- Empty style names match every widget of the type, `Widget.Style` is a space-separated list, and `Control.TriggerStyleChanged()` reruns the handlers
- Objective-C class pairs, blocks, and `GCHandle` pins allocated for a view release with it

```csharp
public interface IFrameClock : Widget.IHandler {
    public IDisposable Start(Control view, Action<Duration> tick);
}

internal sealed class Scene(Control view, Action<Duration> tick) {
    private readonly IFrameClock clock = Platform.Instance.CreateShared<IFrameClock>();

    public IDisposable Animate() => clock.Start(view, tick);
}
```

## [02]-[LIFECYCLE]

Controls attach to a window in a fixed order and detach in reverse, and each stage makes a fact available:

| [INDEX] | [EVENT]                   | [AVAILABLE]                                       |
| :-----: | :------------------------ | :------------------------------------------------ |
|  [01]   | `PreLoad`                 | Widget tree, no native control in its parent      |
|  [02]   | `Load`                    | Native control, size unknown                      |
|  [03]   | `LoadComplete`            | Whole tree loaded, `ParentWindow` set, size known |
|  [04]   | `Shown`                   | First display on screen                           |
|  [05]   | `UnLoad`                  | Removal from the tree, before dispose             |
|  [06]   | `Window.Closing`          | `CancelEventArgs.Cancel` keeps the window         |
|  [07]   | `Window.Closed`           | Window gone                                       |
|  [08]   | `LogicalPixelSizeChanged` | Monitor scale change on the window                |

- `Loaded` is `true` from `Load` to `UnLoad`, and `ParentWindow` is `null` outside that span
- `Parent`, `LogicalParent`, and `VisualParent` differ where a `ThemedControlHandler` inserts controls
- `Detach()` removes a control without disposing it
- `AttachNative()` and `DetachNative()` embed a control in a non-Eto host, and `Application.Attach` joins a host message loop
- `Drawable.Update(region)` paints synchronously or acts as `Invalidate` per platform
- `SuspendLayout()` and `ResumeLayout()` nest around a batch, and an unbalanced `ResumeLayout` throws
- `Closing` runs for a user close and a programmatic `Close()`, and `Closed` disposes what the window owned

```csharp
internal sealed class Lifetime(Func<Window, IDisposable> attach, Control control) : IDisposable {
    private readonly Atom<Option<IDisposable>> held = Atom(Option<IDisposable>.None);

    public IO<Unit> Start() =>
        from loaded in IO.lift(() => control.LoadComplete += Attached)
        from unloaded in IO.lift(() => control.UnLoad += Released)
        from attached in when(control.Loaded, Attach()).As()
        select attached;

    public void Dispose() =>
        (from loaded in IO.lift(() => control.LoadComplete -= Attached)
         from unloaded in IO.lift(() => control.UnLoad -= Released)
         from released in Release()
         select released).Run();

    private void Attached(object? sender, EventArgs e) => Attach().Run();

    private void Released(object? sender, EventArgs e) => Release().Run();

    private IO<Unit> Attach() =>
        from released in Release()
        from lease in IO.lift(() => attach(control.ParentWindow))
        from kept in held.SwapIO(_ => Some(lease))
        select unit;

    private IO<Unit> Release() =>
        from prior in held.ValueIO
        from cleared in held.SwapIO(static _ => None)
        from released in prior.Traverse(static lease => IO.lift(lease.Dispose)).As()
        select unit;
}
```

## [03]-[THREADING]

Eto runs one UI thread and checks it on every widget call:
- `UIThreadCheckMode` defaults to `Error` under a debugger and `Warning` otherwise
- `Invoke` blocks the caller until the UI thread runs its delegate, and a UI thread waiting on that caller deadlocks
- `AsyncInvoke(action)` posts and returns, and `InvokeAsync<T>(func)` returns a `Task`
- Work off the UI thread computes a value and posts the widget write
- `RunIteration()` runs one message loop pass inside a blocking host call
- `UITimer` fires on the UI thread every `Interval` seconds until `Stop()`, at message loop accuracy
- `PlatformFeatures.MultiThreadedUI` is absent on macOS, and a worker under the flag holds `Platform.ThreadStart()` while creating widgets

```csharp
internal static class Posted {
    public static IO<string> Caption<A>(Func<A, string> caption, Label label, IO<A> work) =>
        work.Bind(value => IO.liftAsync(() => Application.Instance.InvokeAsync(() => label.Text = caption(value))));
}
```

## [04]-[GEOMETRY_AND_SCALE]

Every control measure is in logical points, and device scale is a fact of the window's screen:
- `Screen.Scale` is the logical scale, `DPI` is `Scale * 72`, and `RealScale` the device scale
- `LogicalPixelSize` is `RealScale / Scale`, device pixels per point
- `Graphics.PixelsPerPoint` gives the scale of one graphics context
- `RectangleToScreen` and `RectangleFromScreen` move between logical control space and logical screen space
- `Screen.FromRectangle` finds the screen under most of a rectangle, and `WorkingArea` excludes the dock and taskbar
- `Control.Size` set before load is a request, and `GetPreferredSize(available)` is the measured answer
- `Size * float` scales into a `SizeF`, and `Size.Ceiling(SizeF)` rounds it outward to whole device pixels

## [05]-[PIXEL_INTEROP]

`Drawable` paints through `Graphics`, and `Bitmap.Lock()` exposes pixels another renderer fills with no copy:
- `Drawable.Paint` supplies `ClipRectangle` in logical points, and a renderer paints the clip and skips the rest
- `SupportsCreateGraphics` gates `CreateGraphics()` outside `Paint`, and `Graphics.IsRetained` reports drawn content kept between paints
- `Bitmap(size, PixelFormat.Format32bppRgba)` holds alpha, and `Format32bppRgb` and `Format24bppRgb` hold none
- `BitmapData` holds `Data` (pointer), `ScanWidth` (bytes per row), `PremultipliedAlpha`, and `Flipped` (row order)
- `TranslateArgbToData(argb)` maps one ARGB value into the platform byte order and premultiplies under `PremultipliedAlpha`
- `BitmapData` disposes before the bitmap draws or reads, as platforms publish pixels on unlock
- `Graphics.DrawImage(image, RectangleF)` of a device-sized bitmap into logical bounds stays a copy under `ImageInterpolation.None`
- `PixelOffsetMode.None` aligns fills to pixel boundaries, `Half` offsets strokes alone by half a pixel, and `Aligned` offsets strokes and fills alike
- `new Icon(scale, bitmap)` wraps one device raster as a frame at that scale, and `Bitmap.WithSize(width, height)` yields an `Icon` fitted to one size
- `Drawable` over native content needs `PlatformFeatures.DrawableWithTransparentContent`, and `BackgroundColor` fills behind the scene without it
- `TextComposition` and `TextInsertionBoundsRequested` on `Drawable` are the IME hooks of a drawn editor, with `IsActive` true during a composition

```csharp
internal static class Pixels {
    public static SKImageInfo Info(BitmapData data, Size pixels) =>
        new(
            pixels.Width,
            pixels.Height,
            (data.TranslateArgbToData(Colors.Red.ToArgb()) & 0xFF) switch { 0xFF => SKColorType.Rgba8888, _ => SKColorType.Bgra8888 },
            data.PremultipliedAlpha ? SKAlphaType.Premul : SKAlphaType.Unpremul,
            SKColorSpace.CreateSrgb());
}

internal static class Icons {
    public static IO<Icon> Rendered(float scale, Size logical, SKPicture art) =>
        from bitmap in IO.lift(() => new Bitmap(Size.Ceiling(logical * scale), PixelFormat.Format32bppRgba))
        from drawn in (from data in use(() => bitmap.Lock())
                       from surface in use(() => SKSurface.Create(Pixels.Info(data, bitmap.Size), data.Data, data.ScanWidth))
                       from cleared in IO.lift(() => surface.Canvas.Clear(SKColors.Transparent))
                       from scaled in IO.lift(() => surface.Canvas.Scale(scale))
                       from painted in IO.lift(() => surface.Canvas.DrawPicture(art))
                       select painted).Bracket()
        select new Icon(scale, bitmap);
}
```

## [06]-[INPUT]

Input arrives as logical points, flags, and characters, with `Handled` stopping the platform default:
- `MouseEventArgs.Delta` is wheel lines, fractional and momentum-driven on a trackpad, and a scroll by whole lines rounds and keeps the remainder
- `MouseEventArgs.Pressure` and `IsDirectionInverted` describe pen and wheel input
- `Application.Instance.CommonModifier` is `Keys.Application` (the command key) on macOS and `Control` elsewhere, and `AlternateModifier` the other
- `TextInput` holds composed text after keyboard layout and IME, and an editor reads `TextInput` and reserves `KeyDown` for navigation
- `Drawable` receives keys and text only under `CanFocus = true`, which a click then focuses
- On AppKit, convert a point to a child view's superview before calling `HitTest`. Wrapper views change that coordinate space
- Use the pointer hit region for `AcceptsFirstMouse` when an AppKit surface accepts clicks in an inactive window
- `Handled = true` on `KeyDown` stops the menu shortcut lookup, and a drawn view marks only keys it consumed
- `CaptureMouse()` and `ReleaseMouseCapture()` bracket a drag, and a drag without capture loses moves outside the view
- `Gestures` holds `MagnificationGesture`, `RotationGesture`, and `PanGesture` recognizers
- `DragEventArgs.Effects` defaults to `DragEffects.None`, and a target accepts by setting `Copy`, `Move`, or `Link` in `DragOver`
- `DoDragDrop` returns before the drop on macOS (`NSDraggingSession`) and after it on WPF, and the source reads `Effects` in `DragEnd`
- `Clipboard.Instance` and `DataObject` share their members, and `Types` lists what a foreign source offers
- `TreeGridView.GetDragInfo(args)` answers the row and insertion position

```csharp
internal sealed class Drag(Control view) {
    private readonly Atom<Option<PointF>> pressed = Atom(Option<PointF>.None);

    public IO<bool> Down(MouseEventArgs e) =>
        from captured in IO.lift(() => e.Buttons.HasFlag(MouseButtons.Primary) && view.CaptureMouse())
        from held in pressed.SwapIO(_ => Some(e.Location).Filter(_ => captured))
        from handled in IO.lift(() => e.Handled = held.IsSome)
        select handled;

    public Option<SizeF> Moved(MouseEventArgs e) => pressed.Value.Map(start => (SizeF)(e.Location - start));

    public IO<bool> Up(MouseEventArgs e) =>
        from released in IO.lift(view.ReleaseMouseCapture)
        from cleared in pressed.SwapIO(static _ => None)
        from handled in IO.lift(() => e.Handled = true)
        select handled;

    public IO<Unit> Export(string text, Bitmap preview) =>
        use(() => new DataObject { Text = text })
            .Bind(data => IO.lift(() => view.DoDragDrop(data, DragEffects.Copy, preview, new PointF(preview.Width / 2f, preview.Height / 2f))))
            .Bracket();
}
```

## [07]-[COMMANDS_AND_MENUS]

One `Command` holds text, image, shortcut, and state for every menu and toolbar that shows it:
- Synchronous actions take `Command(execute)`, and an async or cancellable action sets `DelegatedCommand` to a CommunityToolkit `AsyncRelayCommand`
- `Command.Execute()` and Eto and Toolkit `RelayCommand.Execute` skip `CanExecute`, and programmatic callers check it at invocation
- `DelegatedCommand` projects `CanExecute(CommandParameter)` to `Enabled`, tracks `CanExecuteChanged`, runs on `Executed`, and unbinds at `null`
- `AsyncRelayCommand` answers `CanExecute` false while it runs unless `AsyncRelayCommandOptions.AllowConcurrentExecutions` is set
- Async commands run one composed `IO` through `RunSafeAsync` and match its `Fin` after the await
- `RunSafeAsync` throws `OperationCanceledException` on cancellation, and `ICommand.Execute` rethrows it
- Implicit conversions to `MenuItem` and `ToolItem` create items of one instance, and `Enabled` written once updates each
- `Shortcut` is a `Keys` chord the menu dispatches
- `MapPlatformCommand(systemCommand, command)` binds a platform edit command, and `SupportedPlatformCommands` lists their names
- `MenuBar.IncludeSystemItems` places platform items where each platform expects them
- Pass a control-relative location to `ContextMenu.Show(control, location)`. On macOS a null location requires an event or key window. `Opening` refreshes state before display

```csharp
internal static class Actions {
    public static Command Keyed(Action<Error> report, string menuText, Keys shortcut, IO<Unit> run) =>
        new() {
            MenuText = menuText,
            Shortcut = Application.Instance.CommonModifier | shortcut,
            DelegatedCommand = new AsyncRelayCommand(async () => (await run.RunSafeAsync().ConfigureAwait(true)).IfFail(report)),
        };

    public static IO<(MenuBar Menu, ToolBar Bar)> Bars(string title, Seq<Command> commands) =>
        from menu in IO.lift(() => new SubMenuItem { Text = title })
        from listed in IO.lift(() => menu.Items.AddRange(commands.Map(static command => command.CreateMenuItem())))
        from bar in IO.lift(() => new ToolBar())
        from tooled in IO.lift(() => bar.Items.AddRange(commands.Map(static command => command.CreateToolItem())))
        select (new MenuBar { IncludeSystemItems = MenuBarSystemItems.All, Items = { menu } }, bar);
}
```

## [08]-[LAYOUT_AND_CONTROLS]

Containers lay out logical sizes, a scale flag takes remaining space, and native controls expose their state as properties:
- `TableCell(control, scaleWidth)` and `TableRow.ScaleHeight` mark growing cells
- `TableLayout.HorizontalScaled` and `AutoSized` build one-row and one-cell tables
- `string` converts to a `Label` and `Image` to an `ImageView` through implicit operators on `Control`
- `TextBox.TextChanging` runs before the change with `Range`, `OldText`, `NewText`, `Source`, and `Cancel`
- Format masks edit in `TextChanging`, and model writes happen in `TextChanged`
- `TreeGridView.DataStore` is an `ITreeGridStore<ITreeGridItem>`, and `ReloadItem(item, reloadChildren)` refreshes one subtree
- `Grid.CellFormatting` sets `BackgroundColor`, `ForegroundColor`, and `Font` per cell at draw time
- `Splitter.PositionChanging` can cancel a move, and `PositionChangeCompleted` ends a drag

```csharp
internal sealed class DigitBox : TextBox {
    protected override void OnTextChanging(TextChangingEventArgs e) =>
        (from cancelled in IO.lift(() => e.Cancel = e.Source is not TextChangeSource.Programmatic && !e.NewText.All(char.IsAsciiDigit))
         from raised in IO.lift(() => base.OnTextChanging(e))
         select raised).Run();
}
```

## [09]-[WINDOWS_AND_THEME]

Windows own a content panel, a menu, a toolbar, and a modality, and appearance changes arrive as events:
- `Dialog.ShowModal(owner)` blocks until `Close()`, `ShowModalAsync(owner)` awaits, and `DefaultButton` and `AbortButton` bind Enter and Escape
- `Dialog.DisplayMode` selects a sheet or a window per platform
- `Owner` keeps a form above its parent, and `FloatingForm` floats above every window of its owner
- `WindowStyle.None` with `Opacity` below 1 and a `Drawable` content makes a floating overlay
- `Application.Instance.Theme` compares by `Equals` to `Themes.System`, `Light`, or `Dark`
- `ThemeChanged` fires on the application and on each control, and `SystemColors` members answer the host's current colors

```csharp
internal sealed class Overlay : FloatingForm {
    public Overlay(double opacity, Window owner, Drawable scene) =>
        (Owner, WindowStyle, ShowInTaskbar, Opacity, Content) = (owner, WindowStyle.None, false, opacity, scene);

    protected override void OnThemeChanged(EventArgs e) =>
        (from raised in IO.lift(() => base.OnThemeChanged(e))
         from filled in IO.lift(() => BackgroundColor = SystemColors.WindowBackground)
         select filled).Run();
}
```
