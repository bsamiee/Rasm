using Rasm.Data.Files;
using Rasm.Data.Remote;
using Rasm.Data.Tests.Contracts;
using Rasm.Testing;

namespace Rasm.Data.Sqlite.Tests;

public sealed class RemoteQueueTests(Fixtures fixtures) : QueueTests {
    protected override async ValueTask<StoreAddress> AddressAsync()
        => await Wire.ServeAsync(fixtures, new SqliteAddress(), Now, RemoteCatalog.Empty);
}

public sealed class SqliteQueueTests(Fixtures fixtures) : LocalQueueTests {
    protected override async ValueTask<StoreAddress> AddressAsync()
        => new SqliteAddress(FilePath.From(await fixtures.PathAsync("jobs.db")).ThrowIfFail(), BusyTimeout: s_minute);
}
