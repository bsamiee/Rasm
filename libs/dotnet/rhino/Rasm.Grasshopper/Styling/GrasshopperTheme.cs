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
using Rasm.Editing;
using Rasm.Grasshopper.Canvases;
using Rasm.Grasshopper.Parameters;
using Rasm.Grasshopper.PlugIns;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Traversals;
using Rhino;
using Wacton.Unicolour;

namespace Rasm.Grasshopper.Styling;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record GrasshopperTheme(string Name) {
    private static readonly ConditionalWeakTable<Canvas, Preference<(Skin? Lit, Skin? Dim)>> s_canvas = [];
    private static readonly ConditionalWeakTable<Document, Preference<Option<Guises>>> s_document = [];
    private static readonly Atom<Seq<GrasshopperTheme>> s_listed = Atom(Seq<GrasshopperTheme>());
    private static readonly HostEvent<Unit> s_skinSelectionChanged =
        HostEvent.Of<EventArgs>(static handler => Settings.CanvasSkin.Changed += handler, static handler => Settings.CanvasSkin.Changed -= handler).Signal();
    private static readonly Ref<Option<(GrasshopperTheme Theme, IO<Unit> Restore)>> s_applied = Ref(Option<(GrasshopperTheme, IO<Unit>)>.None);
    private static readonly Preference<Option<Guises>> s_preview = Preference.Of(
        IO.lift(static () => Optional(Defaults.UserDefault).Filter(static guises => !ReferenceEquals(guises, Defaults.GrasshopperDefault))),
        static held => when(IO.lift(static () => RhinoDoc.ActiveDoc is not null), IO.lift(() => ignore(Defaults.UserDefault = held.ValueUnsafe()))).As());

    public Option<SkinDefinition> Basis { get; init; }
    public Seq<Action<SkinDefinition>> Layers { get; init; }
    public Option<Func<Guises, Guises>> Preview { get; init; }
    public Seq<NamedColour> Swatches { get; init; }
    public Either<PaletteMergeBehaviour, NamedPalette.MergeDelegate> Collisions { get; init; } = PaletteMergeBehaviour.Throw;
    public Seq<Rule> Tabs { get; init; }
    public Seq<IO<IO<Unit>>> Overrides { get; init; }

    public static IO<Skin> CurrentSkin => IO.lift(CurrentCanvasSkin).OnMainThread;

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

    public static IO<Seq<GrasshopperTheme>> Listed => s_listed.ValueIO;

    private static Skin CurrentCanvasSkin() => Settings.CanvasDarkMode ? SkinServer.Dim : SkinServer.Lit;

    private static HostEvent<Unit> Signal(Action<EventHandler> add, Action<EventHandler> remove)
        => HostEvent.Of<EventHandler, EventArgs>(add, remove, static react => (_, args) => react(args)).Signal();

    // --- [DEFINITION]

    public static Fin<GrasshopperTheme> Parse(string name, string text)
        => Read(name, () => (SkinDefinition.Parse(text, out string[] diagnostics), diagnostics));

    public static Fin<GrasshopperTheme> Standard(string name)
        => Conversions.Required(SkinServer.StandardText(name), subject: name).Bind(text => Parse(name, text));

    public static IO<GrasshopperTheme> Stored(string name)
        => IO.lift(() =>
            from valid in Fault.Unless(SkinServer.IsValidName(name), RhinoReason.Invalid, name)
            from exists in Fault.Unless(SkinServer.Exists(name), RhinoReason.Missing, name)
            from theme in Read(name, () => (SkinServer.Load(name, out string[] diagnostics), diagnostics))
            select theme).OnMainThread;

    private static Fin<GrasshopperTheme> Read(string name, Func<(SkinDefinition Skin, string[] Diagnostics)> read)
        => from held in Try.lift(read).Run().MapFail(error => Fault.Of(RhinoReason.Invalid, name, inner: error))
           from clean in Fault.Unless(held.Diagnostics.Length is 0, RhinoReason.Invalid, toSeq(held.Diagnostics))
           let theme = new GrasshopperTheme(name) { Basis = Some(held.Skin) }
           from rendered in theme.Skins
           select theme;

    public Fin<SkinDefinition> Definition
        => Try.lift(() => {
            SkinDefinition skin = Basis.Match(Some: static held => held.Duplicate(), None: static () => SkinDefinition.Default);
            _ = Layers.Iter(edit => edit(skin));
            return skin;
        }).Run().MapFail(error => Fault.Of(RhinoReason.Invalid, Name, inner: error));

    public Fin<(Skin Lit, Skin Dim)> Skins
        => from definition in Definition
           from lit in Rendered(definition, PropertyId.Lit)
           from dim in Rendered(definition, PropertyId.Dim)
           select (lit, dim);

    private Fin<Skin> Rendered(SkinDefinition host, PropertyId mode) => Try.lift(() => host.ToSkin(mode)).Run().MapFail(error => Fault.Of(RhinoReason.Invalid, (Name, mode), inner: error));

    public GrasshopperTheme Compose(GrasshopperTheme overlay)
        => new(overlay.Name) {
            Basis = overlay.Basis || Basis,
            Layers = overlay.Basis.IsSome ? overlay.Layers : Layers + overlay.Layers,
            Preview = Preview.Bind(first => overlay.Preview.Map<Func<Guises, Guises>>(second => guises => second(first(guises)))) || overlay.Preview || Preview,
            Swatches = Swatches + overlay.Swatches,
            Collisions = overlay.Collisions,
            Tabs = Tabs + overlay.Tabs,
            Overrides = Overrides + overlay.Overrides,
        };

    // --- [SCOPES]

    public IO<Unit> Scoped(Canvas canvas)
        => (from skins in IO.lift(() => Skins)
            from held in s_canvas.GetValue(canvas, static target => Preference.Of(
                IO.lift(() => (ReferenceEquals(target.SkinLit, SkinServer.Lit) ? null : target.SkinLit, ReferenceEquals(target.SkinDim, SkinServer.Dim) ? null : target.SkinDim)),
                chosen => IO.lift(() => {
                    (target.SkinLit, target.SkinDim) = chosen;
                    Optional(target.Document).Iter(static document => toSeq(document.Objects.PrimaryAndSecondary).Iter(static item => item.Attributes.InvalidateLayout()));
                    CanvasAppearance.Notify(target);
                    target.ScheduleRedraw();
                }))).Held((skins.Lit, skins.Dim))
            from styled in Preview.Traverse(style => canvas.InDocument(document => HeldPreview(document, style))).As()
            select unit).OnMainThread;

    public IO<Unit> Scoped(Document document)
        => Preview.Traverse(style => HeldPreview(document, style)).As().Map(unit).OnMainThread;

    private static IO<Unit> HeldPreview(Document document, Func<Guises, Guises> style) {
        Preference<Option<Guises>> preference = s_document.GetValue(document, static target => Preference.Of(IO.lift(() => Optional(target.Display.Guises)),
            chosen => IO.lift(() => {
                target.Display.Guises = chosen.ValueUnsafe();
                target.Display.UpdateDisplay();
            })));
        return preference.Read.Bind(prior => preference.Held(Some(style(prior.IfNone(() => Defaults.UserDefault)))));
    }

    // --- [INSTALLATION]

    public IO<Unit> Install
        => (from valid in IO.lift(() => Fault.Unless(SkinServer.IsValidName(Name), RhinoReason.Invalid, Name))
            from definition in IO.lift(() => Definition)
            from lit in IO.lift(() => Rendered(definition, PropertyId.Lit))
            from dim in IO.lift(() => Rendered(definition, PropertyId.Dim))
            from sandbox in IO.lift(static () => Settings.SandBox)
            from installed in unless(sandbox, Installed(definition, lit)).As()
            from listed in Scopes.Acquired(
                s_listed.SwapIO(held => held.Add(this)),
                _ => s_listed.SwapIO(held => held.Filter(item => !ReferenceEquals(item, this))).Map(unit))
            from released in Scopes.Released(Release(theme => ReferenceEquals(theme, this)))
            from followed in s_skinSelectionChanged.Within(_ => Synchronised, Delivery.Posted)
            from current in Synchronised
            select unit).OnMainThread;

    public Preference<bool> Active
        => Preference.Of(
            IO.lift(() => SkinServer.IsValidName(Name) && SkinServer.IsCurrent(Name)).OnMainThread,
            active => (active
                ? Selected
                : Release(theme => ReferenceEquals(theme, this) || StringComparer.OrdinalIgnoreCase.Equals(theme.Name, Name))
                    >> WhileCurrent(Settings.CanvasSkin.Preference.Write(Settings.CanvasSkin.Default))).OnMainThread,
            Some(s_skinSelectionChanged));

    private IO<Unit> Installed(SkinDefinition definition, Skin lit)
        => from plugIn in IO.lift(static () => Session.PlugIn)
           from assembly in IO.lift(static () => Session.Assembly)
           from node in IO.lift(static () => SettingsNode.Current)
           let stamps = node.Child(nameof(GrasshopperTheme)) with { Hidden = true }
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
           let folder = RibbonRules.Folder(Grasshopper2.UI.Editor.Instance?.Tabs)
           let hasRules = !chapters.IsEmpty || !Tabs.IsEmpty
           from citations in when(hasRules, IO.lift(() => RibbonRules.Expanded(folder, ObjectProxies.DefaultRules, rules.Rules, [rules.Name])).Map(unit)).As()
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
           from tinted in when(hasRules, Refreshed(stamps, Path.Combine(folder.Folder, rules.Name),
               bytes => string.Equals(Encoding.UTF8.GetString(bytes), rules.ToString(), StringComparison.Ordinal),
               IO.lift(() => Fault.Unless(rules.Store(folder), RhinoReason.Declined, rules.Name)))).As()
           from skin in Refreshed(stamps, SkinServer.PathOf(Name), bytes => bytes.AsSpan().SequenceEqual(skinText), IO.lift(() => SkinServer.Save(Name, definition)))
           select unit;

    private static IEnumerable<string> PaletteRows(NamedPalette palette)
        => palette.Colours.Select(static colour => colour.ToString()).Order(StringComparer.Ordinal);

    private string PreviewPath => Path.Combine(Folders.DisplayStylesFolder, Name + ".ghstyle");

    private static IO<Unit> Refreshed(SettingsNode stamps, string path, Func<byte[], bool> same, IO<Unit> write) {
        Preference<Option<string>> stamp = Preference.Stored<string>(stamps, new Key.Named(Path.GetFileName(path)));
        IO<byte[]> read = IO.liftAsync(env => File.ReadAllBytesAsync(path, env.Token));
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
           from undo in Settings.CanvasSkin.Preference.Swap(Name)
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SkinEdits {
    extension(SkinDefinition skin) {
        public void Set(PropertyId property, Unicolour color) => skin.Set(property, HostValues.ToColour(color));

        public Unit Recolour(Func<Unicolour, Unicolour> change, Func<PropertyId, bool>? include = null)
            => toSeq(skin.BoundProperties).Filter(id => include?.Invoke(id) ?? true)
                .Choose(id => skin[id] is { IsInherited: false, Kind: PropertyType.Colour } binding
                    ? Some((Property: id, Color: change(HostValues.ToUnicolour(binding.Value.Colour)))) : None)
                .Strict().Iter(row => skin.Set(row.Property, row.Color));

        public Unit Tint(Unicolour neutral, Unicolour accent)
            => skin.Recolour(new ColorModifier.Tint(neutral, accent).Of, static id =>
                SkinProperties.Family(id) is not (PropertyId.Messaging or PropertyId.Icons)
                && !SkinProperties.Variant(id).HasFlag(PropertyId.Tentative));

        public Unit CopyMode(PropertyId from, PropertyId to, Func<PropertyId, bool>? include = null)
            => Rebound(skin, toSeq(skin.BoundProperties).Filter(id => SkinProperties.Mode(id) == from && (include?.Invoke(id) ?? true))
                .Map(id => (SkinProperties.WithMode(id, to), Optional(skin[id]).Map(binding => Retargeted(binding, from, to)))).Strict());

        public Unit Merge(SkinDefinition basis, SkinDefinition changed)
            => Rebound(skin, toSeq(SkinProperties.All)
                .Filter(id => !string.Equals(basis[id]?.ToText(), changed[id]?.ToText(), StringComparison.Ordinal))
                .Map(id => (id, Optional(changed[id]))).Strict());
    }

    private static Unit Rebound(SkinDefinition skin, Seq<(PropertyId Property, Option<Binding> Binding)> rows) {
        _ = rows.Iter(row => ignore(skin.Unbind(row.Property)));
        return rows.Iter(row => row.Binding.Iter(binding => skin.Bind(row.Property, binding)));
    }

    private static Binding Retargeted(Binding binding, PropertyId from, PropertyId to) {
        PropertyId Moved(PropertyId id) => SkinProperties.Mode(id) == from ? SkinProperties.WithMode(id, to) : id;
        ColourOperand Operand(ColourOperand operand) => operand.IsReference ? ColourOperand.Reference(Moved(operand.Property)) : operand;
        Modifier Altered(Modifier modifier)
            => modifier switch {
                Modifier.Mix mix => new Modifier.Mix(Operand(mix.Operand), mix.Percent),
                Modifier.CopyHue copyHue => new Modifier.CopyHue(Operand(copyHue.Operand)),
                _ => modifier,
            };

        return binding switch {
            { IsInherited: true } => Binding.Inherit(Moved(binding.Source), [.. binding.Modifiers.Select(Altered)]),
            { Kind: PropertyType.Filter } => Binding.Literal(SkinValue.From([.. (binding.Value.Filter ?? []).Select(Altered)])),
            _ => binding,
        };
    }
}
