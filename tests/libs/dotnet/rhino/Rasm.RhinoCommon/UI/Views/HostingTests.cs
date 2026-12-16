using System.Runtime.InteropServices;
using Eto.Forms;
using Microsoft.Extensions.Logging.Abstractions;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Views;
using Rasm.UI.Editing;
using Rhino;
using Rhino.PlugIns;
using Rhino.UI;
using Xunit;

namespace Rasm.RhinoCommon.Tests.UI.Views;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ProbeState(int Count) {
    public static ProbeState Default { get; } = new(7);
}

// --- [SERVICES] ------------------------------------------------------------------------

[Guid("8834DD43-252B-496A-B9A2-41826959FF19")]
public sealed class ProbePanel(RhinoDoc document) : DefinedPanel<ProbePanel>(document), IDefined<HostView.Panel> {
    public static HostView.Panel Definition { get; } = new() {
        Identity = typeof(ProbePanel),
        Presentation = new Presentation("Probe"),
        Children = [new ProbeChild()],
    };

    internal static string Trace(RhinoDoc doc) => string.Concat(Optional(doc.Strings.GetValue(nameof(ProbePanel))).ToSeq());

    internal static Unit Record(RhinoDoc doc, string @event) => ignore(doc.Strings.SetString(nameof(ProbePanel), Trace(doc) + @event));
}

internal sealed record ProbeDraft(StateSource<ProbeState> Source) : Child {
    public override IO<Mounted> Mount(RowScope scope)
        => from content in use(static () => new Panel())
           from drafted in scope.Mode.Over(Source)
           select new Mounted(content) {
               Listen = HostEvent.Of(drafted.Changed).Within(static _ => unitIO),
               Reset = drafted.Write(new Commit<ProbeState>(nameof(Mounted.Reset), static _ => ProbeState.Default)),
           };
}

internal sealed record ProbeChild : Child {
    public override IO<Mounted> Mount(RowScope scope)
        => from doc in scope.DocumentIO
           from built in IO.lift(() => ProbePanel.Record(doc, "built;"))
           from content in use(static () => new Panel())
           select new Mounted(content) {
               Listen = from attached in IO.lift(() => ProbePanel.Record(doc, "listening;"))
                        from release in Products.Released(() => ProbePanel.Record(doc, "released;"))
                        select unit,
           };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class HostingTests {

    [Fact]
    public Task ReleasingANeverShownViewBuildsNothing()
        => RhinoHost.RunAsync(RhinoHost.Headless(static doc => IO.lift(() => {
            using (ProbePanel panel = new(doc)) {
                Assert.Null(panel.Content);
                panel.PanelHidden(doc.RuntimeSerialNumber, ShowPanelReason.Hide);
            }

            Assert.Empty(ProbePanel.Trace(doc));
        })));

    [Fact]
    public Task PanelRealizesOnceSubscribesOnlyWhileShownAndReleasesOnDispose()
        => RhinoHost.RunAsync(RhinoHost.Headless(static doc => WithCatalog(IO.lift(() => {
            using (ProbePanel panel = new(doc)) {
                Assert.Null(panel.Content);
                Assert.Empty(ProbePanel.Trace(doc));

                panel.PanelShown(doc.RuntimeSerialNumber, ShowPanelReason.Show);
                Control realized = Assert.IsType<Control>(panel.Content, exactMatch: false);
                Assert.Equal("built;listening;", ProbePanel.Trace(doc));

                panel.PanelShown(doc.RuntimeSerialNumber, ShowPanelReason.Show);
                Assert.Same(realized, panel.Content);
                Assert.Equal("built;listening;", ProbePanel.Trace(doc));

                panel.PanelHidden(doc.RuntimeSerialNumber, ShowPanelReason.Hide);
                panel.PanelHidden(doc.RuntimeSerialNumber, ShowPanelReason.Hide);
                Assert.Equal("built;listening;released;", ProbePanel.Trace(doc));

                panel.PanelShown(doc.RuntimeSerialNumber, ShowPanelReason.Show);
                Assert.Same(realized, panel.Content);
                Assert.Equal("built;listening;released;listening;", ProbePanel.Trace(doc));
            }

            Assert.Equal("built;listening;released;listening;released;", ProbePanel.Trace(doc));
        }))));

    [Fact]
    public Task OptionsPageBuildsOnActivationAndAppliesOnlyUncancelledDrafts()
        => RhinoHost.RunAsync(RhinoHost.Headless(static doc => WithCatalog(
            from value in atomIO(23)
            let preference = Preference.Of(IO.lift(() => new ProbeState(value.Value)), next => IO.lift(() => value.Swap(_ => next.Count)).Map(static _ => unit))
            let definition = new HostView.Page {
                Identity = typeof(ProbePanel),
                Presentation = new Presentation("Probe preferences"),
                Kind = PageDialog.DocumentProperties,
                Commit = PageCommit.Deferred,
                Children = [new ProbeDraft(preference.State)],
            }
            from verified in IO.lift(() => {
                DefinedOptionsPage page = new(definition, Some(doc));
                using Panel frame = Assert.IsType<Panel>(page.PageControl, exactMatch: false);
                Assert.True(page.ShowApplyButton);
                Assert.True(page.ShowDefaultsButton);
                Assert.Null(frame.Content);
                Assert.True(page.OnActivate(active: false));
                Assert.Null(frame.Content);

                Assert.True(page.OnActivate(active: true));
                Control realized = Assert.IsType<Control>(frame.Content, exactMatch: false);
                page.OnDefaults();
                Assert.Equal(23, value.Value);
                page.OnCancel();
                Assert.True(page.OnApply());
                Assert.Equal(23, value.Value);

                Assert.True(page.OnActivate(active: false));
                Assert.True(page.OnActivate(active: true));
                Assert.Same(realized, frame.Content);
                page.OnDefaults();
                Assert.Equal(23, value.Value);
                Assert.True(page.OnApply());
                Assert.Equal(7, value.Value);
            })
            select unit)));

    [Fact]
    public async Task ViewTypeWithoutAGuidIsRefusedWhenOpenedNotWhenDeclared() {
        HostView.Panel view = new() { Identity = typeof(ProbeState), Presentation = new Presentation("Unidentified") };
        Fin<Mounted> opened = await RhinoHost.RunSafeAsync(RhinoHost.Headless(doc => HostedView.Opened(view, new RowScope(view.Identity, Some(doc), new CommitMode.Immediate()))));
        Assert.Equal(RhinoReason.Missing, opened.RequireFailure().Single<Fault<RhinoReason>>().Reason);
    }

    [Fact]
    public Task CommandMadeBeforeTheSessionBindsAnswersItsEnglishName()
        => RhinoHost.RunAsync(RhinoHost.Headless(static _ => IO.lift(() => {
            DocumentCommand command = new(new CommandDefinition("RasmUnboundProbe", new CommandInput.Document(static _ => unitIO)));
            Assert.Equal("RasmUnboundProbe", command.LocalName);
            Assert.NotEqual(Guid.Empty, command.Id);
        })));

    private static IO<T> WithCatalog<T>(IO<T> body)
        => (from id in IO.lift(static () => PlugIn.IdFromName("Grasshopper2"))
            from loaded in Products.Accepted(() => PlugIn.LoadPlugIn(id))
            from plugin in Products.Of(() => PlugIn.Find(id))
            from session in use(Session.Bind(plugin, typeof(HostingTests).Assembly, NullLogger.Instance), static _ => Session.Close)
            from catalog in ViewCatalog.Load(new ViewCatalog(new PlugInDefinition(), []))
            from result in body
            select result).Bracket();
}
