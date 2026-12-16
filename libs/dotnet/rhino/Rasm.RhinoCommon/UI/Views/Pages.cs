using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.UI.Editing;
using Rhino;
using Rhino.Commands;
using Rhino.UI;

namespace Rasm.RhinoCommon.UI.Views;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<OptionsDialogPage.PageType>(SkipIComparable = true, SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class PageDialog {
    public static readonly PageDialog Options = new(OptionsDialogPage.PageType.Options, "OptionsPage", RhinoEtoApp.ApplicationPreferencesWindowForPage);
    public static readonly PageDialog DocumentProperties = new(OptionsDialogPage.PageType.DocumentProperties, "DocumentPropertiesPage", RhinoEtoApp.DocumentPropertiesWindowForPage);

    private string Command { get; }

    [UseDelegateFromConstructor]
    public partial Eto.Forms.Window? WindowForPage(OptionsDialogPage page);

    public IO<Unit> Open(RhinoDoc doc, string englishTitle)
        => IO.lift(() => ScriptValue.Word(englishTitle))
            .Bind(word => new Macro(Command, [new MacroStep.Literal(new ScriptValue.Named(word.English))]).Run(doc));
}

[SmartEnum]
public sealed partial class PageCommit {
    public static readonly PageCommit Immediate = new(static _ => new CommitMode.Immediate());
    public static readonly PageCommit Revertible = new(static held => new CommitMode.Revertible(held));
    public static readonly PageCommit Deferred = new(static held => new CommitMode.Deferred(held));

    [UseDelegateFromConstructor]
    internal partial CommitMode Mode(Settlements held);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal sealed class DefinedOptionsPage : OptionsDialogPage, IDisposable {

    // --- [STATE]

    private readonly HostView.Page _page;
    private readonly Settlements _held = new();
    private readonly CommitMode _mode;
    private readonly PageFrame _frame;

    internal DefinedOptionsPage(HostView.Page page, Option<RhinoDoc> document) : base(page.Presentation.Name) {
        (_page, _mode) = (page, page.Commit.Mode(_held));
        _frame = new PageFrame(() => Mounting(new RowScope(page.Identity, document, _mode)));
        (NavigationTextIsBold, NavigationTextColor) = (page.NavigationBold, Conversions.Unset(page.NavigationColor));
    }

    // --- [PAGE]

    public override string LocalPageTitle => _page.Title.Local;

    public override System.Drawing.Image? PageImage
        => Session.Run(IconSlot.Page.Square.Bind(pixels => _page.Presentation.Icon.Match(
                Some: icon => Icons.Raster(icon, pixels).Map(static System.Drawing.Image? (bitmap) => bitmap),
                None: () => IO.lift(() => Session.PlugIn.Map(plugIn => (System.Drawing.Image?)plugIn.Icon(pixels))))))
            .IfFail((System.Drawing.Image?)null);

    public override HostFrame PageControl => _frame.Control;

    public override bool ShowApplyButton => _mode is CommitMode.Deferred;

    public override bool ShowDefaultsButton => true;

    // --- [CALLBACKS]

    public override bool OnActivate(bool active) => _frame.Activated(active);

    public override void OnHelp() => ignore(Session.Run(HelpTopic.Shown(_page.Help)));

    public override bool OnApply() => Session.Run(Settled(_held.Accept)).Map(static _ => true).IfFail(alternative: false);

    public override void OnCancel() => ignore(Session.Run(Settled(_held.Discard)));

    public override void OnDefaults() => ignore(_frame.Run(static mounted => mounted.Reset));

    public override Result RunScript(RhinoDoc doc, RunMode mode) => HostedView.Scripted(_page, IO.pure(doc), new CommitMode.Immediate());

    public void Dispose() => _frame.Dispose();

    // --- [MOUNTING]

    private IO<Unit> Settled(IO<Unit> settle) => settle >> IO.lift(() => Modified = false).Map(static _ => unit);

    private IO<Mounted> Mounting(RowScope scope)
        => from mounted in HostedView.Opened(_page, scope)
           from discarded in Scopes.Released(_held.Discard.OnMainThread)
           from closed in OperatingSystem.IsMacOS()
               ? HostedView.Loaded(_frame.Control, WindowClosed)
               : unitIO
           select mounted with {
               Listen = mounted.Listen
                   >> mounted.Edited.Within(_ => IO.lift(() => { Modified = true; }))
                   >> _page.Visible.Traverse(rule => rule.Changed(scope).Within(_ =>
                       rule.Holds(scope).Bind(shown => unless(shown, IO.lift(RemovePage)).As()))).As().Map(static _ => unit),
           };

    private IO<Unit> WindowClosed
        => IO.lift(() => Optional(_page.Kind.WindowForPage(this)))
            .Bind(window => window.Traverse(held =>
                HostEvent.Of<EventArgs>(h => held.Closed += h, h => held.Closed -= h).Within(_ => Settled(_held.Discard))).As())
            .Map(static _ => unit);
}
