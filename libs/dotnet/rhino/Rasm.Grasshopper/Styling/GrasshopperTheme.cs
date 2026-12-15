using System.Security.Cryptography;
using System.Text;
using Eto.Drawing;
using Grasshopper2;
using Grasshopper2.Display;
using Grasshopper2.Eto.Drawing;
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
using Rasm.UI.Eto.Styling;
using Rhino;
using Wacton.Unicolour;

namespace Rasm.Grasshopper.Styling;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record GrasshopperTheme(string Name) {

    // --- [DECLARATIONS]

    public Func<PropertyId, Option<SkinRule>> Skin { get; init; } = static _ => None;
    public Option<Func<Guises, Guises>> Preview { get; init; }
    public Seq<NamedColour> Swatches { get; init; }
    public PaletteMergeBehaviour Collisions { get; init; } = PaletteMergeBehaviour.Throw;
    public Seq<Rule> Tabs { get; init; }
    public Seq<IO<IO<Unit>>> Overrides { get; init; }

    // --- [DEFINITIONS]

    public Fin<SkinDefinition> Definition
        => from host in Try.lift(static () => SkinDefinition.Default.Duplicate()).Run()
           let chosen = toSeq(SkinProperties.All).Choose(id => Skin(id).Bind(rule => rule.Bound(id, host)).Map(binding => (Id: id, Binding: binding))).Strict()
           from bound in Try.lift(() => chosen.Iter(row => ignore(host.Unbind(row.Id)))).Run()
               .Bind(_ => chosen.Traverse(row => Try.lift(() => host.Bind(row.Id, row.Binding)).Run()
                   .MapFail(error => Fault.Of(RhinoReason.Invalid, SkinProperties.ToToken(row.Id), inner: error))).As())
           from resolved in Try.lift(() => host.ToSkin(PropertyId.Lit)).Run().MapFail(error => Fault.Of(RhinoReason.Invalid, Name, inner: error))
           select host;

    // --- [INSTALLATION]

    public IO<Unit> Install
        => from installed in unless(Settings.SandBox,
               from plugIn in IO.lift(static () => Session.PlugIn)
               from definition in IO.lift(() => Definition)
               from described in IO.lift(() => (definition.Author, definition.Description) = (plugIn.Name, Optional(plugIn.Description).Filter(static text => text.Length > 0).IfNone(plugIn.Name)))
               let skinText = Encoding.UTF8.GetBytes(definition.ToText())
               from skin in Refreshed(SkinServer.PathOf(Name), bytes => bytes.AsSpan().SequenceEqual(skinText), IO.lift(() => SkinServer.Save(Name, definition)))
               from styled in Preview.Map(static preview => preview(Defaults.GrasshopperDefault)).Traverse(Styled).As()
               from palette in IO.lift(() => Try.lift(() => NamedPalette.Merge(
                       Collisions,
                       new NamedPalette(toSeq(definition.BoundProperties)
                           .Filter(id => SkinProperties.KindOf(id) is PropertyType.Colour && !definition[id].IsInherited)
                           .Map(id => new NamedColour($"{SkinProperties.Mode(id)} {SkinPropertyText.Title(id)}", definition.Resolve(id).ToEto(), source: Name))),
                       new NamedPalette(Swatches))).Run()
                   .MapFail(error => Fault.Of(RhinoReason.Invalid, Collisions, inner: error)))
               let swatches = Path.Combine(Folders.ResourceFolder(ResourceFolder.Colours), Name + ".ghdic")
               from coloured in Refreshed(swatches, bytes => Facts(NamedPalette.ReadFromStrings(Encoding.UTF8.GetString(bytes).Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries))) == Facts(palette),
                   IO.lift(() => NamedPalette.WriteToFile(swatches, palette)))
               from tabs in IO.lift(static () => new SettingsFolder("ComponentTabs"))
               from assembly in IO.lift(static () => Session.Assembly)
               let tint = definition.Resolve(SkinProperties.WithMode(PropertyId.Shade | PropertyId.Apex | PropertyId.Selected, PropertyId.Lit)).ToEto().ToHex(includeAlpha: false)
               let chapters = toSeq(ObjectProxies.Proxies.Where(proxy => proxy.Type.Assembly == assembly).Select(static proxy => proxy.Nomen.Chapter).Distinct(StringComparer.Ordinal))
               let rules = new NamedRules(Name + NamedRules.Extension, Rules.Empty.Add([Rule.CreateCiteRule(NamedRules.DefaultRules), .. chapters.Map(chapter => Rule.CreateTintRule(Selector.FromChapter(chapter), tint)), .. Tabs]))
               let rulesText = Encoding.UTF8.GetBytes(rules.Rules.ToString())
               from tinted in when(!(chapters.IsEmpty && Tabs.IsEmpty), Refreshed(tabs.Folder + rules.Name, bytes => bytes.AsSpan().SequenceEqual(rulesText),
                   IO.lift(() => Fault.Unless(rules.Store(tabs), RhinoReason.Declined, rules.Name)))).As()
               select unit).As()
           let synced = IO.lift(() => SkinServer.IsCurrent(Name)).Bind(Active.Write)
           from current in synced
           from followed in GrasshopperPreferences.Setting(Settings.CanvasSkin).Changed(_ => synced)
           select unit;

    private IO<Unit> Styled(Guises guises) {
        string path = Path.Combine(Folders.DisplayStylesFolder, Name + ".ghstyle");
        byte[] content = GrasshopperIO.IO.WriteStorableToByteArray(guises, "Value");
        return Refreshed(path, bytes => bytes.AsSpan().SequenceEqual(content), IO.lift(() => GrasshopperIO.IO.WriteStorableToFile(guises, path)));
    }

    private static Seq<(string Name, Color Colour, Seq<string> Alternates, Seq<string> Adjectives, ColourImportance Importance, string Source, string Footnote)> Facts(NamedPalette palette)
        => toSeq(palette.Colours).Map(static colour => (colour.Name, colour.Colour, toSeq(colour.Alternates).Strict(), toSeq(colour.Adjectives).Strict(), colour.Importance, colour.Source, colour.Footnote)).Strict();

    private static IO<Unit> Refreshed(string path, Func<byte[], bool> same, IO<Unit> write)
        => from node in IO.lift(static () => SettingsNode.Current)
           let stamp = Preference.Stored<string>(new PreferenceSource.Node(node.Child(nameof(GrasshopperTheme)), Hidden: true), new Key.Named(Path.GetFileName(path)))
           from prior in stamp.Read
           from present in IO.lift(() => Some(File.ReadAllBytes(path))).Catch(
               static error => error.HasException<FileNotFoundException>() || error.HasException<DirectoryNotFoundException>(),
               static _ => IO.pure(Option<byte[]>.None))
           let kept = present.Exists(same)
           let owned = kept || present.ForAll(bytes => prior.Exists(held => string.Equals(Stamped(bytes), held, StringComparison.Ordinal)))
           from written in when(owned && !kept, write).As()
           from stamped in when(owned, IO.lift(() => File.ReadAllBytes(path)).Bind(bytes => stamp.Write(Some(Stamped(bytes))))).As()
           select unit;

    private static string Stamped(byte[] bytes) => Convert.ToHexString(SHA256.HashData(bytes));

    // --- [APPLICATION]

    private static readonly AtomHashMap<string, IO<Unit>> s_applied = AtomHashMap<string, IO<Unit>>();

    private static readonly Preference<Option<Guises>> s_preview = Preference.Of(
        IO.lift(static () => Optional(Defaults.UserDefault).Filter(static guises => !ReferenceEquals(guises, Defaults.GrasshopperDefault))),
        static held => IO.lift(() => ignore(Defaults.UserDefault = held.IfNone(Defaults.GrasshopperDefault))));

    public Preference<bool> Active
        => Preference.Of(
            IO.lift(() => s_applied.Find(Name).IsSome),
            active => IO.lift(() => s_applied.Find(Name)).Bind(held => held.Match(
                Some: restore => when(!active, IO.lift(() => s_applied.Remove(Name))
                    .Bind(_ => restore)
                    .Bind(_ => IO.lift(() => SkinServer.IsCurrent(Name)))
                    .Bind(static current => when(current, GrasshopperPreferences.Setting(Settings.CanvasSkin).Write(Settings.CanvasSkin.Default)).As())).As(),
                None: () => when(active, IO.lift(() => s_applied.Add(Name, unitIO))
                    .Bind(_ => Applied)
                    .Bind(inverse => IO.lift(() => s_applied.SetItem(Name, inverse)))
                    .Map(static _ => unit)
                    .Catch(error => IO.lift(() => s_applied.Remove(Name)).Bind(_ => IO.fail<Unit>(error)))
                    .As()).As())),
            Some(HostEvent.Of(GrasshopperPreferences.Setting(Settings.CanvasSkin).State.Changed)));

    private IO<IO<Unit>> Applied
        => from installed in IO.lift(() => Fault.Unless(SkinServer.Exists(Name), RhinoReason.Missing, Name))
           from document in IO.lift(static () => Optional(RhinoDoc.ActiveDoc))
           from restore in Preference.Swap([
               GrasshopperPreferences.Setting(Settings.CanvasSkin).Swap(Name).Map(restore => IO.lift(() => SkinServer.IsCurrent(Name)).Bind(current => when(current, restore).As())),
               .. document.Bind(_ => Preview).Map(static preview => s_preview.Swap(Some(preview(Defaults.GrasshopperDefault)))).ToSeq(),
               .. Overrides])
           select restore;

    internal IO<Unit> Scoped(Canvas canvas)
        => IO.lift(() => Definition).Bind(definition => Products.Changed<(Skin? Lit, Skin? Dim)>(
            () => (ReferenceEquals(canvas.SkinLit, SkinServer.Lit) ? null : canvas.SkinLit, ReferenceEquals(canvas.SkinDim, SkinServer.Dim) ? null : canvas.SkinDim),
            skins => {
                (canvas.SkinLit, canvas.SkinDim) = skins;
                canvas.Invalidate();
            },
            (definition.ToSkin(PropertyId.Lit), definition.ToSkin(PropertyId.Dim))));

    // --- [SIGNALS]

    public static HostEvent<Skin> Changed { get; } = new(
        nameof(SkinServer.CurrentSkin),
        deliver => IO.lift(() => deliver(SkinServer.CurrentSkin)).Bind(_ => Monoid.combine(Seq(
                HostEvent.Of<EventHandler, EventArgs>(static handler => SkinServer.CurrentChanged += handler, static handler => SkinServer.CurrentChanged -= handler, static react => (_, args) => react(args)).Signal,
                HostEvent.Of<EventHandler, EventArgs>(static handler => Layout.LayoutConstantsChanged += handler, static handler => Layout.LayoutConstantsChanged -= handler, static react => (_, args) => react(args)).Signal,
                HostEvent.Of<EventHandler, EventArgs>(static handler => Settings.DarkModeChanged += handler, static handler => Settings.DarkModeChanged -= handler, static react => (_, args) => react(args)).Signal)
            + Seq<Settings.Setting>(Settings.Animations, Settings.TypefaceSans, Settings.TypefaceSerif, Settings.TypefaceMono, Settings.TypefaceScript)
                .Map(static setting => HostEvent.Of<EventArgs>(handler => setting.Changed += handler, handler => setting.Changed -= handler).Signal))
            .Subscribe(_ => deliver(SkinServer.CurrentSkin))));
}

public closed record SkinRule {

    // --- [CASES]

    public sealed record Literal(Binding Value) : SkinRule;

    public sealed record Inherit(PropertyId From, params Seq<Modifier> Changes) : SkinRule;

    public sealed record Tinted(Unicolour Neutral, Unicolour Accent) : SkinRule;

    // --- [BINDING]

    internal Option<Binding> Bound(PropertyId id, SkinDefinition host)
        => this switch {
            Literal { Value: var value } => Some(value),
            Inherit { From: var from, Changes: var changes } => Some(Binding.Inherit(from, [.. changes])),
            Tinted { Neutral: var neutral, Accent: var accent } => (SkinProperties.Family(id), SkinProperties.Variant(id).HasFlag(PropertyId.Tentative)) switch {
                (PropertyId.Messaging or PropertyId.Icons, _) or (_, true) => None,
                _ => Optional(host[id])
                    .Filter(static binding => !binding.IsInherited && binding.Kind is PropertyType.Colour)
                    .Map(_ => Binding.Literal(SkinValue.From(Colored(new ColorModifier.Tint(neutral, accent).Of(EtoAppearance.Tone(host.Resolve(id).ToEto())))))),
            },
        };

    private static Color Colored(Unicolour color) {
        Rgb255 rgb = color.MapToRgbGamut().Rgb.Byte255;
        return Color.FromArgb(rgb.R, rgb.G, rgb.B, color.Alpha.A255);
    }
}
