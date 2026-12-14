using System.Collections.Generic;
using System.Drawing;
using System.Runtime.CompilerServices;
using Microsoft.Extensions.Configuration;
using Rhino;
using Rhino.Commands;
using Rhino.PlugIns;

namespace Rasm.RhinoCommon.Persistence;

// --- [TYPES] ---------------------------------------------------------------------------

internal delegate bool SettingRead<T>(PersistentSettings settings, string key, out T? value);

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record SettingAccess<T>(SettingRead<T> Get, Option<SettingRead<T>> GetDefault, Action<PersistentSettings, string, T> Set, Action<PersistentSettings, string, T> SetDefault) where T : notnull {
    public Option<T> Read(PersistentSettings settings, string key) => Held(Get, settings, key);

    public Option<T> Default(PersistentSettings settings, string key) => GetDefault.Bind(read => Held(read, settings, key));

    public PersistentSettings Register(PersistentSettings settings, string key, T fallback, Option<Func<T, bool>> rule, bool hidden) {
        SetDefault(settings, key, fallback);
        rule.Iter(check => settings.RegisterSettingsValidator<T>(key, (_, args) => args.Cancel = !check(args.NewValue)));
        Conversions.Present(hidden, key).Iter(settings.HideSettingFromUserInterface);
        return settings;
    }

    private static Option<T> Held(SettingRead<T> read, PersistentSettings settings, string key)
        => read(settings, key, out T? value) && value is not (null or string { Length: 0 }) ? Some(value) : None;
}

[RegularUnion(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record SettingsRoot {
    internal abstract Fin<PersistentSettings> Settings { get; }

    internal abstract Option<PlugIn> Owner { get; }

    public sealed record PlugInNode(Guid Id) : SettingsRoot {
        internal override Fin<PersistentSettings> Settings => PersistentSettings.FromPlugInId(Id);

        internal override Option<PlugIn> Owner => Optional(PlugIn.Find(Id));
    }

    public sealed record CommandNode(Command Command) : SettingsRoot {
        internal override Fin<PersistentSettings> Settings => Command.Settings;

        internal override Option<PlugIn> Owner => Optional(Command.PlugIn);
    }

    public sealed record WindowPositionNode(Guid Id) : SettingsRoot {
        internal override Fin<PersistentSettings> Settings => Conversions.Required(Owner).Map(static plugIn => plugIn.WindowPositionSettings);

        internal override Option<PlugIn> Owner => Optional(PlugIn.Find(Id));
    }
}

public sealed record SettingsNode(SettingsRoot Root, Seq<string> Path = default) {

    // --- [NODES]

    public static SettingsNode Application => new(new SettingsRoot.PlugInNode(RhinoApp.CurrentRhinoId));

    public static SettingsNode Current => new(new SettingsRoot.PlugInNode(Session.PlugIn.Id));

    public static SettingsNode Options => Application.Child("Options");

    internal bool OwnedByRhino => Root == Application.Root;

    public SettingsNode Child(string key) => this with { Path = Path.Add(key) };

    public IO<Option<PersistentSettings>> Existing
        => IO.lift(() => Root.Settings.Map(root => Path.Fold(Some(root), static (held, key) =>
            held.Bind(parent => Conversions.Present(parent.TryGetChild(key, out PersistentSettings child), child)))));

    public IO<PersistentSettings> Created
        => IO.lift(() => Root.Settings.Map(root => Path.Fold(root, static (parent, key) => parent.AddChild(key))));

    public IO<Unit> Delete(string key)
        => Existing.Bind(found => IO.lift(() => found.Filter(node => node.ChildKeys.Contains(key)).Iter(node => node.DeleteChild(key))));

    // --- [READS]

    public IO<Option<T>> Default<T>(string key) where T : notnull
        => from access in IO.lift(SettingAccess.Of<T>)
           from found in Existing
           from held in IO.lift(() => found.Bind(node => access.Default(node, key)))
           select held;

    public IO<Seq<(string Key, Option<Type> Type)>> Keys
        => Existing.Bind(static found => IO.lift(() => found.ToSeq()
            .Bind(static node => toSeq(node.Keys).Map(key => (Key: key, Type: Conversions.Present(node.TryGetSettingType(key, out Type type), type))))
            .Strict()));

    public IO<Seq<SettingsNode>> Children
        => Existing.Bind(found => IO.lift(() => found.ToSeq().Bind(static node => toSeq(node.ChildKeys)).Map(Child).Strict()));

    // --- [EVENTS]

    public HostEvent<Unit> Saved => Saves.Signal;

    public HostEvent<PersistentSettingsSavedEventArgs> SavedByAnotherRhino
        => Saves.Choose(static args => Conversions.Present(!args.SavedByThisRhino, args));

    private HostEvent<PersistentSettingsSavedEventArgs> Saves
        => OwnedByRhino
            ? s_rhinoSaves
            : new($"{Root}.{nameof(PlugIn.SettingsSaved)}", (delivery, deliver) =>
                IO.lift(() => Root.Owner).Bind(found => found.Match(
                    Some: plugIn => Subscriptions.On<PersistentSettingsSavedEventArgs>(h => plugIn.SettingsSaved += h, h => plugIn.SettingsSaved -= h).Raised(delivery, deliver),
                    None: static () => IO.pure(unit))));

    private static readonly HostEvent<PersistentSettingsSavedEventArgs> s_rhinoSaves =
        Subscriptions.On<PersistentSettingsSavedEventArgs>(static handler => add_SettingsSaved(owner: null, handler), static handler => remove_SettingsSaved(owner: null, handler));

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod)]
    private static extern void add_SettingsSaved([UnsafeAccessorType("Rhino.RhinoApp, RhinoCommon")] object? owner, EventHandler<PersistentSettingsSavedEventArgs> value);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod)]
    private static extern void remove_SettingsSaved([UnsafeAccessorType("Rhino.RhinoApp, RhinoCommon")] object? owner, EventHandler<PersistentSettingsSavedEventArgs> value);
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class PersistentSettingsConfigurationProvider(Func<PersistentSettings> root) : ConfigurationProvider {
    public override void Load() => Data = new Dictionary<string, string?>(Rows(root(), []), StringComparer.OrdinalIgnoreCase);

    private static Seq<KeyValuePair<string, string?>> Rows(PersistentSettings settings, Seq<string> path)
        => toSeq(settings.Keys).Choose(key => Conversions.Present(settings.TryGetString(key, out string value) ? value : null).Map(held => KeyValuePair.Create(ConfigurationPath.Combine(path.Add(key)), (string?)held)))
            + toSeq(settings.ChildKeys).Choose(key => Conversions.Present(settings.TryGetChild(key, out PersistentSettings child), (Key: key, Child: child))).Bind(row => Rows(row.Child, path.Add(row.Key)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SettingAccess {
    private static readonly FrozenDictionary<Type, object> s_types = new Dictionary<Type, object> {
        [typeof(bool)] = new SettingAccess<bool>(
            static (settings, key, out value) => settings.TryGetBool(key, out value),
            Some<SettingRead<bool>>(static (settings, key, out value) => settings.TryGetDefault(key, out value)),
            static (settings, key, value) => settings.SetBool(key, value),
            static (settings, key, value) => settings.SetDefault(key, value)),
        [typeof(byte)] = new SettingAccess<byte>(
            static (settings, key, out value) => settings.TryGetByte(key, out value),
            Some<SettingRead<byte>>(static (settings, key, out value) => settings.TryGetDefault(key, out value)),
            static (settings, key, value) => settings.SetByte(key, value),
            static (settings, key, value) => settings.SetDefault(key, value)),
        [typeof(char)] = new SettingAccess<char>(
            static (settings, key, out value) => settings.TryGetChar(key, out value),
            Some<SettingRead<char>>(static (settings, key, out value) => settings.TryGetDefault(key, out value)),
            static (settings, key, value) => settings.SetChar(key, value),
            static (settings, key, value) => settings.SetDefault(key, value)),
        [typeof(int)] = new SettingAccess<int>(
            static (settings, key, out value) => settings.TryGetInteger(key, out value),
            Some<SettingRead<int>>(static (settings, key, out value) => settings.TryGetDefault(key, out value)),
            static (settings, key, value) => settings.SetInteger(key, value),
            static (settings, key, value) => settings.SetDefault(key, value)),
        [typeof(uint)] = new SettingAccess<uint>(
            static (settings, key, out value) => settings.TryGetUnsignedInteger(key, out value),
            None,
            static (settings, key, value) => settings.SetUnsignedInteger(key, value),
            static (settings, key, value) => settings.GetUnsignedInteger(key, value)),
        [typeof(double)] = new SettingAccess<double>(
            static (settings, key, out value) => settings.TryGetDouble(key, out value),
            Some<SettingRead<double>>(static (settings, key, out value) => settings.TryGetDefault(key, out value)),
            static (settings, key, value) => settings.SetDouble(key, value),
            static (settings, key, value) => settings.SetDefault(key, value)),
        [typeof(string)] = new SettingAccess<string>(
            static (settings, key, out value) => settings.TryGetString(key, out value),
            Some<SettingRead<string>>(static (settings, key, out value) => settings.TryGetDefault(key, out value)),
            static (settings, key, value) => settings.SetString(key, value),
            static (settings, key, value) => settings.SetDefault(key, value)),
        [typeof(string[])] = new SettingAccess<string[]>(
            static (settings, key, out value) => settings.TryGetStringList(key, out value),
            Some<SettingRead<string[]>>(static (settings, key, out value) => settings.TryGetDefault(key, out value)),
            static (settings, key, value) => settings.SetStringList(key, value),
            static (settings, key, value) => settings.SetDefault(key, value)),
        [typeof(KeyValuePair<string, string>[])] = new SettingAccess<KeyValuePair<string, string>[]>(
            static (settings, key, out value) => settings.TryGetStringDictionary(key, out value),
            None,
            static (settings, key, value) => settings.SetStringDictionary(key, value),
            static (settings, key, value) => settings.SetDefault(key, value)),
        [typeof(Guid)] = new SettingAccess<Guid>(
            static (settings, key, out value) => settings.TryGetGuid(key, out value),
            None,
            static (settings, key, value) => settings.SetGuid(key, value),
            static (settings, key, value) => settings.SetDefault(key, value)),
        [typeof(DateTime)] = new SettingAccess<DateTime>(
            static (settings, key, out value) => settings.TryGetDate(key, out value),
            Some<SettingRead<DateTime>>(static (settings, key, out value) => settings.TryGetDefault(key, out value)),
            static (settings, key, value) => settings.SetDate(key, value),
            static (settings, key, value) => settings.SetDefault(key, value)),
        [typeof(Color)] = new SettingAccess<Color>(
            static (settings, key, out value) => settings.TryGetColor(key, out value),
            Some<SettingRead<Color>>(static (settings, key, out value) => settings.TryGetDefault(key, out value)),
            static (settings, key, value) => settings.SetColor(key, value),
            static (settings, key, value) => settings.SetDefault(key, value)),
        [typeof(System.Drawing.Point)] = new SettingAccess<System.Drawing.Point>(
            static (settings, key, out value) => settings.TryGetPoint(key, out value),
            None,
            static (settings, key, value) => settings.SetPoint(key, value),
            static (settings, key, value) => settings.SetDefault(key, value)),
        [typeof(Point3d)] = new SettingAccess<Point3d>(
            static (settings, key, out value) => settings.TryGetPoint3d(key, out value),
            Some<SettingRead<Point3d>>(static (settings, key, out value) => settings.TryGetDefault(key, out value)),
            static (settings, key, value) => settings.SetPoint3d(key, value),
            static (settings, key, value) => settings.SetDefault(key, value)),
        [typeof(Size)] = new SettingAccess<Size>(
            static (settings, key, out value) => settings.TryGetSize(key, out value),
            Some<SettingRead<Size>>(static (settings, key, out value) => settings.TryGetDefault(key, out value)),
            static (settings, key, value) => settings.SetSize(key, value),
            static (settings, key, value) => settings.SetDefault(key, value)),
        [typeof(Rectangle)] = new SettingAccess<Rectangle>(
            static (settings, key, out value) => settings.TryGetRectangle(key, out value),
            Some<SettingRead<Rectangle>>(static (settings, key, out value) => settings.TryGetDefault(key, out value)),
            static (settings, key, value) => settings.SetRectangle(key, value),
            static (settings, key, value) => settings.SetDefault(key, value)),
    }.ToFrozenDictionary();

    public static Fin<SettingAccess<T>> Of<T>() where T : notnull
        => s_types.TryGetValue(typeof(T), out object? access) && access is SettingAccess<T> typed ? typed : Fault.Of(RhinoReason.Unsupported, typeof(T));

    public static SettingAccess<T> Choice<T>() where T : struct, Enum
        => new(
            static (settings, key, out value) => settings.TryGetEnumValue(key, out value),
            Some<SettingRead<T>>(Initial),
            static (settings, key, value) => settings.SetEnumValue(key, value),
            static (settings, key, value) => settings.GetEnumValue(key, value));

    private static bool Initial<T>(PersistentSettings settings, string key, out T value) where T : struct, Enum {
        bool found = settings.TryGetDefault(key, out int stored);
        value = (T)Enum.ToObject(typeof(T), stored);
        return found;
    }
}
