using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;
using System.Text;
using System.Text.Json;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Compute;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("One value as a server writes it, the name of its type and its JSON")]
public sealed record GrasshopperItem(string Type, string Data);

internal sealed record TreeWire(string ParamName, OrderedDictionary<string, GrasshopperItem?[]> InnerTree);

[Description("Values of one input or output of a definition, in branches. An output goes into another definition as it is")]
public sealed record GrasshopperTree {
    private readonly Seq<(Seq<int> Path, Seq<Option<object>> Items)> _branches;

    private GrasshopperTree(Seq<(Seq<int> Path, Seq<Option<object>> Items)> branches) => _branches = branches.Strict();

    public static GrasshopperTree Of<T>(params Seq<T> values) where T : notnull => OfBranches([(Path: Seq(0), Items: values.Map(static value => Some(value)))]);

    [Description("A path is the numbers Grasshopper writes in braces, and None an empty place in a branch")]
    public static GrasshopperTree OfBranches<T>(Seq<(Seq<int> Path, Seq<Option<T>> Items)> branches) where T : notnull
        => new(branches.Map(static branch => (branch.Path, branch.Items.Map(static item => item.Map(static value => (object)value)).Strict())));

    [Description("Every value of every branch in order")]
    public Fin<Seq<T>> Values<T>() where T : notnull => Branches<T>().Map(static branches => branches.Bind(static branch => branch.Items.Somes()).Strict());

    public Fin<Seq<(Seq<int> Path, Seq<Option<T>> Items)>> Branches<T>() where T : notnull
        => Calls.Each(_branches, static (branch, _) => Calls.Each(branch.Items, (item, index) => item.Traverse(held => (held switch {
            T value => value,
            GrasshopperItem { Data: var data } => ComputeJson.Parsed(Encoding.UTF8.GetBytes(data)).Bind(static json => ComputeJson.Read<T>(json)),
            _ => Fault.Of(RhinoReason.Mismatched, (held.GetType(), typeof(T))),
        }).MapFail(error => Fault.Of(RhinoReason.Mismatched, (Written(branch.Path), index, typeof(T)), inner: error))).As())
            .Map(items => (branch.Path, items.Strict())));

    // --- [WIRE]

    internal int Release => _branches.Bind(static branch => branch.Items.Somes()).Fold(0, static (release, value) => int.Max(release, ComputeJson.Release(value)));

    internal Fin<TreeWire> Wire(string name, int rhinoVersion, Func<GrasshopperItem, Fin<Unit>> admitted)
        => Calls.Each(_branches, (branch, _) => (
                Fault.Unless(!branch.Path.IsEmpty && branch.Path.ForAll(static at => at >= 0), RhinoReason.Unqualified, (name, branch.Path)),
                Calls.Each(branch.Items, (item, index) => item.Traverse(value => Item(value, rhinoVersion).Bind(made => admitted(made).Map(_ => made))
                    .MapFail(error => Fault.Of(RhinoReason.Unwritable, (name, Written(branch.Path), index), inner: error))).As()))
            .Apply((_, items) => (Path: Written(branch.Path), Items: items.Map(static item => item.ValueUnsafe()).ToArray())).As())
            .Bind(static rows => Conversions.Unique(rows, static row => row.Path, StringComparer.Ordinal))
            .Map(rows => new TreeWire(name, new OrderedDictionary<string, GrasshopperItem?[]>(rows.Map(static row => KeyValuePair.Create(row.Path, row.Items)), StringComparer.Ordinal)));

    internal static Fin<GrasshopperTree> Read(TreeWire wire)
        => toSeq(wire.InnerTree).Traverse(static branch => toSeq((branch.Key.Trim('{', '}', ' ') switch { [.. var ended, ';'] => ended, var open => open }).Split(';', StringSplitOptions.TrimEntries))
                .Traverse(part => int.TryParse(part, NumberStyles.None, CultureInfo.InvariantCulture, out int at) ? Fin.Succ(at) : Fault.Of(RhinoReason.Unqualified, branch.Key)).As()
                .Map(path => (path.Strict(), toSeq(branch.Value).Map(static item => Optional<object>(item)))))
            .As().Map(static branches => new GrasshopperTree(branches));

    private static string Written(Seq<int> path) => $"{{{string.Join(';', path.Map(static at => at.ToString(CultureInfo.InvariantCulture)))}}}";

    private static Fin<GrasshopperItem> Item(object value, int rhinoVersion)
        => value is GrasshopperItem held
            ? held
            : ComputeJson.Written(value, rhinoVersion).Map(json => new GrasshopperItem((value is RhinoArchive ? typeof(CommonObject) : value.GetType()).ToString(), Encoding.UTF8.GetString(json)));
}
