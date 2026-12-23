using System.Collections.Generic;
using System.IO.Enumeration;
using Rasm.Storage.Serialization;
using Rasm.Traversals;
using SuperLinq;

namespace Rasm.Storage.Files;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed partial class FolderInterpreter {
    private readonly record struct ListedFile(string Key, string Path, bool Directory);

    protected internal override Fin<Execution<long>> ScanBlobs(Page page, Func<BlobMeta, IO<bool>> continueAfter)
        => page.Validated().Map(valid => Execution.Direct(Visit(valid, continueAfter, ordered: true)));

    internal Fin<Execution<long>> ScanBlobsUnordered(Option<string> prefix, Func<BlobMeta, IO<bool>> continueAfter, Option<int> limit)
        => Fault.Unless(limit.ForAll(static count => count >= 0), StorageReason.Invalid, limit)
            .Map(_ => Execution.Direct(Visit(new Page(Prefix: prefix, Limit: limit), continueAfter, ordered: false)));

    private IO<long> Visit(Page page, Func<BlobMeta, IO<bool>> continueAfter, bool ordered)
        => InFolder(_address.Root, 0L, page.Limit,
            () => BlobFiles(page, ordered).FoldWhileM(0L, (count, file) => ReadBlobMeta(file).Bind(found => found.Match(
                Some: row => continueAfter(row).Map(more => more && page.Limit.ForAll(max => count + 1 < max)
                    ? Next.Loop<long, long>(checked(count + 1))
                    : Next.Done<long, long>(checked(count + 1))),
                None: () => IO.pure(Next.Loop<long, long>(count))))));

    protected internal override Fin<Execution<Seq<BlobMeta>>> ListBlobs(Page page)
        => Execution.Direct(InFolder(_address.Root, Seq<BlobMeta>(), page.Limit,
            () => Collect(BlobFiles(page, ordered: true), page.Limit, ReadBlobMeta)));

    private IO<Seq<TResult>> Documents<TResult>(FolderPath folder, Page page,
        Func<string, CodecKind, FilePath, FileStream, SidecarEntry, IO<TResult>> selected)
        => InFolder(folder, Seq<TResult>(), page.Limit, () => Collect(
            Enumerated(folder, folder, new Page(), descendants: false)
                .SelectMany(file => FolderAddress.Document(file.Key).Map(heading => (File: file, heading.Key, heading.Kind, heading.Order)).ToSeq())
                .Where(row => Admitted(row.Key, page) && File.Exists(Path.ChangeExtension(row.File.Path, row.Kind.Key)))
                .GroupBy(static row => row.Key, StringComparer.Ordinal)
                .OrderBy(static rows => rows.Key, StringComparer.Ordinal),
            page.Limit,
            rows => rows.OrderBy(static row => row.Order)
                .FoldWhileM(Option<TResult>.None, (absent, row) => ReadListed(row.File.Path,
                        (path, stream, held) => selected(row.Key, row.Kind, path, stream, held))
                    .Map(found => found.IsSome
                        ? Next.Done<Option<TResult>, Option<TResult>>(found)
                        : Next.Loop<Option<TResult>, Option<TResult>>(absent)))));

    private IO<TResult> InFolder<TResult>(FolderPath folder, TResult empty, Option<int> limit, Func<IO<TResult>> work)
        => limit.Exists(static count => count <= 0)
            ? IO.pure(empty)
            : FilePublication.OffUi(FilePublication.Answered(folder, IO.lift(() => _address.Confined(folder)).Bind(_ => work())));

    private static IO<Seq<TResult>> Collect<TSource, TResult>(IEnumerable<TSource> rows, Option<int> limit, Func<TSource, IO<Option<TResult>>> read)
        => rows.FoldWhileM(Seq<TResult>(), (values, row) => read(row).Map(found => found.Match(
            Some: value => limit.Exists(max => values.Count + 1 >= max)
                ? Next.Done<Seq<TResult>, Seq<TResult>>(values.Add(value))
                : Next.Loop<Seq<TResult>, Seq<TResult>>(values.Add(value)),
            None: () => Next.Loop<Seq<TResult>, Seq<TResult>>(values))));

    private IO<Option<BlobMeta>> ReadBlobMeta(ListedFile file)
        => ReadListed(file.Path, (_, _, held) => IO.pure(held.Describe(file.Key)));

    private IO<Option<TResult>> ReadListed<TResult>(string file, Func<FilePath, FileStream, SidecarEntry, IO<TResult>> read)
        => IO.lift(FilePath.From(file)).Bind(path =>
                Pinned(path, held => read(path, held.Stream, held.Entry)))
            | @catch(FilePublication.Missing, static _ => IO.pure(Option<TResult>.None));

    private IEnumerable<ListedFile> BlobFiles(Page page, bool ordered)
        => (ordered
                ? SuperEnumerable.TraverseDepthFirst(new ListedFile("", _address.Root, Directory: true), node => node.Directory
                    ? Enumerated(_address.Root, FolderPath.Of(node.Path), page, descendants: false, includeDirectories: true).OrderBy(static file => file.Key, StringComparer.Ordinal)
                    : [])
                : Enumerated(_address.Root, _address.Root, page, descendants: true))
            .Where(file => !file.Directory && Admitted(file.Key, page));

    private static bool Admitted(string key, Page page)
        => page.Prefix.ForAll(prefix => key.StartsWith(prefix, StringComparison.Ordinal))
            && page.After.ForAll(cursor => string.CompareOrdinal(key, cursor) > 0);

    private static IEnumerable<ListedFile> Enumerated(FolderPath root, FolderPath folder, Page page, bool descendants, bool includeDirectories = false) {
        using IEnumerator<ListedFile>? entries = Open();
        while (entries is not null && Advanced(entries))
            yield return entries.Current;

        IEnumerator<ListedFile>? Open() {
            try {
                return new FileSystemEnumerable<ListedFile>(
                    folder,
                    (ref entry) => {
                        string path = entry.ToFullPath();
                        return new ListedFile(Key(path, entry.IsDirectory), path, entry.IsDirectory);
                    },
                    new EnumerationOptions { RecurseSubdirectories = descendants, IgnoreInaccessible = false, AttributesToSkip = FileAttributes.None }) {
                    ShouldIncludePredicate = (ref entry) => entry.IsDirectory ? includeDirectories && Reached(ref entry) : !FolderAddress.Hidden(entry.FileName),
                    ShouldRecursePredicate = Reached,
                }.GetEnumerator();
            } catch (DirectoryNotFoundException) {
                return null;
            }
        }

        string Key(string path, bool directory) => Path.GetRelativePath(root, path).Replace(Path.DirectorySeparatorChar, '/') + (directory ? "/" : "");

        bool Reached(ref FileSystemEntry entry)
            => !FolderAddress.Hidden(entry.FileName) && !entry.Attributes.HasFlag(FileAttributes.ReparsePoint)
                && Key(entry.ToFullPath(), directory: true) is var reach
                && page.Prefix.ForAll(prefix => prefix.StartsWith(reach, StringComparison.Ordinal) || reach.StartsWith(prefix, StringComparison.Ordinal))
                && page.After.ForAll(cursor => cursor.StartsWith(reach, StringComparison.Ordinal) || string.CompareOrdinal(reach, cursor) > 0);

        static bool Advanced(IEnumerator<ListedFile> cursor) {
            try {
                return cursor.MoveNext();
            } catch (DirectoryNotFoundException) {
                return false;
            }
        }
    }
}
