using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Document.Units;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Commands;
using Rhino.UI;
using UnitsNet;

namespace Rasm.RhinoCommon.Persistence;

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
[ValidationError<Fault<RhinoReason>>]
public sealed partial class CommandName {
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

    public static Fin<PackageSource> Validated(string value) => TryCreate(value, out PackageSource? source, out Fault<RhinoReason>? fault) ? source : fault;

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref string value)
        => (validationError, value) = value.TrimOrNullify() is { } source && !source.Contains(Separator, StringComparison.Ordinal) ? (default(Fault<RhinoReason>?), source) : (Fault.Of(RhinoReason.Unqualified, value), value);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class AppSettings {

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
            static delay => IO.lift(Conversions.Whole(delay, NodaTime.Duration.FromMilliseconds(1))).Bind(static milliseconds => IO.lift(() => { CommandAliasList.InstantAliasDelayMilliseconds = milliseconds; })));

    public static Preference<Option<string>> Shortcut(KeyboardKey key, ModifierKey modifier)
        => Of(
            IO.lift(() => toSeq(ShortcutKeySettings.GetShortcuts()).Find(row => row.Key == key && row.Modifier == modifier).Bind(static row => Conversions.Present(row.Macro))),
            macro =>
                IO.lift(() => Fault.Unless(macro.IsNone || ShortcutKeySettings.IsAcceptableKeyCombo(key, modifier), RhinoReason.Unsupported, (key, modifier))).Bind(_ => IO.lift(() => ShortcutKeySettings.SetMacro(key, modifier, Conversions.Unset(macro)))));

    public static Preference<Seq<CommandName>> NeverRepeat { get; } = Commands(NeverRepeatList.CommandNames, static names => NeverRepeatList.SetList(names));

    public static Preference<Seq<CommandName>> AutoSaveBeforeCommands { get; } = Commands(FileSettings.AutoSaveBeforeCommands, FileSettings.SetAutoSaveBeforeCommands);

    private static Preference<Seq<CommandName>> Commands(Func<string[]?> read, Action<string[]> write)
        => Of(
            IO.lift(() => Conversions.Rows(read()).Choose(static name => Conversions.Present(name)).Traverse(CommandName.Validated).As()),
            names => IO.lift(() => write([.. names])));

    // --- [FILES]

    public static Preference<Option<InputPath>> TemplateFile { get; } = Location(static () => FileSettings.TemplateFile, static path => FileSettings.TemplateFile = path, InputPath.Of);

    public static Preference<Option<FolderPath>> TemplateFolder { get; } = Location(static () => FileSettings.TemplateFolder, static path => FileSettings.TemplateFolder = path, FolderPath.Of);

    public static Preference<Option<FolderPath>> BackupFileFolder { get; } = Location(static () => FileSettings.BackupFileFolder, static path => FileSettings.BackupFileFolder = path, FolderPath.Of);

    public static Preference<Seq<PackageSource>> PackageSources { get; } =
        Of(
            IO.lift(static () => Conversions.Rows(PackageManagerSettings.Sources?.Split(PackageSource.Separator, StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
                .Traverse(PackageSource.Validated).As()),
            static sources => IO.lift(() => { PackageManagerSettings.Sources = string.Join(PackageSource.Separator, sources.Map(static source => (string)source)); }));

    public static Preference<bool> SearchPath(string folder)
        => Of(
            IO.lift(() => toSeq(FileSettings.GetSearchPaths()).Exists(path => string.Equals(path, folder, StringComparison.OrdinalIgnoreCase))),
            listed => listed
                ? IO.lift(() => FolderPath.Of(folder).Bind(static existing => Conversions.Required(Conversions.Present(FileSettings.AddSearchPath(existing, Conversions.Unset(Option<int>.None)))))).Map(static _ => unit)
                : Products.Accepted(() => FileSettings.DeleteSearchPath(folder)));

    private static Preference<Option<TPath>> Location<TPath>(Func<string?> read, Action<string> write, Func<string, Fin<TPath>> located) where TPath : IConvertible<string>
        => Of(
            IO.lift(() => Conversions.Present(read()).Traverse(located).As()),
            path => IO.lift(() => write(Conversions.Unset(path.Map(static held => held.ToValue())))).OnUiThread());

    // --- [NUDGES]

    public static Preference<(UnitsNet.Length Nudge, UnitsNet.Length Ctrl, UnitsNet.Length Shift)> NudgeSteps(RhinoDoc doc)
        => Of(
                IO.lift(static () => (Nudge: ModelAidSettings.NudgeKeyStep, Ctrl: ModelAidSettings.CtrlNudgeKeyStep, Shift: ModelAidSettings.ShiftNudgeKeyStep)),
                static steps => IO.lift(() => { (ModelAidSettings.NudgeKeyStep, ModelAidSettings.CtrlNudgeKeyStep, ModelAidSettings.ShiftNudgeKeyStep) = steps; }))
            .Map(
                steps => (Nudge: Quantities.From(steps.Nudge, doc.ModelUnits), Ctrl: Quantities.From(steps.Ctrl, doc.ModelUnits), Shift: Quantities.From(steps.Shift, doc.ModelUnits)),
                steps => (Nudge: Quantities.As(steps.Nudge, doc.ModelUnits), Ctrl: Quantities.As(steps.Ctrl, doc.ModelUnits), Shift: Quantities.As(steps.Shift, doc.ModelUnits)));

    // --- [HOSTS]

    private static Preference<T> Of<T>(IO<T> read, Func<T, IO<Unit>> write) => Preference.Of(read, write, Some(Preference.AppSettingsChanged));
}
