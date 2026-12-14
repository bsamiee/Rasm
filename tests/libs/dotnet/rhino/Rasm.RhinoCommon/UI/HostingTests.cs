using System.Runtime.InteropServices;
using Eto.Forms;
using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Rows;
using Rhino;
using Rhino.PlugIns;
using Rhino.UI;
using Xunit;

namespace Rasm.RhinoCommon.Tests.UI;

// --- [SERVICES] ------------------------------------------------------------------------

[Guid("8834DD43-252B-496A-B9A2-41826959FF19")]
public sealed class ProbePanel(RhinoDoc document) : DefinedPanel<ProbePanel>(document), IDefined<View.Panel> {
    public static View.Panel Definition { get; } = new() {
        Identity = typeof(ProbePanel),
        Caption = "Probe",
        Store = new ViewStore {
            Bindings = Some<Func<RhinoDoc, IO<BindingGroup>>>(static doc => IO.lift(() => {
                Record(doc, "built;");
                return new BindingGroup([]);
            })),
        },
        Visible = new RowRule(static _ => IO.pure(value: true)) {
            Changes = static scope => [
                new HostEvent<Unit>(nameof(ProbePanel), (_, _) =>
                    from doc in scope.DocumentIO
                    from attached in IO.lift(() => Record(doc, "listening;"))
                    from release in Products.Released(() => Record(doc, "released;"))
                    select unit),
            ],
        },
    };

    internal static string Trace(RhinoDoc doc) => string.Concat(Optional(doc.Strings.GetValue(nameof(ProbePanel))).ToSeq());

    private static void Record(RhinoDoc doc, string @event) => doc.Strings.SetString(nameof(ProbePanel), Trace(doc) + @event);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class HostingTests {

    [Fact]
    public Task ReleasingANeverShownViewBuildsNothing()
        => RhinoHost.RunAsync(RhinoHost.Headless(static doc => IO.lift(() => {
            using (ProbePanel panel = new(doc)) {
                Assert.Null(Assert.IsType<Panel>(panel.Content, exactMatch: false).Content);
                panel.PanelHidden(doc.RuntimeSerialNumber, ShowPanelReason.Hide);
            }

            Assert.Empty(ProbePanel.Trace(doc));
        })));

    [Fact]
    public Task PanelRealizesOnceSubscribesOnlyWhileShownAndReleasesOnDispose()
        => RhinoHost.RunAsync(RhinoHost.Headless(static doc => WithCatalog(IO.lift(() => {
            using (ProbePanel panel = new(doc)) {
                Panel frame = Assert.IsType<Panel>(panel.Content, exactMatch: false);
                Assert.Null(frame.Content);
                Assert.Empty(ProbePanel.Trace(doc));

                panel.PanelShown(doc.RuntimeSerialNumber, ShowPanelReason.Show);
                Control realized = Assert.IsType<Control>(frame.Content, exactMatch: false);
                Assert.Equal("built;listening;", ProbePanel.Trace(doc));

                panel.PanelShown(doc.RuntimeSerialNumber, ShowPanelReason.Show);
                Assert.Same(realized, frame.Content);
                Assert.Equal("built;listening;", ProbePanel.Trace(doc));

                panel.PanelHidden(doc.RuntimeSerialNumber, ShowPanelReason.Hide);
                panel.PanelHidden(doc.RuntimeSerialNumber, ShowPanelReason.Hide);
                Assert.Equal("built;listening;released;", ProbePanel.Trace(doc));

                panel.PanelShown(doc.RuntimeSerialNumber, ShowPanelReason.Show);
                Assert.Same(realized, frame.Content);
                Assert.Equal("built;listening;released;listening;", ProbePanel.Trace(doc));
            }

            Assert.Equal("built;listening;released;listening;released;", ProbePanel.Trace(doc));
        }))));

    [Fact]
    public Task OptionsPageBuildsOnActivationAndAppliesOnlyUncancelledDrafts()
        => RhinoHost.RunAsync(RhinoHost.Headless(static doc => WithCatalog(
            from value in atomIO(23)
            let preference = Preference.Property(() => value.Value, next => value.Swap(_ => next))
            let definition = new View.Page {
                Identity = typeof(ProbePanel),
                Caption = "Probe preferences",
                Kind = PageDialog.DocumentProperties,
                Commit = new CommitMode.Deferred(ValueSet.Of([])),
                Store = new ViewStore {
                    Bindings = Some<Func<RhinoDoc, IO<BindingGroup>>>(_ => IO.pure(new BindingGroup([ValueBinding.Of(nameof(value), 7, preference)]))),
                },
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

    private static IO<T> WithCatalog<T>(IO<T> body)
        => (from id in IO.lift(static () => PlugIn.IdFromName("Grasshopper2"))
            from loaded in PlugInRegistry.LoadPlugIns([id])
            from plugin in Products.Of(() => PlugIn.Find(id))
            from session in use(Session.Bind(plugin, typeof(HostingTests)), static _ => Session.Close)
            from catalog in ViewCatalog.Load(new ViewCatalog(new PlugInDefinition(), []))
            from result in body
            select result).Bracket();
}
