using System.Linq.Expressions;
using System.Reflection;
using System.Runtime.CompilerServices;
using LanguageExt.Traits.Domain;
using Rasm.Editing;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.Units;
using Rasm.Storage.Files;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Commands;
using Rhino.UI;

namespace Rasm.RhinoCommon.Documents.Settings;

// --- [TYPES] ---------------------------------------------------------------------------

public enum NudgeSpace { Unset = -1, World, ConstructionPlane, View, Uvn }

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class AppSettings {
    private const char SourceSeparator = ';';

    private static readonly SettingsNode s_general = SettingsNode.Options.Child("General");
    private static readonly SettingsNode s_mouse = SettingsNode.Options.Child("Mouse");
    private static readonly SettingsNode s_modelAid = SettingsNode.Options.Child("ModelAid");
    private static readonly SettingsNode s_graphics = SettingsNode.Options.Child("OpenGL");
    private static readonly SettingsNode s_themes = SettingsNode.Options.Child("Themes");
    private static readonly SettingsNode s_runtime = SettingsNode.Application.Child("UI").Child("Settings");

    public static HostEvent<Unit> Changed { get; } =
        HostEvent.Of(static handler => RhinoApp.AppSettingsChanged += handler, static handler => RhinoApp.AppSettingsChanged -= handler);

    // --- [COMMANDS]

    public static Preference<Option<(string Macro, bool Instant)>> Alias(string name)
        => Of(
            IO.lift(() => Optional(CommandAliasList.FindAlias(name)).Map(static alias => (alias.Macro, alias.Instant))),
            entry => IO.lift(() => Fault.Unless(!string.IsNullOrWhiteSpace(name), RhinoReason.Invalid, name)).Bind(_ => entry.Match(
                Some: row => IO.lift(() => CommandAliasList.Update([new CommandAlias(name, row.Macro, row.Instant)], replaceAll: false)),
                None: () => Calls.Accepted(() => CommandAliasList.Delete(name)))));

    public static Preference<NodaTime.Duration> InstantAliasDelay { get; } =
        Of(
            IO.lift(static () => NodaTime.Duration.FromMilliseconds(CommandAliasList.InstantAliasDelayMilliseconds)),
            static delay => IO.lift(Conversions.Whole(delay, NodaTime.Duration.FromMilliseconds(1)))
                .Bind(static milliseconds => IO.lift(() => ignore(CommandAliasList.InstantAliasDelayMilliseconds = milliseconds))));

    public static Preference<Option<string>> Shortcut(KeyboardKey key, ModifierKey modifier)
        => Of(
            IO.lift(() => toSeq(ShortcutKeySettings.GetShortcuts()).Find(row => row.Key == key && row.Modifier == modifier).Bind(static row => Conversions.Present(row.Macro))),
            macro => IO.lift(() => Fault.Unless(macro.IsNone || ShortcutKeySettings.IsAcceptableKeyCombo(key, modifier), RhinoReason.Unsupported, (key, modifier)))
                .Bind(_ => IO.lift(() => ShortcutKeySettings.SetMacro(key, modifier, Conversions.Unset(macro)))));

    public static Preference<Seq<string>> NeverRepeat { get; } = Commands(NeverRepeatList.CommandNames,
        static names => Calls.Accepted(() => NeverRepeatList.SetList(names) == names.Length));

    public static Preference<Seq<string>> AutoSaveBeforeCommands { get; } = Commands(FileSettings.AutoSaveBeforeCommands,
        static names => IO.lift(() => FileSettings.SetAutoSaveBeforeCommands(names)));

    private static Preference<Seq<string>> Commands(Func<string[]?> read, Func<string[], IO<Unit>> write)
        => Of(
            IO.lift(() => Conversions.Rows(read()).Choose(static name => Conversions.Present(name)).Strict()),
            names => IO.lift(() => Fault.Unless(names.ForAll(Command.IsValidCommandName), RhinoReason.Unqualified, names)) >> write([.. names]));

    // --- [FILES]

    public static Preference<Option<FilePath>> TemplateFile { get; } = Location<FilePath>(static () => FileSettings.TemplateFile, static path => FileSettings.TemplateFile = path);
    public static Preference<Option<FolderPath>> TemplateFolder { get; } = Location<FolderPath>(static () => FileSettings.TemplateFolder, static path => FileSettings.TemplateFolder = path);
    public static Preference<Option<FolderPath>> BackupFileFolder { get; } = Location<FolderPath>(static () => FileSettings.BackupFileFolder, static path => FileSettings.BackupFileFolder = path);

    public static Preference<Seq<string>> PackageSources { get; } =
        Of(
            IO.lift(static () => Conversions.Rows(PackageManagerSettings.Sources?.Split(SourceSeparator, StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))),
            static sources => IO.lift(() => Fault.Unless(sources.ForAll(static source => !string.IsNullOrWhiteSpace(source) && !source.Contains(SourceSeparator, StringComparison.Ordinal)),
                RhinoReason.Unqualified, sources)) >> IO.lift(() => ignore(PackageManagerSettings.Sources = string.Join(SourceSeparator, sources))));

    public static Preference<bool> SearchPath(FolderPath folder)
        => Of(
            IO.lift(() => toSeq(FileSettings.GetSearchPaths())
                .Exists(path => FolderPath.From(path).ToOption().Exists(listed => string.Equals(listed.To(), folder.To(), StringComparison.OrdinalIgnoreCase)))),
            listed => Calls.Accepted(() => listed
                ? FileSettings.AddSearchPath(folder.To(), Conversions.Unset(Option<int>.None)) >= 0
                : FileSettings.DeleteSearchPath(folder.To())));

    private static Preference<Option<TPath>> Location<TPath>(Func<string?> read, Action<string> write) where TPath : DomainType<TPath, string>
        => Of(
            IO.lift(() => Conversions.Present(read()).Traverse(static text => TPath.From(text)).As()),
            path => IO.lift(() => write(Conversions.Unset(path.Map(static held => held.To())))));

    // --- [MODELING_AIDS]

    public static Preference<bool> DragStartsWindowSelection { get; } = Setting(static () => ModelAidSettings.DragStartsWindowSelection);
    public static Preference<bool> OrthoUseZ { get; } = Setting(static () => ModelAidSettings.OrthoUseZ);
    public static Preference<UnitsNet.Angle> OrthoAngle { get; } = Setting(static () => ModelAidSettings.OrthoAngle)
        .Map(static radians => UnitsNet.Angle.FromRadians(Quantities.Exact(radians)), static angle => angle.Radians.ToDouble());
    public static Preference<OsnapModes> ObjectSnaps { get; } = Setting(static () => ModelAidSettings.OsnapModes);
    public static Preference<bool> OrientAutoCPlaneToView { get; } = Setting(static () => ModelAidSettings.OrientAutoCPlaneToView);
    public static Preference<bool> ShowLayoutDropShadow { get; } = Setting(static () => AppearanceSettings.ShowLayoutDropShadow);

    public static Preference<Option<bool>> ShowOrthoHashMarks { get; } = Stored<bool>(s_modelAid);
    public static Preference<Option<bool>> DominantOrtho { get; } = Stored<bool>(s_modelAid);

    public static Preference<Option<bool>> AutoHideGuides { get; } = Stored<bool>(SettingsNode.Options.Child("SmartTrack"));

    // --- [NUDGES]

    private static readonly Preference<double> s_nudge = Setting(static () => ModelAidSettings.NudgeKeyStep);
    private static readonly Preference<double> s_ctrl = Setting(static () => ModelAidSettings.CtrlNudgeKeyStep);
    private static readonly Preference<double> s_shift = Setting(static () => ModelAidSettings.ShiftNudgeKeyStep);

    public static Preference<NudgeSpace> NudgeMode { get; } = Of(
        IO.lift(static () => Direction((NudgeSpace)ModelAidSettings.NudgeMode)),
        static space => IO.lift(Direction(space)).Bind(static known => IO.lift(() => ignore(ModelAidSettings.NudgeMode = (int)known))));

    private static Fin<NudgeSpace> Direction(NudgeSpace space) => Conversions.Present(Enum.IsDefined(space), space).ToFin(Fault.Of(RhinoReason.Invalid, space));

    public static Preference<(UnitsNet.Length Nudge, UnitsNet.Length Ctrl, UnitsNet.Length Shift)> NudgeSteps(RhinoDoc doc) {
        uint serial = doc.RuntimeSerialNumber;
        IO<LengthUnit> units = IO.lift(() => Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(serial), subject: serial).Map(static open => open.ModelUnits));
        return Of(
            from unitSystem in units
            from nudge in s_nudge.Read
            from ctrl in s_ctrl.Read
            from shift in s_shift.Read
            select (Nudge: Quantities.From(nudge, unitSystem), Ctrl: Quantities.From(ctrl, unitSystem), Shift: Quantities.From(shift, unitSystem)),
            steps => units.Bind(unitSystem => Preference.Swap(
                s_nudge.Swap(Quantities.As(steps.Nudge, unitSystem)),
                s_ctrl.Swap(Quantities.As(steps.Ctrl, unitSystem)),
                s_shift.Swap(Quantities.As(steps.Shift, unitSystem))).Map(unit)));
    }

    // --- [GENERAL]

    public static Preference<Option<bool>> MouseOverHighlight { get; } = Stored<bool>(s_general);
    public static Preference<Option<bool>> MouseOverHighlightSubObjects { get; } = Stored<bool>(s_general);
    public static Preference<Option<bool>> SilhouetteHighlighting { get; } = Stored<bool>(s_general);
    public static Preference<Option<bool>> ViewportXEdgesShow { get; } = Stored<bool>(s_general);
    public static Preference<Option<bool>> SelectedObjectCornersShow { get; } = Stored<bool>(s_general);
    public static Preference<Option<bool>> HiddenLineEnabled { get; } = Stored<bool>(s_general);
    public static Preference<Option<bool>> HiddenLinesShow { get; } = Stored<bool>(s_general);
    public static Preference<Option<bool>> DemoteRealtimeViewsToRenderedOnLoad { get; } = Stored<bool>(s_general);
    public static Preference<Option<int>> ViewportXEdgeThickness { get; } = Stored<int>(s_general);
    public static Preference<Option<int>> ViewportXEdgeStyle { get; } = Stored<int>(s_general);
    public static Preference<Option<int>> SilhouetteThickness { get; } = Stored<int>(s_general);
    public static Preference<Option<int>> SilhouetteMethod { get; } = Stored<int>(s_general);
    public static Preference<Option<int>> SilhouetteHighlightOuterScale { get; } = Stored<int>(s_general);
    public static Preference<Option<int>> SelectedObjectCornerThickness { get; } = Stored<int>(s_general);
    public static Preference<Option<int>> HiddenLineMode { get; } = Stored<int>(s_general);
    public static Preference<Option<double>> ViewportXEdgeLength { get; } = Stored<double>(s_general);
    public static Preference<Option<double>> ViewportXEdgeSensitivity { get; } = Stored<double>(s_general);
    public static Preference<Option<double>> SilhouetteHighlightInnerFactor { get; } = Stored<double>(s_general);
    public static Preference<Option<double>> SilhouetteHighlightInnerColorScale { get; } = Stored<double>(s_general);
    public static Preference<Option<double>> SelectedObjectCornerLength { get; } = Stored<double>(s_general);
    public static Preference<Option<double>> HiddenLineColorMixingFactor { get; } = Stored<double>(s_general);
    public static Preference<Option<double>> HiddenLineThicknessScale { get; } = Stored<double>(s_general);
    public static Preference<Option<System.Drawing.Color>> SelectedObjectCornerColor { get; } = Stored<System.Drawing.Color>(s_general);
    public static Preference<Option<System.Drawing.Color>> HiddenLineColor { get; } = Stored<System.Drawing.Color>(s_general);
    public static Preference<Option<bool>> IncludeDisplayModesInViewMenu { get; } = Stored<bool>(s_general, "ContextMenu." + nameof(IncludeDisplayModesInViewMenu));
    public static Preference<Option<bool>> IncludeDisplayModesInObjectMenu { get; } = Stored<bool>(s_general, "ContextMenu." + nameof(IncludeDisplayModesInObjectMenu));
    public static Preference<Option<bool>> IncludeDisplayModesInGripMenu { get; } = Stored<bool>(s_general, "ContextMenu." + nameof(IncludeDisplayModesInGripMenu));

    // --- [MOUSE]

    public static Preference<Option<bool>> TransparentOccluders { get; } = Stored<bool>(s_mouse);
    public static Preference<Option<bool>> PickOccluded { get; } = Stored<bool>(s_mouse);
    public static Preference<Option<bool>> PickingIgnoresGrouping { get; } = Stored<bool>(s_mouse);

    // --- [APPEARANCE]

    public static Preference<Option<int>> DirectionArrowThickness { get; } = Stored<int>(SettingsNode.Appearance);

    public static Preference<Option<System.Drawing.Color>> DirectionArrowColorU { get; } = Stored<System.Drawing.Color>(SettingsNode.Appearance);
    public static Preference<Option<System.Drawing.Color>> DirectionArrowColorV { get; } = Stored<System.Drawing.Color>(SettingsNode.Appearance);
    public static Preference<Option<System.Drawing.Color>> DirectionArrowColorW { get; } = Stored<System.Drawing.Color>(SettingsNode.Appearance);

    public static Preference<Option<bool>> ShowViewportBorder { get; } = Stored<bool>(SettingsNode.Appearance);

    // --- [GRAPHICS]

    public static Preference<Option<double>> WireThicknessScale { get; } = Stored<double>(s_graphics);
    public static Preference<Option<double>> SkylightShadowResolutionScale { get; } = Stored<double>(s_graphics);

    public static Preference<Option<bool>> AllowGpuProcedurals { get; } = Stored<bool>(s_graphics);
    public static Preference<Option<bool>> QuadBuffering { get; } = Stored<bool>(s_graphics);

    // --- [THEMES]

    public static Preference<Option<int>> ApplicationVisualTheme { get; } = Stored<int>(s_themes);
    public static Preference<Option<int>> CommandOptionsPresentationStyle { get; } = Stored<int>(s_themes);
    public static Preference<Option<int>> LeftSidebarWidth { get; } = Stored<int>(s_themes);
    public static Preference<Option<int>> RightSidebarWidth { get; } = Stored<int>(s_themes);

    public static Preference<Option<bool>> UseVibrancy { get; } = Stored<bool>(s_themes);
    public static Preference<Option<bool>> LeftSidebarIsOpen { get; } = Stored<bool>(s_themes);
    public static Preference<Option<bool>> RightSidebarIsOpen { get; } = Stored<bool>(s_themes);

    public static Preference<Option<string>> InspectorSidebarSections { get; } = Stored<string>(s_themes);

    // --- [EDIT_DELAYS]

    public static Preference<Option<NodaTime.Duration>> TextChangingDelay { get; } = Delay(Stored<double>(s_runtime, "TextChangingEventsDelay"));
    public static Preference<Option<NodaTime.Duration>> StepDelay { get; } = Delay(Stored<double>(s_runtime, "StepEventsDelay"));

    private static Preference<Option<NodaTime.Duration>> Delay(Preference<Option<double>> seconds)
        => seconds.Map(static stored => stored.Map(NodaTime.Duration.FromSeconds), static delay => delay.Map(static held => held.TotalSeconds));

    // --- [STORES]

    public static Preference<T> Setting<T>(Expression<Func<T>> property) where T : notnull {
        IO<(PropertyInfo Property, Func<T> Read, Action<T> Write)> member = IO.lift(Access<T>((property.Body as MemberExpression)?.Member).ToFin(Fault.Of(RhinoReason.Unsupported, property.Body)));
        return Of(member.Bind(static held => IO.lift(held.Read)), value => member.Bind(held => IO.lift(() => held.Write(value))));
    }

    internal static Option<(PropertyInfo Property, Func<T> Read, Action<T> Write)> Access<T>(MemberInfo? member) where T : notnull
        => member is PropertyInfo { GetMethod: { IsStatic: true } get, SetMethod: { IsStatic: true } set } property && property.PropertyType == typeof(T)
            ? Some((property, get.CreateDelegate<Func<T>>(), set.CreateDelegate<Action<T>>()))
            : None;

    public static Preference<T> Setting<T>(Func<T> read, Action<T> write) where T : notnull => Of(IO.lift(read), value => IO.lift(() => write(value)));
    public static Preference<T> Of<T>(IO<T> read, Func<T, IO<Unit>> write) where T : notnull => Preference.Of(read.OnMainThread, value => write(value).OnMainThread, Some(Changed));

    private static Preference<Option<T>> Stored<T>(SettingsNode section, [CallerMemberName] string key = "") where T : notnull => Preference.Stored<T>(section, new Key.Named(key));
}
