using System.Collections.Generic;
using System.Runtime.InteropServices;
using Eto.Forms;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Views;
using Rasm.Skia.Editing;
using Rhino;
using Rhino.UI;
using Xunit;

namespace Rasm.RhinoCommon.Tests.UI.Views;

// --- [FIXTURES] ------------------------------------------------------------------------

[Guid("8834DD43-252B-496A-B9A2-41826959FF19")]
public sealed class CountPanel(RhinoDoc document) : DefinedPanel<CountPanel>(document), IDefined<HostView.Panel> {
    public static HostView.Panel Definition { get; } = new() {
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
           select new Mounted(label) {
               Listen = HostEvent.Of(counts.Changes).Within(next =>
                   from delivered in counts.Deliveries.SwapIO(static count => count + 1)
                   from updated in IO.lift(() => label.Text = next.ToString(System.Globalization.CultureInfo.InvariantCulture))
                   select unit),
           };
}

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class HostingTests {
    [Fact]
    public Task DisposingAHiddenPanelBeforeItsFirstShowNeverMountsItsChildren()
        => RhinoHost.RunAsync(RhinoHost.Headless(static doc => RhinoHost.Native(IO.lift(() => {
            using (CountPanel panel = new(doc))
                panel.PanelHidden(doc.RuntimeSerialNumber, ShowPanelReason.Hide);

            Assert.Equal(0, CountPanel.Of(doc).Mounts.Value);
        }))));

    [Fact]
    public Task RepeatedPanelNotificationsDeliverEachVisibleChangeOnceAndNothingAfterDisposal()
        => RhinoHost.RunAsync(RhinoHost.Headless(static doc => RhinoHost.Native(IO.lift(() => {
            CountPanel.Counts counts = CountPanel.Of(doc);
            uint serial = doc.RuntimeSerialNumber;
            using (CountPanel panel = new(doc)) {
                panel.PanelShown(serial, ShowPanelReason.Show);
                Control content = Assert.IsType<Control>(panel.Content, exactMatch: false);
                panel.PanelShown(serial, ShowPanelReason.Show);
                _ = counts.Changes.Swap(static value => value + 1);
                Assert.Equal(1, counts.Deliveries.Value);

                panel.PanelHidden(serial, ShowPanelReason.Hide);
                panel.PanelHidden(serial, ShowPanelReason.Hide);
                _ = counts.Changes.Swap(static value => value + 1);
                Assert.Equal(1, counts.Deliveries.Value);

                panel.PanelShown(serial, ShowPanelReason.Show);
                Assert.Equal(1, counts.Mounts.Value);
                Assert.Same(content, panel.Content);
                _ = counts.Changes.Swap(static value => value + 1);
                Assert.Equal(2, counts.Deliveries.Value);
            }

            _ = counts.Changes.Swap(static value => value + 1);
            Assert.Equal(2, counts.Deliveries.Value);
        }))));

    private static Func<RowScope, IO<Mounted>> Defaults(StateSource<int> source)
        => scope => from content in use(static () => new Panel())
                    from draft in scope.Mode.Over(source)
                    select new Mounted(content) {
                        Listen = HostEvent.Of(draft.Changed).Within(static _ => unitIO),
                        Reset = draft.Write(new Commit<int>(nameof(Mounted.Reset), static _ => 7)),
                    };

    [Fact]
    public Task ApplyingADocumentPageAfterCancelCannotResurrectItsDiscardedDefaults() {
        Atom<int> value = Atom(23);
        Preference<int> preference = Preference.Of(value.ValueIO, next => value.SwapIO(_ => next).Map(unit));
        HostView.Page definition = new() {
            Identity = typeof(CountPanel),
            Presentation = new CommandPresentation(nameof(Defaults)),
            Kind = PageDialog.DocumentProperties,
            Commit = static held => new CommitMode.Deferred(held),
            Children = [Defaults(preference.State)],
        };
        return RhinoHost.RunAsync(RhinoHost.Headless(doc => RhinoHost.Native(
            from loaded in ViewCatalog.Load(new ViewCatalog([definition])) >> Scopes.Released(ViewCatalog.Load(new ViewCatalog([])))
            let pages = new List<OptionsDialogPage>()
            from listed in ViewCatalog.Pages(PageDialog.DocumentProperties, Some(doc), pages)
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
