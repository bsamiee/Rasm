using System.Collections.Generic;
using System.IO.Enumeration;
using Rasm.Traversals;
using SuperLinq;

namespace Rasm.Storage.Files;

internal sealed partial class FolderInterpreter {
    internal Fin<IO<IO<long>>> ScanBlobs(Page page, Func<BlobMeta, IO<bool>> visit, int batchSize)
        => (page.Validated(), Fault.Unless(batchSize > 0, StorageReason.Invalid, batchSize))
            .Apply((valid, _) => FilePublication.Answered(_address.Root,
                IO.lift(() => _address.Confined(_address.Root))
                    .Bind(_ => valid.Limit.Exists(static count => count is 0)
                        ? IO.pure(0L)
                        : +Monad.recur((Cursor: valid.After, Visited: 0L), state => {
                            int take = valid.Limit.Map(max => (int)long.Min(batchSize, max - state.Visited)).IfNone(batchSize);
                            return take <= 0
                                ? IO.pure(Next.Done<(Option<string> Cursor, long Visited), long>(state.Visited))
                                : Listed(
                                        _address.Root,
                                        SearchOption.AllDirectories,
                                        static name => Some((Key: name, Part: unit)),
                                        new Page(valid.Prefix, state.Cursor, Some(take)),
                                        static (key, _, _, _, entry) => IO.pure(entry.Describe(key)))
                                    .Bind(batch => batch.IsEmpty
                                        ? IO.pure(Next.Done<(Option<string> Cursor, long Visited), long>(state.Visited))
                                        : VisitBatch(batch, visit, state.Visited)
                                            .Map(step => !step.Keep || batch.Count < take || valid.Limit.Exists(max => step.Visited >= max)
                                                ? Next.Done<(Option<string> Cursor, long Visited), long>(step.Visited)
                                                : Next.Loop<(Option<string> Cursor, long Visited), long>((Some(batch[^1].Key), step.Visited))));
                        }))).Map(IO.pure))
            .As();

    internal Fin<IO<IO<long>>> ScanBlobsUnordered(Option<string> prefix, Func<BlobMeta, IO<bool>> visit, Option<int> limit)
        => Fault.Unless(limit.ForAll(static count => count >= 0), StorageReason.Invalid, limit)
            .Map(_ => FilePublication.Answered(_address.Root, IO.lift(() => _address.Confined(_address.Root))
                .Bind(_ => limit.Exists(static count => count is 0) ? IO.pure(0L) : Unordered(prefix, visit, limit))).Map(IO.pure));

    private IO<long> Unordered(Option<string> prefix, Func<BlobMeta, IO<bool>> visit, Option<int> limit) {
        return use(() => EnumerateFiles(_address.Root, SearchOption.AllDirectories, prefix, None).GetEnumerator())
            .Bind(files => Monad.recur(0L, count => Step(files, count)).As())
            .Bracket()
            | @catch(static error => error.HasException<DirectoryNotFoundException>(), static _ => IO.pure(0L));

        IO<Next<long, long>> Step(IEnumerator<string> files, long count) {
            return IO.lift(files.MoveNext)
                .Bind(moved => moved ? Read(files.Current, prefix).Bind(Visited) : Done())
                | @catch(static error => error.HasException<DirectoryNotFoundException>(), _ => Done());

            IO<Next<long, long>> Done() => IO.pure(Next.Done<long, long>(count));

            IO<Next<long, long>> Visited(Option<BlobMeta> found)
                => found.Match(
                    Some: meta => visit(meta).Map(keep => keep && limit.ForAll(max => count + 1 < max)
                        ? Next.Loop<long, long>(checked(count + 1))
                        : Next.Done<long, long>(checked(count + 1))),
                    None: () => IO.pure(Next.Loop<long, long>(count)));
        }
    }

    private IO<Option<BlobMeta>> Read(string path, Option<string> prefix) {
        string key = Path.GetRelativePath(_address.Root, path).Replace(Path.DirectorySeparatorChar, '/');
        return prefix.ForAll(part => key.StartsWith(part, StringComparison.Ordinal))
            ? ReadListedItem((key, unit, path), static (held, _, _, _, entry) => IO.pure(entry.Describe(held)))
            : IO.pure(Option<BlobMeta>.None);
    }

    private static IO<(long Visited, bool Keep)> VisitBatch(Seq<BlobMeta> batch, Func<BlobMeta, IO<bool>> visit, long initial)
        => batch.FoldWhileM(
            (Visited: initial, Keep: true),
            (acc, meta) => visit(meta).Map(keep => {
                long next = checked(acc.Visited + 1);
                return keep
                    ? Next.Loop<(long Visited, bool Keep), (long Visited, bool Keep)>((next, true))
                    : Next.Done<(long Visited, bool Keep), (long Visited, bool Keep)>((next, false));
            }));

    private static FileSystemEnumerable<string> EnumerateFiles(FolderPath folder, SearchOption depth, Option<string> prefix, Option<string> after)
        => new(
            folder,
            static (ref entry) => entry.ToFullPath(),
            new EnumerationOptions {
                RecurseSubdirectories = depth is SearchOption.AllDirectories,
                IgnoreInaccessible = false,
                AttributesToSkip = FileAttributes.None,
            }) {
            ShouldIncludePredicate = static (ref entry) => !entry.IsDirectory && !FolderAddress.Hidden(entry.FileName),
            ShouldRecursePredicate = (ref entry) => !FolderAddress.Hidden(entry.FileName)
                && !entry.Attributes.HasFlag(FileAttributes.ReparsePoint)
                && Path.GetRelativePath(folder, entry.ToFullPath()).Replace(Path.DirectorySeparatorChar, '/') + '/' is var reach
                && prefix.ForAll(stated => stated.StartsWith(reach, StringComparison.Ordinal) || reach.StartsWith(stated, StringComparison.Ordinal))
                && after.ForAll(cursor => cursor.StartsWith(reach, StringComparison.Ordinal) || string.CompareOrdinal(reach, cursor) > 0),
        };

    private IO<Seq<TItem>> Listed<TPart, TItem>(FolderPath folder, SearchOption depth, Func<string, Option<(string Key, TPart Part)>> keyed, Page page,
        Func<string, TPart, FilePath, FileStream, SidecarEntry, IO<TItem>> item) {
        return IO.lift(() => _address.Confined(folder)).Bind(_ => page.Limit.Match(
            Some: limit => limit <= 0 ? IO.pure(Seq<TItem>()) : ListedBounded(folder, depth, Keyed, page.Prefix, page.After, limit, item),
            None: () => FilePublication.OffUi(IO.lift(() => toSeq(EnumerateFiles(folder, depth, page.Prefix, page.After)).Strict())
                    | @catch(static error => error.HasException<DirectoryNotFoundException>(), static _ => IO.pure(Seq<string>())))
                .Bind(files => toSeq(page.Ordered(files.Choose(Keyed), static row => row.Key)).ChooseM(row => ReadListedItem(row, item)))));

        Option<(string Key, TPart Part, string File)> Keyed(string file)
            => keyed(Path.GetRelativePath(folder, file).Replace(Path.DirectorySeparatorChar, '/')).Map(held => (held.Key, held.Part, File: file));
    }

    private IO<Seq<TItem>> ListedBounded<TPart, TItem>(FolderPath folder, SearchOption depth, Func<string, Option<(string Key, TPart Part, string File)>> keyed,
        Option<string> prefix, Option<string> after, int limit, Func<string, TPart, FilePath, FileStream, SidecarEntry, IO<TItem>> item)
        => +Monad.recur((Cursor: after, Collected: Seq<TItem>()), state => {
            int remaining = limit - state.Collected.Count;
            return remaining <= 0
                ? IO.pure(Next.Done<(Option<string> Cursor, Seq<TItem> Collected), Seq<TItem>>(state.Collected))
                : FilePublication.OffUi(IO.lift(() => SelectBoundedCandidates(folder, depth, keyed, prefix, state.Cursor, remaining))
                        | @catch(static error => error.HasException<DirectoryNotFoundException>(), static _ => IO.pure((Rows: Seq<(string Key, TPart Part, string File)>(), HasMore: false))))
                    .Bind(candidates => candidates.Rows.IsEmpty
                        ? IO.pure(Next.Done<(Option<string> Cursor, Seq<TItem> Collected), Seq<TItem>>(state.Collected))
                        : candidates.Rows.FoldM(state.Collected, (acc, row) => ReadListedItem(row, item).Map(found => found.Fold(acc, static (held, value) => held.Add(value))))
                            .Map(next => next.Count >= limit || !candidates.HasMore
                                ? Next.Done<(Option<string> Cursor, Seq<TItem> Collected), Seq<TItem>>(next)
                                : Next.Loop<(Option<string> Cursor, Seq<TItem> Collected), Seq<TItem>>((Some(candidates.Rows[^1].Key), next))));
        });

    private static (Seq<(string Key, TPart Part, string File)> Rows, bool HasMore) SelectBoundedCandidates<TPart>(FolderPath folder, SearchOption depth,
        Func<string, Option<(string Key, TPart Part, string File)>> keyed, Option<string> prefix, Option<string> after, int limit) {
        Seq<(string Key, TPart Part, string File)> ordered = toSeq(EnumerateFiles(folder, depth, prefix, after)
            .SelectMany(file => keyed(file).ToSeq())
            .Where(row => prefix.ForAll(stated => row.Key.StartsWith(stated, StringComparison.Ordinal))
                && after.ForAll(cursor => string.CompareOrdinal(row.Key, cursor) > 0))
            .PartialSortBy(int.CreateSaturating((long)limit + 1), static row => row.Key, StringComparer.Ordinal)).Strict();
        return (ordered.Take(limit), ordered.Count > limit);
    }

    private IO<Option<TItem>> ReadListedItem<TPart, TItem>((string Key, TPart Part, string File) row, Func<string, TPart, FilePath, FileStream, SidecarEntry, IO<TItem>> item)
        => IO.lift(FilePath.From(row.File)).Bind(path => OpenPinned(path)
                .Bind(opened => opened.Traverse(held => item(row.Key, row.Part, path, held.Stream, held.Entry)).As())
                .Bracket())
            | @catch(FilePublication.Missing, static _ => IO.pure(Option<TItem>.None));
}
