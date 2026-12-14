using System.Globalization;
using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Rows;
using Rhino;
using Rhino.Render.PostEffects;
using Rhino.UI;
using Rhino.UI.Controls;
using Rhino.UI.Controls.DataSource;

namespace Rasm.RhinoCommon.Render.Effects;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class DefinedEffectSection<TState> : EtoPostEffectCollapsibleSection, ICollapsibleSection, ICollapsibleSection2, ICollapsibleSection3
    where TState : notnull {

    // --- [STATE]

    private readonly PostEffectType _stage;
    private readonly Guid _id;
    private readonly View.Section _row;
    private readonly HostedSection _hosted;

    public DefinedEffectSection(PostEffect effect, TState initial, Func<Preference<TState>, View.Section> build) {
        (PostEffectId, _stage) = (effect.Id, effect.PostEffectType);
        _row = build(Preference.Of(
            IO.lift(() => Optional(GetParameter(EffectList.StateKey, defaultValue: null) as string)).Bind(text => IO.lift(() => text.Match(Some: EffectList.Decoded<TState>, None: () => initial))),
            state => Products.Accepted(() => SetParameter(EffectList.StateKey, EffectList.Encoded(state)))));
        _id = _row.Identity.GUID;
        _hosted = new HostedSection(this, _row.Actions, Some(ProviderIds.RdkRenderingPostEffects), () => Excluded, visible: true,
            from document in IO.lift(() => Conversions.Required(
                Optional(ViewModel?.GetData(ProviderIds.RdkRendering, bForWrite: false, bAutoChangeBracket: false))
                    .Bind(static rendering => Optional(RhinoDoc.FromRuntimeSerialNumber(EffectList.RhinoDocumentId(rendering)))),
                subject: (_row.Caption, typeof(RhinoDoc))))
            from scope in RowScope.Open(Some(document), new CommitMode.Immediate())
            from body in ViewBody.Realize(_row, _row.Actions, scope)
            select body);
    }

    // --- [IDENTITY]

    public override Guid PostEffectId { get; }
    public override string SettingsTag => _id.ToString("D", CultureInfo.InvariantCulture);
    Guid ICollapsibleSection.Id => _id;
    public override Guid PlugInId => Session.PlugIn.Id;
    public override LocalizeStringPair Caption => LocalText.Of(_row.Caption);
    public override int SectionHeight => _hosted.Height;
    public override bool Hidden => Excluded || _hosted.Hidden;

    private bool Excluded
        => !GetPostEffects(_stage).Any(listed => listed.Id == PostEffectId && listed.IsSelected && (_stage is PostEffectType.ToneMapping || listed.Shown));

    // --- [HEADER]

    IHeaderButtonHandler ICollapsibleSection2.NewHeaderButtonHandler() => _hosted.Header.ValueUnsafe()!;

    void ICollapsibleSection2.OnAttachingToHolder(ICollapsibleSectionHolder2 holder) { }

    void ICollapsibleSection2.OnAttachedToHolder(ICollapsibleSectionHolder2 holder) { }

    void ICollapsibleSection2.OnDetachingFromHolder(ICollapsibleSectionHolder2 holder) { }

    void ICollapsibleSection2.OnDetachedFromHolder(ICollapsibleSectionHolder2 holder) { }

    bool ICollapsibleSection2.EnableHeaderButton(int index, bool bEnable) => false;

    bool ICollapsibleSection2.ShowHeaderButton(int index, bool bShow) => false;

    void ICollapsibleSection3.UpdateView(uint flags) => _hosted.Reread();

    // --- [RELEASE]

    protected override void Dispose(bool disposing) {
        Conversions.Present(disposing, _hosted).Iter(static held => held.Dispose());
        base.Dispose(disposing);
    }
}
