using System.Collections.Generic;
using Eto.Forms;
using Rasm.Editing;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Views;
using Rhino;
using Rhino.UI;
using Xunit;

namespace Rasm.RhinoCommon.Tests.UI.Views;

// --- [FIXTURES] ------------------------------------------------------------------------

internal sealed class CountPanel(RhinoDoc document) : PanelControl(Definition, document) {
    private static HostView.Panel Definition { get; } = new() {
        Identity = typeof(CountPanel),
        Presentation = new CommandPresentation(nameof(CountPanel)),
        Children = [Counter],
    };

    internal sealed record Counts(Atom<int> Changes, Atom<int> Deliveries, Atom<int> Mounts);

    internal static Counts Of(RhinoDoc doc) => doc.RuntimeData.GetValue(typeof(CountPanel), static _ => new Counts(Atom(0), Atom(0), Atom(0)));

    private static IO<Mounted> Counter(RowScope scope)
        => from doc in scope.DocumentIO
           let counts = Of(doc)
           from mounted in counts.Mounts.SwapIO(static count => count + 1)
           from label in use(static () => new Label())
           select new Mounted(label) { Listen = HostEvent.Of(counts.Changes).Within(_ => counts.Deliveries.SwapIO(static count => count + 1).Map(unit)) };
}

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class HostingTests {
    [Fact]
    public Task APanelMountsOnceWhenFirstShownAndHearsEachChangeOnceWhileItShows()
        => RhinoHost.RunAsync(RhinoHost.Headless(static doc => RhinoHost.Native(IO.lift(() => {
            CountPanel.Counts counts = CountPanel.Of(doc);
            uint serial = doc.RuntimeSerialNumber;
            using (CountPanel unseen = new(doc))
                unseen.PanelHidden(serial, ShowPanelReason.Hide);

            Assert.Equal(0, counts.Mounts.Value);
            using (CountPanel panel = new(doc)) {
                panel.PanelShown(serial, ShowPanelReason.Show);
                Control content = Assert.IsType<Control>(panel.Content, exactMatch: false);
                panel.PanelShown(serial, ShowPanelReason.Show);
                Assert.Equal(1, Delivered());

                panel.PanelHidden(serial, ShowPanelReason.Hide);
                panel.PanelHidden(serial, ShowPanelReason.Hide);
                Assert.Equal(1, Delivered());

                panel.PanelShown(serial, ShowPanelReason.Show);
                Assert.Same(content, panel.Content);
                Assert.Equal(2, Delivered());
            }

            Assert.Equal((2, 1), (Delivered(), counts.Mounts.Value));

            int Delivered() {
                _ = counts.Changes.Swap(static value => value + 1);
                return counts.Deliveries.Value;
            }
        }))));

    [Fact]
    public Task ApplyingADocumentPageAfterCancelCannotResurrectItsDiscardedDefaults() {
        Atom<int> value = Atom(23);
        Preference<int> preference = Preference.Of(value.ValueIO, next => value.SwapIO(_ => next).Map(unit));
        HostView.Page definition = new() {
            Identity = typeof(CountPanel),
            Presentation = new CommandPresentation(nameof(HostingTests)),
            Kind = OptionsDialogPage.PageType.DocumentProperties,
            Commit = CommitMode.Deferred,
            Children = [
                scope => from content in use(static () => new Panel())
                         from draft in scope.Over(preference.State)
                         select new Mounted(content) {
                             Listen = HostEvent.Of(draft.Changed).Within(static _ => unitIO),
                             Reset = draft.Write(new Commit<int>(nameof(Mounted.Reset), static _ => 7)),
                         },
            ],
        };
        return RhinoHost.RunAsync(RhinoHost.Headless(doc => RhinoHost.Native(
            from loaded in ViewCatalog.Load(new ViewCatalog([definition])) >> Scopes.Released(ViewCatalog.Load(new ViewCatalog([])))
            let pages = new List<OptionsDialogPage>()
            from listed in ViewCatalog.Pages(OptionsDialogPage.PageType.DocumentProperties, Some(doc), pages)
            from applied in IO.lift(() => {
                OptionsDialogPage page = Assert.Single(pages);
                using IDisposable lifetime = Assert.IsType<IDisposable>(page, exactMatch: false);
                Assert.True(page.OnActivate(active: true));
                page.OnDefaults();
                Assert.Equal(23, value.Value);
                page.OnCancel();
                _ = value.Swap(static _ => 41);
                Assert.True(page.OnApply());
                Assert.Equal(41, value.Value);

                Assert.True(page.OnActivate(active: false));
                Assert.True(page.OnActivate(active: true));
                page.OnDefaults();
                Assert.Equal(41, value.Value);
                Assert.True(page.OnApply());
                Assert.Equal(7, value.Value);
            })
            select unit)));
    }
}
