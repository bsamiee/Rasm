using System.Runtime.CompilerServices;
using System.Security.Cryptography;
using System.Text;
using Grasshopper2;
using Grasshopper2.Display;
using Grasshopper2.Doc;
using Grasshopper2.Framework;
using Grasshopper2.Types.Colour;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Skinning;
using Grasshopper2.UI.TabbedPanel;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.UI.Editing;
using Rhino;

namespace Rasm.Grasshopper.Styling;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record GrasshopperTheme(string Name) {

    // --- [DECLARATIONS]

    public Option<SkinDefinition> Basis { get; init; }
    public Func<SkinDefinition, Seq<SkinEdit>> Skin { get; init; } = static _ => [];
    public Option<Func<Guises, Guises>> Preview { get; init; }
    public Seq<NamedColour> Swatches { get; init; }
    public Either<PaletteMergeBehaviour, NamedPalette.MergeDelegate> Collisions { get; init; } = PaletteMergeBehaviour.Throw;
    public Seq<Rule> Tabs { get; init; }
    public Seq<IO<IO<Unit>>> Overrides { get; init; }

    // --- [DEFINITIONS]

    public static Fin<GrasshopperTheme> Parse(string name, string text)
        => SkinEdit.Parse(text).Bind(basis => {
            GrasshopperTheme theme = new(name) { Basis = Some(basis) };
            return theme.Definition.Map(_ => theme);
        });

    public Fin<SkinDefinition> Definition => Resolved.Map(static skins => skins.Definition);

    private Fin<(SkinDefinition Definition, Skin Lit, Skin Dim)> Resolved
        => from basis in Named(() => Basis.IfNone(static () => SkinDefinition.Default))
           from changes in Named(() => Skin(basis.Duplicate()).Strict())
           from host in SkinEdit.Apply(basis, changes)
           from lit in Rendered(host, PropertyId.Lit)
           from dim in Rendered(host, PropertyId.Dim)
           select (host, lit, dim);

    private Fin<T> Named<T>(Func<T> action) => Try.lift(action).Run().MapFail(error => Fault.Of(RhinoReason.Invalid, Name, inner: error));

    private Fin<Skin> Rendered(SkinDefinition host, PropertyId mode) => Try.lift(() => host.ToSkin(mode)).Run().MapFail(error => Fault.Of(RhinoReason.Invalid, (Name, mode), inner: error));

    private static readonly ConditionalWeakTable<Canvas, Preference<(Skin? Lit, Skin? Dim)>> s_canvas = new();
    private static readonly ConditionalWeakTable<Document, Preference<Option<Guises>>> s_document = new();

    public IO<Unit> Scoped(Canvas canvas)
        => (from skins in IO.lift(() => Resolved)
            from held in s_canvas.GetValue(canvas, static target => Preference.Of(
                IO.lift(() => (ReferenceEquals(target.SkinLit, SkinServer.Lit) ? null : target.SkinLit, ReferenceEquals(target.SkinDim, SkinServer.Dim) ? null : target.SkinDim)),
                chosen => IO.lift(() => {
                    (target.SkinLit, target.SkinDim) = chosen;
                    Optional(target.Document).Iter(static document => toSeq(document.Objects.PrimaryAndSecondary).Iter(static item => item.Attributes.InvalidateLayout()));
                    target.ScheduleRedraw();
                }))).Held((skins.Lit, skins.Dim))
            from styled in Preview.Traverse(style => FollowPreview(canvas, style)).As()
            select unit).OnMainThread;

    public IO<Unit> ScopedPreview(Document document)
        => Preview.Traverse(style => HeldPreview(document, style)).As().Map(unit).OnMainThread;

    private static IO<Unit> HeldPreview(Document document, Func<Guises, Guises> style) {
        Preference<Option<Guises>> preference = s_document.GetValue(document, static target => Preference.Of(IO.lift(() => Optional(target.Display.Guises)),
            chosen => IO.lift(() => {
                target.Display.Guises = chosen.ValueUnsafe();
                target.Display.UpdateDisplay();
            })));
        return preference.Read.Bind(prior => preference.Held(Some(style(prior.IfNone(() => Defaults.UserDefault)))));
    }

    private static IO<Unit> FollowPreview(Canvas canvas, Func<Guises, Guises> style)
        => from scope in IO.env
           from slot in IO.lift(static () => Ref(Option<Owned<Unit>>.None))
           let attach = Scopes.Clear(slot) >> IO.lift(() => Optional(canvas.Document)).Bind(
               document => document.Traverse(target => Scopes.Replace(slot, HeldPreview(target, style))).As().Map(unit))
           from released in Scopes.Released(Scopes.Clear(slot))
           from changed in Signal(handler => canvas.DocumentChanged += handler, handler => canvas.DocumentChanged -= handler)
               .Within(_ => attach.Scoped(Some(scope)))
           from current in attach
           select unit;

    // --- [INSTALLATION]

    public IO<Unit> Install
        => (from valid in IO.lift(() => Fault.Unless(SkinServer.IsValidName(Name), RhinoReason.Invalid, Name))
            from skins in IO.lift(() => Resolved)
            from sandbox in IO.lift(static () => Settings.SandBox)
            from installed in unless(sandbox, Installed(skins.Definition, skins.Lit)).As()
            from released in Scopes.Released(Released)
            from followed in SkinSelectionChanged.Within(_ => Synchronised, Delivery.Posted)
            from current in Synchronised
            select unit).OnMainThread;

    private IO<Unit> Installed(SkinDefinition definition, Skin lit)
        => from plugIn in IO.lift(static () => Session.PlugIn)
           from assembly in IO.lift(static () => Session.Assembly)
           from node in IO.lift(static () => SettingsNode.Current)
           let stamps = new PreferenceSource.Node(node.Child(nameof(GrasshopperTheme)), Hidden: true)
           from palette in IO.lift(() => Try.lift(() => {
               NamedPalette bindings = new(toSeq(definition.BoundProperties).Choose(id => definition[id] switch {
                   { IsInherited: false, Kind: PropertyType.Colour } binding => Some(new NamedColour(
                       SkinProperties.ToToken(id), binding.Value.ToEto(), source: Name)),
                   _ => None,
               }));
               NamedPalette supplied = new(Swatches);
               return Collisions.Match(
                   Left: behaviour => NamedPalette.Merge(behaviour, bindings, supplied),
                   Right: merge => NamedPalette.Merge(merge, bindings, supplied));
           }).Run().MapFail(error => Fault.Of(RhinoReason.Invalid, (Name, Collisions), inner: error)))
           let chapters = toSeq(ObjectProxies.Proxies.Where(proxy => proxy.Type.Assembly == assembly)
               .Select(static proxy => proxy.Nomen.Chapter).Distinct(StringComparer.Ordinal)).Strict()
           let tint = lit.Shades[ShadeKind.NormalSelected].Apex.ToHex(includeAlpha: false)
           let rules = new NamedRules(Name + NamedRules.Extension, Rules.Empty.Add([Rule.CreateCiteRule(NamedRules.DefaultRules),
               .. chapters.Map(chapter => Rule.CreateTintRule(Selector.FromChapter(chapter), tint)), .. Tabs]))
           from described in IO.lift(() => {
               if (Basis.IsNone || string.IsNullOrEmpty(definition.Author)) definition.Author = plugIn.Name;
               if (Basis.IsNone || string.IsNullOrEmpty(definition.Description))
                   definition.Description = string.IsNullOrEmpty(plugIn.Description) ? plugIn.Name : plugIn.Description;
           })
           let skinText = Encoding.UTF8.GetBytes(definition.ToText())
           from folder in IO.lift(static () => Grasshopper2.UI.Editor.Instance?.Tabs.SettingsFolder ?? new SettingsFolder("ComponentTabs"))
           from citations in unless(chapters.IsEmpty && Tabs.IsEmpty, IO.lift(() => Citations(folder, rules.Name, rules.Rules, []))).As()
           from prepared in Preview.Traverse(style => IO.lift(() => {
               Guises guises = style(Defaults.GrasshopperDefault);
               return (Guises: guises, Bytes: GrasshopperIO.IO.WriteStorableToByteArray(guises, "Value"));
           })).As()
           from styled in prepared.Traverse(preview => Refreshed(stamps, PreviewPath, bytes => bytes.AsSpan().SequenceEqual(preview.Bytes),
               IO.lift(() => GrasshopperIO.IO.WriteStorableToFile(preview.Guises, PreviewPath)))).As()
           let swatches = Path.Combine(Folders.ResourceFolder(ResourceFolder.Colours), Name + ".ghdic")
           let paletteRows = PaletteRows(palette)
           from coloured in Refreshed(stamps, swatches, bytes => paletteRows.SequenceEqual(PaletteRows(NamedPalette.ReadFromStrings(
               Encoding.UTF8.GetString(bytes).Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries))), StringComparer.Ordinal),
               IO.lift(() => NamedPalette.WriteToFile(swatches, palette)))
           from tinted in unless(chapters.IsEmpty && Tabs.IsEmpty, Refreshed(stamps, Path.Combine(folder.Folder, rules.Name),
               bytes => string.Equals(Encoding.UTF8.GetString(bytes), rules.ToString(), StringComparison.Ordinal),
               IO.lift(() => Fault.Unless(rules.Store(folder), RhinoReason.Declined, rules.Name)))).As()
           from skin in Refreshed(stamps, SkinServer.PathOf(Name), bytes => bytes.AsSpan().SequenceEqual(skinText), IO.lift(() => SkinServer.Save(Name, definition)))
           select unit;

    private static IEnumerable<string> PaletteRows(NamedPalette palette)
        => palette.Colours.Select(static colour => colour.ToString()).Order(StringComparer.Ordinal);

    private static Fin<Unit> Citations(SettingsFolder folder, string name, Rules rules, Seq<string> parents)
        => parents.Exists(parent => StringComparer.OrdinalIgnoreCase.Equals(parent, name))
            ? Fault.Of(RhinoReason.Invalid, string.Join(" → ", parents.Add(name)))
            : toSeq(rules.All).Filter(static rule => rule.Kind == RuleKind.Cite)
                .Filter(static rule => !StringComparer.OrdinalIgnoreCase.Equals(rule.Argument, NamedRules.DefaultRules))
                .FoldM(unit, (_, rule) => Try.lift(() => NamedRules.Load(folder, rule.Argument).Rules).Run()
                    .Bind(cited => Citations(folder, rule.Argument, cited, parents.Add(name)))).As();

    private string PreviewPath => Path.Combine(Folders.DisplayStylesFolder, Name + ".ghstyle");

    private static IO<Unit> Refreshed(PreferenceSource.Node stamps, string path, Func<byte[], bool> same, IO<Unit> write) {
        Preference<Option<string>> stamp = Preference.Stored<string>(stamps, new Key.Named(Path.GetFileName(path)));
        IO<byte[]> read = IO.lift(() => File.ReadAllBytes(path));
        static string Digest(byte[] bytes) => Convert.ToHexString(SHA256.HashData(bytes));
        return from prior in stamp.Read
               from present in read.Map(static bytes => Some(bytes)).Catch(
                   static error => error.HasException<FileNotFoundException>() || error.HasException<DirectoryNotFoundException>(),
                   static _ => IO.pure(Option<byte[]>.None))
               let digest = present.Map(Digest)
               from saved in (present, prior) switch {
                   ({ IsSome: true }, _) when digest != prior || present.Exists(same) => unitIO,
                   _ => IO.lift(() => new FileInfo(path).Directory?.Create())
                       >> write >> read.Bind(bytes => stamp.Write(Some(Digest(bytes)))),
               }
               select unit;
    }

    // --- [APPLICATION]

    private static readonly Preference<string> s_selection = GrasshopperPreferences.Setting(Settings.CanvasSkin);
    private static readonly HostEvent<Unit> SkinSelectionChanged =
        HostEvent.Of<EventArgs>(static handler => Settings.CanvasSkin.Changed += handler, static handler => Settings.CanvasSkin.Changed -= handler).Signal();
    private static readonly Ref<Option<(GrasshopperTheme Theme, IO<Unit> Restore)>> s_applied = Ref(Option<(GrasshopperTheme, IO<Unit>)>.None);
    private static readonly Preference<Option<Guises>> s_preview = Preference.Of(
        IO.lift(static () => Optional(Defaults.UserDefault).Filter(static guises => !ReferenceEquals(guises, Defaults.GrasshopperDefault))),
        static held => IO.lift(() => ignore(Defaults.UserDefault = held.ValueUnsafe())));

    public Preference<bool> Active
        => Preference.Of(
            IO.lift(() => SkinServer.IsValidName(Name) && SkinServer.IsCurrent(Name)).OnMainThread,
            active => (active ? Selected : Released >> WhileCurrent(s_selection.Write(Settings.CanvasSkin.Default))).OnMainThread,
            Some(SkinSelectionChanged));

    private IO<Unit> Selected
        => from valid in IO.lift(() => Fault.Unless(SkinServer.IsValidName(Name), RhinoReason.Invalid, Name))
           from stored in IO.lift(() => Fault.Unless(SkinServer.Exists(Name), RhinoReason.Missing, Name))
           from undo in s_selection.Swap(Name)
           from applied in Applied(WhileCurrent(undo)).Catch(error => WhileCurrent(undo) >> IO.fail<Unit>(error))
           select unit;

    private IO<Unit> Synchronised
        => IO.lift(() => SkinServer.IsCurrent(Name)).Bind(selected => selected ? Applied(unitIO) : Released).OnMainThread;

    private IO<Unit> Applied(IO<Unit> reset)
        => s_applied.ValueIO.Bind(current => current.Exists(held => ReferenceEquals(held.Theme, this)) ? unitIO :
            from released in s_applied.Exchange(static _ => None).Bind(static held => held.Match(static value => value.Restore, static () => unitIO))
            from preview in IO.lift(() => RhinoDoc.ActiveDoc is null ? None : Preview.Map(style => File.Exists(PreviewPath)
                ? GrasshopperIO.IO.ReadStorableFromFile<Guises>(PreviewPath)
                : style(Defaults.GrasshopperDefault)))
            from restore in Preference.Swap([
                .. preview.Map(guises => s_preview.Swap(Some(guises)).Map(undo =>
                    s_preview.Read.Bind(held => when(held.Exists(installed => ReferenceEquals(installed, guises)), undo).As()))).ToSeq(),
                .. Overrides])
            from selected in IO.lift(() => SkinServer.IsCurrent(Name))
            from held in selected ? s_applied.Exchange(_ => Some((this, restore.Ensuring(reset)))).Map(unit) : restore
            select unit);

    private IO<Unit> WhileCurrent(IO<Unit> action) => IO.lift(() => SkinServer.IsCurrent(Name)).Bind(current => when(current, action).As());

    private IO<Unit> Released
        => s_applied.Exchange(held => held.Exists(value => ReferenceEquals(value.Theme, this)) ? None : held)
            .Bind(held => held.Filter(value => ReferenceEquals(value.Theme, this)).Match(static value => value.Restore, static () => unitIO)).OnMainThread;

    // --- [SIGNALS]

    internal static HostEvent<Unit> AppearanceChanged { get; } =
        Signal(static handler => SkinServer.CurrentChanged += handler, static handler => SkinServer.CurrentChanged -= handler)
        + Signal(static handler => Layout.LayoutConstantsChanged += handler, static handler => Layout.LayoutConstantsChanged -= handler)
        + Signal(static handler => Settings.CanvasDarkModeChanged += handler, static handler => Settings.CanvasDarkModeChanged -= handler)
        + Monoid.combine(Seq<Settings.Setting>(Settings.Animations, Settings.TypefaceSans, Settings.TypefaceSerif, Settings.TypefaceMono, Settings.TypefaceScript)
            .Map(static setting => HostEvent.Of<EventArgs>(handler => setting.Changed += handler, handler => setting.Changed -= handler).Signal()));

    public static HostEvent<Skin> Changed { get; } = new(nameof(SkinServer.CurrentSkin),
        deliver => AppearanceChanged.Subscribe(_ => deliver(SkinServer.CurrentSkin)) >> IO.lift(() => deliver(SkinServer.CurrentSkin)));

    private static HostEvent<Unit> Signal(Action<EventHandler> add, Action<EventHandler> remove)
        => HostEvent.Of<EventHandler, EventArgs>(add, remove, static react => (_, args) => react(args)).Signal();
}
