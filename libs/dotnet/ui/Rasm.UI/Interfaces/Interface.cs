using System.Collections.Generic;
using System.Globalization;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Text.Json;
using System.Text.RegularExpressions;
using Jeffijoe.MessageFormat;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Mounting;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using SuperLinq;

namespace Rasm.UI.Interfaces;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Interface<TState>(params Seq<Tool<TState>> Tools) where TState : notnull {

    // --- [DECLARATION]

    public Seq<Pane<TState>> Panes { get; init; }
    public Seq<Row<TState>> Commands { get; init; }
    public Option<Func<TState, Seq<FileSystemInfo>, Fin<IO<Unit>>>> Dropped { get; init; }
    public Place ToolsAt { get; init; } = new Place.Panel();
    public Place NoticesAt { get; init; } = new Place.Floating(UnitPoint.Top);
    public Switcher Switcher { get; init; } = new();
    public bool Collapses { get; init; } = true;
    public Option<Shortcut> Hide { get; init; }
    public Option<Shortcut> Search { get; init; }
    public Func<Snapshot<TState>, Theme, Theme> Theme { get; init; } = static (_, host) => host;
    public Option<Arrangement> SearchArrangement { get; init; }
    public Func<TState, SessionView, Option<IO<Unit>>, Option<IO<Unit>>> Cancel { get; init; } = static (_, _, unhide) => unhide;
    public Option<LivePicturePolicy> LivePictures { get; init; }
    public Messages Messages { get; init; } = Messages.Of(typeof(TState).Assembly);

    // --- [CHECKS]

    private static readonly Opened s_opened = new();

    public Fin<Interface<TState>> Checked {
        get {
            Seq<(Seq<(KeyName Key, KeyModifiers Modifiers)> Chord, Option<string> Name)> global = [
                .. Hide.Map(static keys => (keys.Sequence, Some(nameof(Hide)))).ToSeq(),
                .. Search.Map(static keys => (keys.Sequence, Some(nameof(Search)))).ToSeq(),
            ];
            Seq<Seq<Row<TState>>> scopes = Placed;
            int commands = scopes.Count;
            Seq<Fin<Unit>> pages = scopes.Add(Commands).Map((rows, index) => {
                Seq<Row<TState>> all = Within(rows).Strict();
                Seq<Seq<Row<TState>>> sets = toSeq(all.OfType<Group<TState>>()).Map(Members).Add(rows);
                return Repeated(all.Choose(Chorded) + (index == commands ? global : []))
                    + sets.Bind(static siblings => Repeated(siblings.Filter(static row => row.Name.IsSome).Map(static row => (row.Key, row.Name))))
                    + toSeq(all.OfType<Field<TState>>()).Choose(static member => member.Form.Map(form =>
                        Fault.Unless(form.Takes(member.Read(s_opened).Shape), UIReason.Unfit, member.Name.IfNone(member.Property.Name))));
            }).Flatten();
            return (pages + Panes.Bind(static pane => pane.Tools)
                .Filter(name => !Tools.Exists(tool => string.Equals(tool.Name, name, StringComparison.Ordinal)))
                .Map(static Fin<Unit> (name) => Fault.Of(UIReason.Missing, name)))
                .Traverse(static check => check).As().Map(_ => this);
        }
    }

    // --- [PAGES]

    internal Seq<Row<TState>> Rows(SessionView view)
        => Tools.Map(static Row<TState> (tool) => new Group<TState>([.. Grouped(tool.Groups), .. tool.Actions]) { Name = tool.Name, Icon = tool.Icon, Help = tool.Help, Shown = tool.Shown })
            + Panes.Map(Row<TState> (pane) => new Group<TState>([.. pane.Open.ToSeq(), .. Grouped(pane.Groups)]) { Name = pane.Name, Shown = state => pane.Shown(state, view) })
            + Commands;

    internal static Seq<Group<TState>> Grouped(Seq<Group<TState>> groups) => groups.IsEmpty ? Group.Derived<TState>() : groups;

    internal Seq<Tool<TState>> Shown(Snapshot<TState> snapshot) => Tools.Filter(tool => snapshot.Targets.Head.Map(tool.Shown).IfNone(noneValue: true));

    internal Option<Tool<TState>> Page(Snapshot<TState> snapshot, Option<Key> chosen) {
        Seq<Tool<TState>> shown = Shown(snapshot);
        return chosen.Bind(key => shown.Find(tool => tool.Key == key)) || shown.Head;
    }

    internal bool Shows(Pane<TState> pane, Snapshot<TState> snapshot, Key chosen)
        => pane.Tools.IsEmpty || Page(snapshot, chosen).Exists(tool => pane.Tools.Exists(name => string.Equals(name, tool.Name, StringComparison.Ordinal)));

    private Seq<Seq<Row<TState>>> Placed
        => Tools.Map(static Seq<Row<TState>> (tool) => [.. tool.Groups, .. tool.Actions])
            + Panes.Map(static Seq<Row<TState>> (pane) => [.. pane.Groups, .. pane.Open.ToSeq()]);

    internal static Seq<Row<TState>> Within(Seq<Row<TState>> rows)
        => rows.Bind(static row => row switch {
            Group<TState> group => Seq<Row<TState>>(group) + Within(Members(group)),
            Field<TState> field => Seq<Row<TState>>(field) + Within([
                .. field.Folded.ToSeq(), .. field.Read(s_opened).Inner, .. field.Actions, .. field.Action.Map(static action => action.Command).ToSeq(),
            ]),
            Command<TState> or Display<TState> => Seq(row),
        });

    internal static Seq<Row<TState>> Members(Group<TState> group) => [.. group.Rows, .. group.On.ToSeq(), .. group.Actions];

    private static Option<(Seq<(KeyName Key, KeyModifiers Modifiers)> Chord, Option<string> Name)> Chorded(Row<TState> row)
        => row.Keys.Map(keys => (keys.Sequence, row.Name));

    private static Seq<Fin<Unit>> Repeated<TKey>(Seq<(TKey Key, Option<string> Name)> held) where TKey : notnull
        => toSeq(held.GroupBy(static pair => pair.Key))
            .Filter(static same => same.Skip(1).Any())
            .Map(static Fin<Unit> (same) => Fault.Of(UIReason.Repeated, (same.Key, toSeq(same).Choose(static pair => pair.Name).Strict())));

    private sealed record Opened : FieldReader<TState, (StateShape Shape, Seq<Row<TState>> Inner)> {
        public override (StateShape Shape, Seq<Row<TState>> Inner) Read<T>(Field<TState, T> field) => (StateShape.Of<T>(), Seq<Row<TState>>());

        public override (StateShape Shape, Seq<Row<TState>> Inner) Read<T>(Items<TState, T> items)
            => (StateShape.Of<Seq<T>>(), [.. items.Selected.ToSeq(), .. items.Added.ToSeq()]);
    }
}

public sealed record LivePicturePolicy(int Concurrency, int DragBudget, int CacheCapacity, Metric PrefetchMargin) {
    public static LivePicturePolicy Default { get; } = new(4, 4, 256, new Metric.Points(200f));
}

public sealed record Switcher {
    public Arrangement Arrangement { get; init; } = new Arrangement.Icons();
    public Side Side { get; init; } = Side.Top;
}

public sealed record Tool<TState>(string Name, params Seq<Group<TState>> Groups) where TState : notnull {
    public Func<TState, Option<Hue>> Hue { get; init; } = static _ => None;
    public Option<Icon> Icon { get; init; }
    public Option<string> Help { get; init; }
    public Seq<Command<TState>> Actions { get; init; }
    public Func<TState, bool> Shown { get; init; } = static _ => true;

    public Key Key => new Key.Named(Name);
}

public sealed record Pane<TState>(string Name, Place Place, params Seq<Group<TState>> Groups) where TState : notnull {
    public Option<Field<TState, bool>> Open { get; init; }
    public Seq<string> Tools { get; init; }
    public Func<TState, SessionView, bool> Shown { get; init; } = static (_, _) => true;
    public bool WhileHidden { get; init; }
    public Sizing Height { get; init; } = Sizing.Content;
    public Arrangement Arrangement { get; init; } = new Arrangement.Form();
    public Option<Tier> Tier { get; init; }
    public Option<Entrance> Entrance { get; init; }
    public Sizing Width { get; init; } = Sizing.Content;
    public bool Captured { get; init; }
}

public sealed record Question<TAnswer>(string Title, TAnswer Initial, params Seq<Group<TAnswer>> Groups) where TAnswer : notnull {
    public Option<string> Accept { get; init; }
    public Emphasis Emphasis { get; init; } = Emphasis.Primary;
}

public sealed record Toast(string Text) {
    public Option<Hue> Hue { get; init; }
    public Option<Progress> Progress { get; init; }
    public Option<(string Name, IO<Unit> Run)> Action { get; init; }

    internal NodaTime.Duration Lifetime(Waits waits) => NodaTime.Duration.Max(waits.Reading.Least, waits.Reading.Each * Text.Length);
}

public closed record Place {
    public sealed record Panel : Place;

    public sealed record Beside(Option<Key> Source = default) : Place;

    public sealed record Floating(UnitPoint At) : Place {
        public Region Region { get; init; } = Region.Stage;
        public bool Movable { get; init; }
    }

    public sealed record Pointer : Place;

    public sealed record Modal : Place;
}

[SmartEnum]
public sealed partial class Region {
    public static readonly Region Stage = new();
    public static readonly Region Active = new();
    public static readonly Region Each = new();
}

public closed record MessageArg(string Name) {
    public sealed record Number(string Name, double Value) : MessageArg(Name);
    public sealed record Text(string Name, string Value) : MessageArg(Name);

    public static implicit operator MessageArg((string Name, double Value) arg) => new Number(arg.Name, arg.Value);
    public static implicit operator MessageArg((string Name, int Value) arg) => new Number(arg.Name, arg.Value);
    public static implicit operator MessageArg((string Name, string Value) arg) => new Text(arg.Name, arg.Value);
}

public sealed partial record Messages(Func<CultureInfo, string, Option<string>> Pattern) {

    // --- [READING]

    private static readonly CultureInfo s_keys = CultureInfo.GetCultureInfo("en");
    private static readonly MessageFormatter s_formatter = new();
    private static readonly ConditionalWeakTable<Assembly, Messages> s_read = [];
    private static readonly Messages s_library = Read(typeof(Messages).Assembly);

    public static Messages Of(Assembly assembly) => s_read.GetValue(assembly, static held => held == typeof(Messages).Assembly ? s_library : Read(held) | s_library);

    public static Messages operator |(Messages first, Messages then) => new((culture, text) => first.Pattern(culture, text) || then.Pattern(culture, text));

    [GeneratedRegex(@"(?:^|[./])messages[./](?<culture>[\w-]+)\.json$", RegexOptions.CultureInvariant)]
    private static partial Regex Resource { get; }

    private static Messages Read(Assembly assembly) {
        FrozenDictionary<string, FrozenDictionary<string, string>> tables = toSeq(assembly.GetManifestResourceNames())
            .Choose(static name => Resource.Match(name) switch {
                { Success: true } found => Some((Name: name, Culture: found.Groups["culture"].Value)),
                _ => None,
            })
            .ToFrozenDictionary(
                static held => held.Culture,
                held => Optional(assembly.GetManifestResourceStream(held.Name))
                    .Bind(static stream => stream.Using(static owned => Optional(JsonSerializer.Deserialize<Dictionary<string, string>>(owned))))
                    .Map(static words => words.ToFrozenDictionary(StringComparer.Ordinal))
                    .IfNone(FrozenDictionary<string, string>.Empty),
                StringComparer.OrdinalIgnoreCase);
        return new((culture, text) => Optional(tables.GetValueOrDefault(culture.Name)).Bind(table => Optional(table.GetValueOrDefault(text))));
    }

    // --- [WRITING]

    public string Write(CultureInfo culture, string text, params Seq<MessageArg> arguments)
        => s_formatter.FormatMessage(
            toSeq(SuperEnumerable.Generate(culture, static held => held.Parent).TakeWhile(static held => !held.Equals(CultureInfo.InvariantCulture)).Append(s_keys).Distinct())
                .Choose(held => Pattern(held, text))
                .Head
                .IfNone(text),
            arguments.ToDictionary(static argument => argument.Name, static object? (argument) => argument switch {
                MessageArg.Number number => number.Value,
                MessageArg.Text word => word.Value,
            }, StringComparer.Ordinal),
            culture);
}
