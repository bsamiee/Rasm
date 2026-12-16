using System.Collections.Concurrent;
using System.Security.Cryptography;
using System.Text;
using Eto.Drawing;
using Grasshopper2;
using Grasshopper2.Display;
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

    public Func<PropertyId, SkinDefinition, Option<Binding>> Skin { get; init; } = static (_, _) => None;
    public Option<Func<Guises, Guises>> Preview { get; init; }
    public Seq<NamedColour> Swatches { get; init; }
    public Either<PaletteMergeBehaviour, NamedPalette.MergeDelegate> Collisions { get; init; } = PaletteMergeBehaviour.Throw;
    public Seq<Rule> Tabs { get; init; }
    public Seq<IO<IO<Unit>>> Overrides { get; init; }

    // --- [DEFINITIONS]

    public Fin<SkinDefinition> Definition => Resolved.Map(static skins => skins.Definition);

    private Fin<(SkinDefinition Definition, Skin Lit, Skin Dim)> Resolved
        => from host in Try.lift(static () => SkinDefinition.Default).Run()
           from decisions in toSeq(SkinProperties.All).Traverse(id => Try.lift(() => Skin(id, host)).Run()
               .Map(binding => binding.Map(value => (Id: id, Binding: value)))
               .MapFail(error => Fault.Of(RhinoReason.Invalid, SkinProperties.ToToken(id), inner: error))).As()
           let chosen = decisions.Choose(static row => row).Strict()
           from cleared in Try.lift(() => chosen.Iter(row => ignore(host.Unbind(row.Id)))).Run()
           from bound in chosen.Traverse(row => Try.lift(() => host.Bind(row.Id, row.Binding)).Run()
               .MapFail(error => Fault.Of(RhinoReason.Invalid, SkinProperties.ToToken(row.Id), inner: error))).As()
           from lit in Rendered(host, PropertyId.Lit)
           from dim in Rendered(host, PropertyId.Dim)
           select (host, lit, dim);

    private Fin<Skin> Rendered(SkinDefinition host, PropertyId mode)
        => Try.lift(() => host.ToSkin(mode)).Run().MapFail(error => Fault.Of(RhinoReason.Invalid, (Name, mode), inner: error));

    internal IO<Unit> Scoped(Canvas canvas)
        => IO.lift(() => Resolved).Bind(skins => Scopes.Changed<(Skin? Lit, Skin? Dim)>(
            () => (ReferenceEquals(canvas.SkinLit, SkinServer.Lit) ? null : canvas.SkinLit, ReferenceEquals(canvas.SkinDim, SkinServer.Dim) ? null : canvas.SkinDim),
            chosen => {
                (canvas.SkinLit, canvas.SkinDim) = chosen;
                canvas.Invalidate();
            },
            (skins.Lit, skins.Dim)));

    // --- [INSTALLATION]

    public IO<Unit> Install
        => from valid in IO.lift(() => Fault.Unless(SkinServer.IsValidName(Name), RhinoReason.Invalid, Name))
           from sandbox in IO.lift(static () => Settings.SandBox)
           from installed in unless(sandbox, Installed).As()
           let active = Active
           let sync = IO.lift(() => SkinServer.IsCurrent(Name)).Bind(active.Write)
           from current in sync
           from followed in GrasshopperPreferences.Setting(Settings.CanvasSkin).Changed(_ => sync)
           select unit;

    private IO<Unit> Installed
        => from plugIn in IO.lift(static () => Session.PlugIn)
           from assembly in IO.lift(static () => Session.Assembly)
           from node in IO.lift(static () => SettingsNode.Current)
           let stamps = new PreferenceSource.Node(node.Child(nameof(GrasshopperTheme)), Hidden: true)
           from skins in IO.lift(() => Resolved)
           let definition = skins.Definition
           from palette in IO.lift(() => Try.lift(() => {
               NamedPalette bindings = new(toSeq(definition.BoundProperties).Choose(id => definition[id] switch {
                   { IsInherited: false, Kind: PropertyType.Colour } binding => Some(new NamedColour(
                       $"{SkinProperties.Mode(id)} {SkinPropertyText.Title(id)}", binding.Value.ToEto(), source: Name)),
                   _ => None,
               }));
               NamedPalette supplied = new(Swatches);
               return Collisions.Match(
                   Left: behaviour => NamedPalette.Merge(behaviour, bindings, supplied),
                   Right: merge => NamedPalette.Merge(merge, bindings, supplied));
           }).Run().MapFail(error => Fault.Of(RhinoReason.Invalid, (Name, Collisions), inner: error)))
           let chapters = toSeq(ObjectProxies.Proxies.Where(proxy => proxy.Type.Assembly == assembly)
               .Select(static proxy => proxy.Nomen.Chapter).Distinct(StringComparer.Ordinal)).Strict()
           let tint = skins.Lit.Shades[ShadeKind.NormalSelected].Apex.ToHex(includeAlpha: false)
           let rules = new NamedRules(Name + NamedRules.Extension, Rules.Empty.Add([Rule.CreateCiteRule(NamedRules.DefaultRules),
               .. chapters.Map(chapter => Rule.CreateTintRule(Selector.FromChapter(chapter), tint)), .. Tabs]))
           from described in IO.lift(() => {
               definition.Author = plugIn.Name;
               definition.Description = string.IsNullOrEmpty(plugIn.Description) ? plugIn.Name : plugIn.Description;
           })
           let skinText = Encoding.UTF8.GetBytes(definition.ToText())
           from skin in Refreshed(stamps, SkinServer.PathOf(Name), bytes => bytes.AsSpan().SequenceEqual(skinText), IO.lift(() => SkinServer.Save(Name, definition)))
           from styled in Preview.Traverse(preview => {
               string path = Path.Combine(Folders.DisplayStylesFolder, Name + ".ghstyle");
               Guises guises = preview(Defaults.GrasshopperDefault);
               byte[] content = GrasshopperIO.IO.WriteStorableToByteArray(guises, "Value");
               return Refreshed(stamps, path, bytes => bytes.AsSpan().SequenceEqual(content), IO.lift(() => GrasshopperIO.IO.WriteStorableToFile(guises, path)));
           }).As()
           let swatches = Path.Combine(Folders.ResourceFolder(ResourceFolder.Colours), Name + ".ghdic")
           from coloured in Refreshed(stamps, swatches, bytes => Same(palette, NamedPalette.ReadFromStrings(
               Encoding.UTF8.GetString(bytes).Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries))), IO.lift(() => NamedPalette.WriteToFile(swatches, palette)))
           from tinted in unless(chapters.IsEmpty && Tabs.IsEmpty, IO.lift(static () => new SettingsFolder("ComponentTabs")).Bind(folder => {
               byte[] text = Encoding.UTF8.GetBytes(rules.Rules.ToString());
               return Refreshed(stamps, Path.Combine(folder.Folder, rules.Name), bytes => bytes.AsSpan().SequenceEqual(text),
                   IO.lift(() => Fault.Unless(rules.Store(folder), RhinoReason.Declined, rules.Name)));
           })).As()
           select unit;

    private static bool Same(NamedPalette expected, NamedPalette saved)
        => expected.Count == saved.Count && expected.Colours.All(colour => saved.Find(colour.Name) is { } stored
            && colour.Importance == stored.Importance
            && string.Equals(colour.ToNamesString(), stored.ToNamesString(), StringComparison.Ordinal)
            && string.Equals(colour.ToAdjectivesString(), stored.ToAdjectivesString(), StringComparison.Ordinal)
            && (colour.Colour.Rb, colour.Colour.Gb, colour.Colour.Bb) == (stored.Colour.Rb, stored.Colour.Gb, stored.Colour.Bb)
            && SameText(colour.Source, stored.Source)
            && SameText(colour.Footnote?.Trim(), stored.Footnote?.Trim()));

    private static bool SameText(string? first, string? second) => (first, second) is (null or "", null or "") || string.Equals(first, second, StringComparison.Ordinal);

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
                   ({ IsSome: true }, { IsSome: true }) when digest != prior => unitIO,
                   _ when present.Exists(same) => digest == prior ? unitIO : stamp.Write(digest),
                   ({ IsSome: true }, { IsNone: true }) => unitIO,
                   _ => write.Bind(_ => read).Bind(bytes => stamp.Write(Some(Digest(bytes)))),
               }
               select unit;
    }

    // --- [APPLICATION]

    private static readonly ConcurrentDictionary<string, IO<Unit>> s_applied = new(StringComparer.OrdinalIgnoreCase);

    private static readonly Preference<Option<Guises>> s_preview = Preference.Of(
        IO.lift(static () => Optional(Defaults.UserDefault).Filter(static guises => !ReferenceEquals(guises, Defaults.GrasshopperDefault))),
        static held => IO.lift(() => ignore(Defaults.UserDefault = held.IfNone(Defaults.GrasshopperDefault))));

    public Preference<bool> Active
        => Preference.Of(
            IO.lift(() => s_applied.ContainsKey(Name)),
            active => active ? Applied : Restored,
            Some(HostEvent.Of(GrasshopperPreferences.Setting(Settings.CanvasSkin).State.Changed)));

    private IO<Unit> Applied
        => from valid in IO.lift(() => Fault.Unless(SkinServer.IsValidName(Name), RhinoReason.Invalid, Name))
           from installed in IO.lift(() => Fault.Unless(SkinServer.Exists(Name), RhinoReason.Missing, Name))
           from reserved in IO.lift(() => s_applied.TryAdd(Name, unitIO))
           from applied in when(reserved, (
               from document in IO.lift(static () => Optional(RhinoDoc.ActiveDoc))
               from restore in Preference.Swap([
                   GrasshopperPreferences.Setting(Settings.CanvasSkin).Swap(Name)
                       .Map(undo => IO.lift(() => SkinServer.IsCurrent(Name)).Bind(current => when(current, undo).As())),
                   .. document.Bind(_ => Preview).Map(static preview => s_preview.Swap(Some(preview(Defaults.GrasshopperDefault)))).ToSeq(),
                   .. Overrides])
               from retained in IO.lift(() => s_applied.TryUpdate(Name, restore, unitIO))
               from withdrawn in unless(retained, restore).As()
               select unit).Catch(IO<Unit> (Error error) => IO.lift(() => s_applied.TryRemove(Name, out _)).Bind(_ => IO.fail<Unit>(error)))).As()
           select unit;

    private IO<Unit> Restored
        => from restore in IO.lift(() => s_applied.TryRemove(Name, out IO<Unit>? held) ? held : unitIO)
           from restored in restore
           from current in IO.lift(() => SkinServer.IsCurrent(Name))
           from reset in when(current, GrasshopperPreferences.Setting(Settings.CanvasSkin).Write(Settings.CanvasSkin.Default)).As()
           select unit;

    // --- [SIGNALS]

    public static HostEvent<Skin> Changed { get; } = new(
        nameof(SkinServer.CurrentSkin),
        deliver => {
            HostEvent<Unit> changes = Signal(static handler => SkinServer.CurrentChanged += handler, static handler => SkinServer.CurrentChanged -= handler)
                + Signal(static handler => Layout.LayoutConstantsChanged += handler, static handler => Layout.LayoutConstantsChanged -= handler)
                + Signal(static handler => Settings.DarkModeChanged += handler, static handler => Settings.DarkModeChanged -= handler)
                + Monoid.combine(Seq<Settings.Setting>(Settings.Animations, Settings.TypefaceSans, Settings.TypefaceSerif, Settings.TypefaceMono, Settings.TypefaceScript)
                    .Map(static setting => HostEvent.Of<EventArgs>(handler => setting.Changed += handler, handler => setting.Changed -= handler).Signal));
            return IO.lift(() => deliver(SkinServer.CurrentSkin)).Bind(_ => changes.Subscribe(_ => deliver(SkinServer.CurrentSkin)));

            static HostEvent<Unit> Signal(Action<EventHandler> add, Action<EventHandler> remove)
                => HostEvent.Of<EventHandler, EventArgs>(add, remove, static react => (_, args) => react(args)).Signal;
        });
}

public abstract record SkinRule {
    public abstract Option<Binding> Bound(PropertyId id, SkinDefinition host);
}

public sealed record TintedSkin : SkinRule {
    private readonly ColorModifier.Tint _tint;

    public TintedSkin(Unicolour neutral, Unicolour accent) => _tint = new(neutral, accent);

    public override Option<Binding> Bound(PropertyId id, SkinDefinition host)
        => (SkinProperties.Family(id), SkinProperties.Variant(id).HasFlag(PropertyId.Tentative), host[id]) switch {
            (PropertyId.Messaging or PropertyId.Icons, _, _) or (_, true, _) => None,
            (_, _, { IsInherited: false, Kind: PropertyType.Colour } binding) => Some(Binding.Literal(SkinValue.From(
                Colored(_tint.Of(EtoAppearance.Tone(binding.Value.ToEto())))))),
            _ => None,
        };

    private static Color Colored(Unicolour color) {
        Rgb255 rgb = color.MapToRgbGamut().Rgb.Byte255;
        return Color.FromArgb(rgb.R, rgb.G, rgb.B, color.Alpha.A255);
    }
}
