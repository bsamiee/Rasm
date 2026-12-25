using System.Globalization;
using System.Text.Json.Nodes;
using LanguageExt.Traits.Domain;

namespace Rasm.Imaging.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MaterialStep(string Place, MaterialStage Stage) {
    public Seq<MaterialStep> With { get; init; }
}

public sealed class MaterialDesign : DomainType<MaterialDesign, string>, IEquatable<MaterialDesign> {
    private readonly JsonObject _root;
    private readonly string _text;

    private MaterialDesign(JsonObject root, Seq<MaterialStep> steps) => (_root, _text, Steps) = (root, root.ToJsonString(), steps);

    public Seq<MaterialStep> Steps { get; }

    public static Fin<MaterialDesign> From(string value)
        => Try.lift(() => JsonNode.Parse(value)).Run().Bind(static node => node is JsonObject root ? Read(root) : Fault.Of(ImagingReason.Malformed, node));

    public string To() => _text;

    public bool Equals(MaterialDesign? other) => string.Equals(_text, other?._text, StringComparison.Ordinal);

    public override bool Equals(object? obj) => obj is MaterialDesign other && Equals(other);

    public override int GetHashCode() => _text.GetHashCode(StringComparison.Ordinal);

    // --- [READING]

    private sealed record Spot(JsonNode? Node, MaterialStage? Stage, MaterialPreset? Preset, string Within, Seq<(string Key, Func<string, int> Order)> Keys) {
        internal Spot Into(string segment) {
            (string head, string index) = segment.TrimEnd(']').Split('[') is [var name, var entry] ? (name, entry) : (segment, "");
            JsonNode? held = Child(Node, head);
            return Stage is null || head is "with" ? Step(head, index, held) : Part(Stage, segment, head, index, held);
        }

        private Spot Step(string head, string index, JsonNode? rows) {
            JsonNode? step = Child(rows, index);
            MaterialStage? stage = Optional((string?)Child(step, "stage")).Bind(static name => MaterialListing.Current.Stage($"material_{name}")).ToNullable();
            return new(step, stage, Based(step, stage), "", Keys + Seq((head, Ordered(Stage)), (index, Position)));
        }

        private Spot Part(MaterialStage stage, string segment, string head, string index, JsonNode? held) {
            string Entry(int at) => Preset?.Names.GetValueOrDefault($"{Within}{head}[{at}]") ?? string.Create(CultureInfo.InvariantCulture, $"{at}");
            string entry = parseInt(index).Map(Entry).IfNone("");
            JsonNode? node = index.Length is 0 ? held : Child(held, entry);
            MaterialStage? part = MaterialDesign.Part(stage, segment).ToNullable();
            Seq<(string, Func<string, int>)> keys = Keys.Add((head, Ordered(stage)));
            return Based(node, part) is { } preset
                ? new(node, part, preset, "", index.Length is 0 ? keys : keys.Add((entry, Entries)))
                : new(node, part, Preset, $"{Within}{segment}.", index.Length is 0 ? keys : keys.Add((entry, Entries)));

            int Entries(string key) => Range(0, stage.Parts.Length).Find(at => string.Equals(Entry(at), key, StringComparison.Ordinal)).IfNone(int.MaxValue);
        }

        private static JsonNode? Child(JsonNode? node, string key)
            => node switch {
                JsonObject held => held[key],
                JsonArray rows => Position(key) is var at && at < rows.Count ? rows[at] : null,
                _ => null,
            };

        private static MaterialPreset? Based(JsonNode? node, MaterialStage? stage)
            => Name(node).Map(name => Optional(stage).Bind(held => toSeq(held.Presets).Find(preset => string.Equals(preset.Name, name, StringComparison.Ordinal)))
                .IfNone(static () => new MaterialPreset("", ImmutableDictionary<string, ImmutableArray<double>>.Empty))).ToNullable();

        private static int Position(string key) => parseInt(key).IfNone(int.MaxValue);

        private static Func<string, int> Ordered(MaterialStage? stage)
            => key => key switch {
                "formed" or "stage" => -4,
                "name" => -3,
                "source" => -2,
                "base" => -1,
                "on" => int.MaxValue - 1,
                "with" => int.MaxValue,
                _ => stage?.Parameters.TakeWhile(parameter => !string.Equals(parameter.Path.Split('.', '[')[0], key, StringComparison.Ordinal)).Count() ?? 0,
            };
    }

    private static Fin<MaterialDesign> Read(JsonObject root)
        => Seq("formed", "weathered").Traverse(group => Listed(group, root[group])).As().Map(steps => new MaterialDesign(root, steps.Flatten()));

    private static Fin<Seq<MaterialStep>> Listed(string place, JsonNode? rows)
        => rows is not (null or JsonArray) ? Fault.Of(ImagingReason.Unsupported, place)
            : toSeq(rows as JsonArray ?? []).Map((row, index) => (Row: row, Place: string.Create(CultureInfo.InvariantCulture, $"{place}[{index}]"))).Traverse(static held =>
                from stage in Optional((string?)held.Row?["stage"]).Bind(static name => MaterialListing.Current.Stage($"material_{name}")).ToFin(Fault.Of(ImagingReason.Missing, held.Place))
                from second in Listed($"{held.Place}.with", held.Row?["with"])
                select new MaterialStep(held.Place, stage) { With = second }).As();

    internal static Option<MaterialStage> Part(MaterialStage stage, string path)
        => toSeq(stage.Parts).Find(part => string.Equals(part.Path, path, StringComparison.Ordinal)).Bind(static part => MaterialListing.Current.Stage(part.Part));

    private static Option<string> Name(JsonNode? node) => Optional((string?)(node is JsonObject held ? held["base"] : node is JsonValue value && value.TryGetValue(out string? _) ? value : null));

    private Spot At(string place) => toSeq(place.Split('.')).Fold(new Spot(_root, null, null, "", []), static (spot, segment) => spot.Into(segment));

    public Option<string> Base(string place) => Name(At(place).Node);

    public Option<(MaterialStep Step, string Path, MaterialParameter Parameter)> Control(string place)
        => Flat(Steps).Choose(step => toSeq(step.Stage.Parameters).Find(parameter => string.Equals($"{step.Place}.{parameter.Path}", place, StringComparison.Ordinal))
            .Map(parameter => (step, parameter.Path, parameter))).Head;

    private static Seq<MaterialStep> Flat(Seq<MaterialStep> steps) => steps.Bind(static step => step.Cons(Flat(step.With)));

    public Option<Arr<double>> Lanes(MaterialStep step, string path, MaterialParameter parameter) {
        Spot spot = At($"{step.Place}.{path}");
        return spot.Node switch {
            JsonArray lanes => Some(toArr(lanes.Select(static lane => (double)lane!))),
            JsonValue value when value.TryGetValue(out string? name) => toSeq(parameter.Cases).Find(held => string.Equals(Named(parameter, held), name, StringComparison.Ordinal)).Map(static held => toArr([(double)held.Value])),
            JsonValue value => Some(toArr([(double)value])),
            JsonObject => None,
            null => Some(Standard(spot, parameter)),
            _ => None,
        };
    }

    public Arr<double> Standard(MaterialStep step, string path, MaterialParameter parameter) => Standard(At($"{step.Place}.{path}"), parameter);

    private static Arr<double> Standard(Spot spot, MaterialParameter parameter)
        => toArr(spot.Preset?.Values.TryGetValue(spot.Within.TrimEnd('.'), out ImmutableArray<double> stated) is true ? stated : Enumerable.Repeat(0d, parameter.Lanes));

    public static string Named(MaterialParameter parameter, MaterialCase held)
        => held.Name[(parameter.Cases.Select(static row => row.Name).Aggregate(static (shared, next) => shared[..shared.AsSpan().CommonPrefixLength(next)]).LastIndexOf('_') + 1)..];

    // --- [EDITING]

    public Fin<MaterialDesign> Edit(string place, JsonNode? value) => Read(Placed(_root, At(place).Keys, value) as JsonObject ?? []);

    private static JsonNode? Placed(JsonNode? node, Seq<(string Key, Func<string, int> Order)> keys, JsonNode? value) {
        return (keys, node) switch {
            ([], _) => value?.DeepClone(),
            ([var (key, order), ..], JsonArray rows) => Kept(new JsonArray([.. rows.Append(null).Select((row, index) => order(key) == index ? Placed(row, keys.Tail, value) : row?.DeepClone())
                .Where(static row => row is not null)])),
            (_, JsonValue named) => Placed(new JsonObject { ["base"] = named.DeepClone() }, keys, value),
            ([var (key, order), ..], var held) => Kept(new JsonObject(Inserted(toSeq(held as JsonObject ?? []).Map(static row => KeyValuePair.Create(row.Key, row.Value?.DeepClone())), key, order,
                Placed((held as JsonObject)?[key] ?? (key is "formed" or "weathered" or "with" ? new JsonArray() : null), keys.Tail, value)))),
        };

        static Seq<KeyValuePair<string, JsonNode?>> Inserted(Seq<KeyValuePair<string, JsonNode?>> rows, string key, Func<string, int> order, JsonNode? next)
            => next is null ? rows.Filter(row => !string.Equals(row.Key, key, StringComparison.Ordinal))
                : rows.Exists(row => string.Equals(row.Key, key, StringComparison.Ordinal))
                    ? rows.Map(row => string.Equals(row.Key, key, StringComparison.Ordinal) ? KeyValuePair.Create(key, (JsonNode?)next) : row)
                    : rows.Partition(row => order(row.Key) < order(key)) switch { (var before, var after) => before.Add(KeyValuePair.Create(key, (JsonNode?)next)) + after };

        static JsonNode? Kept(JsonNode node)
            => node switch {
                JsonObject { Count: 0 } or JsonArray { Count: 0 } => null,
                JsonObject { Count: 1 } held when held["base"] is { } named => named.DeepClone(),
                _ => node,
            };
    }
}
