using System.Collections.Generic;
using Grasshopper2.Doc;
using Grasshopper2.Framework;
using GrasshopperIO.DataBase;
using Rasm.RhinoCommon;
using Rasm.Storage.Files;

namespace Rasm.Grasshopper.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union DefinitionSource(FilePath, Stream, Archive, SessionEntry, Snippet, ClipboardKind, DefinitionFragment, Grasshopper1Content, Document, IO<Document>) {
    internal bool Borrowed => this is Document or IO<Document>;

    private sealed class InstanceMatcher(Action<Node, Node>? matched = null) : NodeMatcher {
        private readonly DocumentIO.ObjectNodeMatcher _objects = new();

        public override bool Find(Node baseNode, IReadOnlyList<Node> potentialMatches, out int matchingIndex) {
            _ = _objects.Find(baseNode, potentialMatches, out matchingIndex);
            if (matchingIndex >= 0) {
                matched?.Invoke(baseNode, potentialMatches[matchingIndex]);
            }
            return true;
        }
    }

    public static IO<GrasshopperIO.DataBase.Differences> Compare(DefinitionSource before, DefinitionSource after, EqualityLevel level = EqualityLevel.ItemData)
        => from comparison in IO.lift(Conversions.Known(level))
           from first in DefinitionFiles.Objects(before)
           from second in DefinitionFiles.Objects(after)
           from changes in ArchiveFiles.Read(() => Try.lift(() => Node.FindDifferences(first, second, comparison, new InstanceMatcher())).Run()
               .BindFail(error => comparison is EqualityLevel.ItemData && (error.HasException<ArgumentOutOfRangeException>() || error.HasException<NullReferenceException>())
                   ? Try.lift(() => ComparedValues(first, second)).Run() : error)
               .MapFail(error => Fault.Contextualize(error, RhinoReason.Unreadable, comparison)))
           select changes;

    private static GrasshopperIO.DataBase.Differences ComparedValues(Node first, Node second) {
        static bool SamePath(GrasshopperIO.AbsRelPaths? a, GrasshopperIO.AbsRelPaths? b)
            => ReferenceEquals(a, b) || a is not null && b is not null && a.HasAbsolute == b.HasAbsolute && a.HasRelative == b.HasRelative && a.Equals(b);

        static bool Equal(Value left, Value right)
            => (left.RawData, right.RawData) switch {
                (System.Numerics.Complex a, System.Numerics.Complex b) => a.Equals(b),
                (GrasshopperIO.AbsRelPaths a, GrasshopperIO.AbsRelPaths b) => SamePath(a, b),
                (GrasshopperIO.AbsRelPaths[] a, GrasshopperIO.AbsRelPaths[] b) => a.Length == b.Length && a.Zip(b).All(static pair => SamePath(pair.First, pair.Second)),
                _ => Value.AreIndentical(left, right),
            };

        ImmutableArray<GrasshopperIO.DataBase.Difference>.Builder values = ImmutableArray.CreateBuilder<GrasshopperIO.DataBase.Difference>();
        void Matched(Node before, Node after)
            => values.AddRange(from item in before.Items
                               let other = after.FindItem(item.Name)
                               where other is not null && !Equal(item.Value, other)
                               let path = before.FindParents(static _ => true).Prepend(before).TakeWhile(node => !ReferenceEquals(node, first))
                                   .Reverse().Select(static node => node.Name).Append(item.Name)
                               select GrasshopperIO.DataBase.Difference.CreateDifferentItem(new([.. path]), before, after, item, new(item.Name, other)));

        Matched(first, second);
        GrasshopperIO.DataBase.Differences structure = Node.FindDifferences(first, second, EqualityLevel.ItemNames, new InstanceMatcher(Matched));
        return values.Count is 0 ? structure : new([.. values, .. Enum.GetValues<DifferenceType>().SelectMany(structure.Iterate)]);
    }

}
