using System.Collections.Generic;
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
using Rasm.Grasshopper.Canvases;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Presentation.Editing;
using Rhino;

namespace Rasm.Grasshopper.Styling;

public sealed record GrasshopperTheme(string Name) {
    private static readonly ConditionalWeakTable<Canvas, Preference<(Skin? Lit, Skin? Dim)>> s_canvas = new();
    private static readonly ConditionalWeakTable<Document, Preference<Option<Guises>>> s_document = new();
    private static readonly Atom<Seq<GrasshopperTheme>> s_listed = Atom(Seq<GrasshopperTheme>());
    private static readonly Preference<string> s_selection = GrasshopperPreferences.Setting(Settings.CanvasSkin);
    private static readonly HostEvent<Unit> SkinSelectionChanged =
        HostEvent.Of<EventArgs>(static handler => Settings.CanvasSkin.Changed += handler, static handler => Settings.CanvasSkin.Changed -= handler).Signal();
    private static readonly Ref<Option<(GrasshopperTheme Theme, IO<Unit> Restore)>> s_applied = Ref(Option<(GrasshopperTheme, IO<Unit>)>.None);
    private static readonly Preference<Option<Guises>> s_preview = Preference.Of(
        IO.lift(static () => Optional(Defaults.UserDefault).Filter(static guises => !ReferenceEquals(guises, Defaults.GrasshopperDefault))),
        static held => when(IO.lift(static () => RhinoDoc.ActiveDoc is not null), IO.lift(() => ignore(Defaults.UserDefault = held.ValueUnsafe()))).As());

    public Option<SkinDefinition> Basis { get; init; }
    public Func<SkinDefinition, Seq<SkinEdit>> Skin { get; init; } = static _ => [];
    public Option<Func<Guises, Guises>> Preview { get; init; }
    public Seq<NamedColour> Swatches { get; init; }
    public Either<PaletteMergeBehaviour, NamedPalette.MergeDelegate> Collisions { get; init; } = PaletteMergeBehaviour.Throw;
    public Seq<Rule> Tabs { get; init; }
    public Seq<IO<IO<Unit>>> Overrides { get; init; }

    public static Seq<string> StandardNames => toSeq(SkinServer.StandardNames()).Strict();

    public static IO<Seq<string>> Names => IO.lift(static () => toSeq(SkinServer.Names()).Strict()).OnMainThread;

    public static IO<Skin> CurrentSkin => IO.lift(CurrentCanvasSkin).OnMainThread;

    public static Preference<string> Selection => s_selection;

    public static IO<Seq<GrasshopperTheme>> Listed => s_listed.ValueIO;

    public static Fin<GrasshopperTheme> Parse(string name, string text)
        => SkinEdit.Parse(text).Bind(basis => Validated(new(name) { Basis = Some(basis) }));

    public static Fin<GrasshopperTheme> Standard(string name)
        => SkinEdit.Standard(name).Bind(basis => Validated(new(name) { Basis = Some(basis) }));

    public static IO<GrasshopperTheme> Stored(string name)
        => IO.lift(() =>
            from valid in Fault.Unless(SkinServer.IsValidName(name), RhinoReason.Invalid, name)
            from exists in Fault.Unless(SkinServer.Exists(name), RhinoReason.Missing, name)
            from loaded in Try.lift(() => (Skin: SkinServer.Load(name, out string[] diagnostics), Diagnostics: diagnostics)).Run()
                .MapFail(error => Fault.Of(RhinoReason.Invalid, name, inner: error))
            from clean in Fault.Unless(loaded.Diagnostics.Length is 0, RhinoReason.Invalid, toSeq(loaded.Diagnostics))
            from theme in Validated(new(name) { Basis = Some(loaded.Skin) })
            select theme).OnMainThread;

    public Fin<SkinDefinition> Definition => Resolved.Map(static skins => skins.Definition);

    public Fin<(Skin Lit, Skin Dim)> Skins => Resolved.Map(static skins => (skins.Lit, skins.Dim));

    public Fin<Skin> Compile(PropertyId mode)
        => mode switch {
            PropertyId.Lit => Resolved.Map(static skins => skins.Lit),
            PropertyId.Dim => Resolved.Map(static skins => skins.Dim),
            _ => Fault.Of(RhinoReason.Invalid, (Name, mode)),
        };

    public GrasshopperTheme Compose(GrasshopperTheme overlay)
        => new(overlay.Name) {
            Basis = overlay.Basis || Basis,
            Skin = overlay.Basis.IsSome
                ? overlay.Skin
                : basis => {
                    Seq<SkinEdit> first = Skin(basis);
                    return SkinEdit.Apply(basis, first).Match(
                        Succ: intermediate => first + overlay.Skin(intermediate),
                        Fail: _ => first);
                },
            Preview = (Preview, overlay.Preview) switch {
                ( { IsSome: true }, { IsSome: true }) => Preview.Bind(first => overlay.Preview.Map<Func<Guises, Guises>>(second => guises => second(first(guises)))),
                ( { IsSome: true }, { IsNone: true }) => Preview,
                _ => overlay.Preview,
            },
            Swatches = Swatches + overlay.Swatches,
            Collisions = overlay.Collisions,
            Tabs = Tabs + overlay.Tabs,
            Overrides = Overrides + overlay.Overrides,
        };

    public IO<Unit> Scoped(Canvas canvas)
        => (from skins in IO.lift(() => Resolved)
            from held in s_canvas.GetValue(canvas, static target => Preference.Of(
                IO.lift(() => (ReferenceEquals(target.SkinLit, SkinServer.Lit) ? null : target.SkinLit, ReferenceEquals(target.SkinDim, SkinServer.Dim) ? null : target.SkinDim)),
                chosen => IO.lift(() => {
                    (target.SkinLit, target.SkinDim) = chosen;
                    Optional(target.Document).Iter(static document => toSeq(document.Objects.PrimaryAndSecondary).Iter(static item => item.Attributes.InvalidateLayout()));
                    CanvasAppearance.Notify(target);
                    target.ScheduleRedraw();
                }))).Held((skins.Lit, skins.Dim))
            from styled in Preview.Traverse(style => CanvasEvents.InDocument(canvas, document => HeldPreview(document, style))).As()
            select unit).OnMainThread;

    public IO<Unit> ScopedPreview(Document document)
        => Preview.Traverse(style => HeldPreview(document, style)).As().Map(unit).OnMainThread;

    public IO<Unit> Install
        => (from valid in IO.lift(() => Fault.Unless(SkinServer.IsValidName(Name), RhinoReason.Invalid, Name))
            from skins in IO.lift(() => Resolved)
            from sandbox in IO.lift(static () => Settings.SandBox)
            from installed in unless(sandbox, Installed(skins.Definition, skins.Lit)).As()
            from listed in Scopes.Acquired(
                s_listed.SwapIO(held => held.Add(this)),
                _ => s_listed.SwapIO(held => held.Filter(item => !ReferenceEquals(item, this))).Map(unit))
            from released in Scopes.Released(Release(theme => ReferenceEquals(theme, this)))
            from followed in SkinSelectionChanged.Within(_ => Synchronised, Delivery.Posted)
            from current in Synchronised
            select unit).OnMainThread;

    public Preference<bool> Active
        => Preference.Of(
            IO.lift(() => SkinServer.IsValidName(Name) && SkinServer.IsCurrent(Name)).OnMainThread,
            active => (active
                ? Selected
                : Release(theme => ReferenceEquals(theme, this) || StringComparer.OrdinalIgnoreCase.Equals(theme.Name, Name))
                    >> WhileCurrent(s_selection.Write(Settings.CanvasSkin.Default))).OnMainThread,
            Some(SkinSelectionChanged));

    internal static HostEvent<Unit> AppearanceChanged { get; } = new(nameof(AppearanceChanged),
        deliver => IO.lift(static () => ignore(CurrentCanvasSkin())) >> (
            Signal(static handler => SkinServer.CurrentChanged += handler, static handler => SkinServer.CurrentChanged -= handler)
            + Signal(static handler => Layout.LayoutConstantsChanged += handler, static handler => Layout.LayoutConstantsChanged -= handler)
            + Signal(static handler => Settings.CanvasDarkModeChanged += handler, static handler => Settings.CanvasDarkModeChanged -= handler)
            + Signal(static handler => Settings.SandBoxChanged += handler, static handler => Settings.SandBoxChanged -= handler)
            + Monoid.combine(Seq<Settings.Setting>(Settings.Animations, Settings.TypefaceSans, Settings.TypefaceSerif, Settings.TypefaceMono, Settings.TypefaceScript)
                .Map(static setting => HostEvent.Of<EventArgs>(handler => setting.Changed += handler, handler => setting.Changed -= handler).Signal())))
            .Subscribe(deliver));

    public static HostEvent<Skin> Changed { get; } = new(nameof(CurrentSkin),
        deliver => AppearanceChanged.Subscribe(_ => deliver(CurrentCanvasSkin())) >> IO.lift(() => deliver(CurrentCanvasSkin())));

    private static Fin<GrasshopperTheme> Validated(GrasshopperTheme theme) => theme.Definition.Map(_ => theme);

    private static Skin CurrentCanvasSkin() => Settings.CanvasDarkMode ? SkinServer.Dim : SkinServer.Lit;

    private Fin<(SkinDefinition Definition, Skin Lit, Skin Dim)> Resolved
        => from basis in Named(() => Basis.IfNone(static () => SkinDefinition.Default))
           from changes in Named(() => Skin(basis.Duplicate()).Strict())
           from host in SkinEdit.Apply(basis, changes)
           from lit in Rendered(host, PropertyId.Lit)
           from dim in Rendered(host, PropertyId.Dim)
           select (host, lit, dim);

    private Fin<T> Named<T>(Func<T> action) => Try.lift(action).Run().MapFail(error => Fault.Of(RhinoReason.Invalid, Name, inner: error));

    private Fin<Skin> Rendered(SkinDefinition host, PropertyId mode) => Try.lift(() => host.ToSkin(mode)).Run().MapFail(error => Fault.Of(RhinoReason.Invalid, (Name, mode), inner: error));

    private static IO<Unit> HeldPreview(Document document, Func<Guises, Guises> style) {
        Preference<Option<Guises>> preference = s_document.GetValue(document, static target => Preference.Of(IO.lift(() => Optional(target.Display.Guises)),
            chosen => IO.lift(() => {
                target.Display.Guises = chosen.ValueUnsafe();
                target.Display.UpdateDisplay();
            })));
        return preference.Read.Bind(prior => preference.Held(Some(style(prior.IfNone(() => Defaults.UserDefault)))));
    }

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
               .Select(static proxy => proxy.Nomen.Chapter)
               .Where(static chapter => !string.IsNullOrWhiteSpace(chapter))
               .Distinct(StringComparer.Ordinal)).Strict()
           let tint = lit.Shades[ShadeKind.NormalSelected].Apex.ToHex(includeAlpha: false)
           let rules = new NamedRules(Name + NamedRules.Extension, Rules.Empty.Add([Rule.CreateCiteRule(NamedRules.DefaultRules),
               .. chapters.Map(chapter => Rule.CreateTintRule(Selector.FromChapter(chapter), tint)), .. Tabs]))
           from described in IO.lift(() => {
               definition.Author = Basis.IsNone || string.IsNullOrEmpty(definition.Author) ? plugIn.Name : definition.Author;
               definition.Description = Basis.IsNone || string.IsNullOrEmpty(definition.Description)
                   ? (string.IsNullOrEmpty(plugIn.Description) ? plugIn.Name : plugIn.Description)
                   : definition.Description;
           })
           let skinText = Encoding.UTF8.GetBytes(definition.ToText())
           from folder in IO.lift(static () => Optional(Grasshopper2.UI.Editor.Instance?.Tabs?.SettingsFolder).IfNone(static () => new SettingsFolder("ComponentTabs")))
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

    private static string RuleKey(string name)
        => name.EndsWith(NamedRules.Extension, StringComparison.OrdinalIgnoreCase)
            ? name[..^NamedRules.Extension.Length]
            : name;

    private static Fin<Unit> Citations(SettingsFolder folder, string name, Rules rules, Seq<string> parents)
        => parents.Exists(parent => StringComparer.OrdinalIgnoreCase.Equals(RuleKey(parent), RuleKey(name)))
            ? Fault.Of(RhinoReason.Invalid, string.Join(" → ", parents.Add(name)))
            : toSeq(rules.All).Filter(static rule => rule.Kind == RuleKind.Cite)
                .Filter(static rule => !StringComparer.OrdinalIgnoreCase.Equals(rule.Argument, NamedRules.DefaultRules)
                    && !StringComparer.OrdinalIgnoreCase.Equals(rule.Argument, NamedRules.NothingRules))
                .FoldM(unit, (_, rule) => Try.lift(() => NamedRules.Load(folder, rule.Argument).Rules).Run()
                    .Bind(cited => Citations(folder, rule.Argument, cited, parents.Add(name)))).As();

    private string PreviewPath => Path.Combine(Folders.DisplayStylesFolder, Name + ".ghstyle");

    private static IO<Unit> Refreshed(PreferenceSource.Node stamps, string path, Func<byte[], bool> same, IO<Unit> write) {
        Preference<Option<string>> stamp = Preference.Stored<string>(stamps, new Key.Named(Path.GetFileName(path)));
        IO<byte[]> read = IO.lift(() => File.ReadAllBytes(path));
        static string Digest(byte[] bytes) => Convert.ToHexString(SHA256.HashData(bytes));
        IO<Unit> save = IO.lift(() => Optional(Path.GetDirectoryName(path)).Filter(static dir => dir.Length > 0).Iter(static dir => ignore(Directory.CreateDirectory(dir))))
            >> write >> read.Bind(bytes => stamp.Write(Some(Digest(bytes))));
        return from prior in stamp.Read
               from present in read.Map(static bytes => Some(bytes)).Catch(
                   static error => error.HasException<FileNotFoundException>() || error.HasException<DirectoryNotFoundException>(),
                   static _ => IO.pure(Option<byte[]>.None))
               from saved in present.Match(
                   Some: bytes => Some(Digest(bytes)) != prior || Try.lift(() => same(bytes)).Run().IfFail(alternative: false) ? unitIO : save,
                   None: () => save)
               select unit;
    }

    private IO<Unit> Selected
        => from valid in IO.lift(() => Fault.Unless(SkinServer.IsValidName(Name), RhinoReason.Invalid, Name))
           from stored in IO.lift(() => Fault.Unless(SkinServer.Exists(Name), RhinoReason.Missing, Name))
           from undo in s_selection.Swap(Name)
           from applied in Applied(WhileCurrent(undo)).Catch(error => WhileCurrent(undo) >> IO.fail<Unit>(error))
           select unit;

    private IO<Unit> Synchronised
        => IO.lift(() => SkinServer.IsCurrent(Name)).Bind(selected => selected ? Applied(unitIO) : Release(theme => ReferenceEquals(theme, this))).OnMainThread;

    private IO<Unit> Applied(IO<Unit> reset)
        => s_applied.Exchange(current => current.Exists(held => ReferenceEquals(held.Theme, this)) ? current : None)
            .Bind(prior => prior.Exists(held => ReferenceEquals(held.Theme, this)) ? unitIO :
                from released in prior.Match(static value => value.Restore, static () => unitIO)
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

    private static IO<Unit> Release(Func<GrasshopperTheme, bool> match)
        => s_applied.Exchange(held => held.Exists(value => match(value.Theme)) ? None : held)
            .Bind(held => held.Filter(value => match(value.Theme)).Match(static value => value.Restore, static () => unitIO)).OnMainThread;

    private static HostEvent<Unit> Signal(Action<EventHandler> add, Action<EventHandler> remove)
        => HostEvent.Of<EventHandler, EventArgs>(add, remove, static react => (_, args) => react(args)).Signal();
}
