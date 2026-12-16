using LanguageExt.Traits.Domain;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Commands;
using Rhino.UI;

namespace Rasm.RhinoCommon.Settings;

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
[ValidationError<Fault<RhinoReason>>]
public sealed partial class CommandName {
    [MethodShape]
    public static Fin<CommandName> Validated(string value) => TryCreate(value, out CommandName? name, out Fault<RhinoReason>? fault) ? name : fault;

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref string value)
        => (validationError, value) = value.TrimOrNullify() is { } name && Command.IsValidCommandName(name) ? (default(Fault<RhinoReason>?), name) : (Fault.Of(RhinoReason.Unqualified, value), value);
}

[ValueObject<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
[ValidationError<Fault<RhinoReason>>]
public sealed partial class PackageSource {
    public const char Separator = ';';

    [MethodShape]
    public static Fin<PackageSource> Validated(string value) => TryCreate(value, out PackageSource? source, out Fault<RhinoReason>? fault) ? source : fault;

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref string value)
        => (validationError, value) = value.TrimOrNullify() is { } source && !source.Contains(Separator, StringComparison.Ordinal)
            ? (default(Fault<RhinoReason>?), source)
            : (Fault.Of(RhinoReason.Unqualified, value), value);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class AppSettings {

    // --- [SIGNALS]

    public static HostEvent<Unit> Changed { get; } =
        HostEvent.Of<EventHandler, EventArgs>(static handler => RhinoApp.AppSettingsChanged += handler, static handler => RhinoApp.AppSettingsChanged -= handler, static react => (_, args) => react(args))
            .Signal;

    // --- [COMMANDS]

    public static Preference<Option<(string Macro, bool Instant)>> Alias(string name)
        => Of(
            IO.lift(() => Optional(CommandAliasList.FindAlias(name)).Map(static alias => (alias.Macro, alias.Instant))),
            entry => entry.Match(
                Some: row => IO.lift(() => CommandAliasList.Update([new CommandAlias(name, row.Macro, row.Instant)], replaceAll: false)),
                None: () => Products.Accepted(() => CommandAliasList.Delete(name))));

    public static Preference<NodaTime.Duration> InstantAliasDelay { get; } =
        Of(
            IO.lift(static () => NodaTime.Duration.FromMilliseconds(CommandAliasList.InstantAliasDelayMilliseconds)),
            static delay => IO.lift(Conversions.Whole(delay, NodaTime.Duration.FromMilliseconds(1)))
                .Bind(static milliseconds => IO.lift(() => CommandAliasList.InstantAliasDelayMilliseconds = milliseconds).Map(static _ => unit)));

    public static Preference<Option<string>> Shortcut(KeyboardKey key, ModifierKey modifier)
        => Of(
            IO.lift(() => toSeq(ShortcutKeySettings.GetShortcuts()).Find(row => row.Key == key && row.Modifier == modifier).Bind(static row => Conversions.Present(row.Macro))),
            macro => IO.lift(() => Fault.Unless(macro.IsNone || ShortcutKeySettings.IsAcceptableKeyCombo(key, modifier), RhinoReason.Unsupported, (key, modifier)))
                .Bind(_ => IO.lift(() => ShortcutKeySettings.SetMacro(key, modifier, Conversions.Unset(macro)))));

    public static Preference<Seq<CommandName>> NeverRepeat { get; } = Commands(NeverRepeatList.CommandNames, static names => NeverRepeatList.SetList(names));

    public static Preference<Seq<CommandName>> AutoSaveBeforeCommands { get; } = Commands(FileSettings.AutoSaveBeforeCommands, FileSettings.SetAutoSaveBeforeCommands);

    private static Preference<Seq<CommandName>> Commands(Func<string[]?> read, Action<string[]> write)
        => Of(
            IO.lift(() => Conversions.Rows(read()).Choose(static name => Conversions.Present(name)).Traverse(CommandName.Validated).As()),
            names => IO.lift(() => write([.. names])));

    // --- [FILES]

    public static Preference<Option<FilePath>> TemplateFile { get; } = Location<FilePath>(static () => FileSettings.TemplateFile, static path => FileSettings.TemplateFile = path);

    public static Preference<Option<FolderPath>> TemplateFolder { get; } = Location<FolderPath>(static () => FileSettings.TemplateFolder, static path => FileSettings.TemplateFolder = path);

    public static Preference<Option<FolderPath>> BackupFileFolder { get; } = Location<FolderPath>(static () => FileSettings.BackupFileFolder, static path => FileSettings.BackupFileFolder = path);

    public static Preference<Seq<PackageSource>> PackageSources { get; } =
        Of(
            IO.lift(static () => Conversions.Rows(PackageManagerSettings.Sources?.Split(PackageSource.Separator, StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
                .Traverse(PackageSource.Validated).As()),
            static sources => IO.lift(() => PackageManagerSettings.Sources = string.Join(PackageSource.Separator, sources.Map(static source => (string)source))).Map(static _ => unit));

    public static Preference<bool> SearchPath(FolderPath folder)
        => Of(
            IO.lift(() => toSeq(FileSettings.GetSearchPaths()).Exists(path => FolderPath.From(path).ToOption().Exists(listed => string.Equals(listed.To(), folder.To(), StringComparison.OrdinalIgnoreCase)))),
            listed => listed switch {
                true => IO.lift(() => Conversions.Required(Conversions.Present(FileSettings.AddSearchPath(folder.To(), Conversions.Unset(Option<int>.None))), subject: folder)).Map(static _ => unit),
                false => Products.Accepted(() => FileSettings.DeleteSearchPath(folder.To())),
            });

    private static Preference<Option<TPath>> Location<TPath>(Func<string?> read, Action<string> write) where TPath : DomainType<TPath, string>
        => Of(
            IO.lift(() => Conversions.Present(read()).Traverse(static text => TPath.From(text)).As()),
            path => IO.lift(() => write(Conversions.Unset(path.Map(static held => held.To())))).OnMainThread);

    // --- [MODEL_AIDS]

    public static Preference<bool> DragStartsWindowSelection { get; } =
        Of(IO.lift(static () => ModelAidSettings.DragStartsWindowSelection), static drag => IO.lift(() => ModelAidSettings.DragStartsWindowSelection = drag).Map(static _ => unit));

    public static Preference<bool> OrthoUseZ { get; } = Of(IO.lift(static () => ModelAidSettings.OrthoUseZ), static ortho => IO.lift(() => ModelAidSettings.OrthoUseZ = ortho).Map(static _ => unit));

    public static Preference<bool> ShowLayoutDropShadow { get; } =
        Of(IO.lift(static () => AppearanceSettings.ShowLayoutDropShadow), static shadow => IO.lift(() => AppearanceSettings.ShowLayoutDropShadow = shadow).Map(static _ => unit));

    // --- [NUDGES]

    public static Preference<(UnitsNet.Length Nudge, UnitsNet.Length Ctrl, UnitsNet.Length Shift)> NudgeSteps(RhinoDoc doc)
        => Of(
                IO.lift(static () => (Nudge: ModelAidSettings.NudgeKeyStep, Ctrl: ModelAidSettings.CtrlNudgeKeyStep, Shift: ModelAidSettings.ShiftNudgeKeyStep)),
                static steps => IO.lift(() => (ModelAidSettings.NudgeKeyStep, ModelAidSettings.CtrlNudgeKeyStep, ModelAidSettings.ShiftNudgeKeyStep) = steps).Map(static _ => unit))
            .Map(
                steps => (Nudge: Quantities.From(steps.Nudge, doc.ModelUnits), Ctrl: Quantities.From(steps.Ctrl, doc.ModelUnits), Shift: Quantities.From(steps.Shift, doc.ModelUnits)),
                steps => (Nudge: Quantities.As(steps.Nudge, doc.ModelUnits), Ctrl: Quantities.As(steps.Ctrl, doc.ModelUnits), Shift: Quantities.As(steps.Shift, doc.ModelUnits)));

    // --- [HOSTS]

    private static Preference<T> Of<T>(IO<T> read, Func<T, IO<Unit>> write) where T : notnull => Preference.Of(read, write, Some(Changed));
}
