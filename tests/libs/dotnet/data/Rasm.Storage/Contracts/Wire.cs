using System.Net;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Server.Kestrel.Core;
using NodaTime;
using Rasm.Storage.Remote;
using Rasm.Testing;

namespace Rasm.Storage.Tests.Contracts;

// --- [FIXTURES] ------------------------------------------------------------------------

public static class Wire {
    public static async ValueTask<RemoteAddress> ServeAsync(Fixtures fixtures, StoreAddress address, IO<Instant> now, RemoteCatalog catalog) {
        Store target = await fixtures.OwnAsync(address.Open(now)).ConfigureAwait(false);
        return await ListenAsync(fixtures, async context => {
            _ = await catalog.Handle(target, context.Request.BodyReader, context.Response.BodyWriter)
                .RunAsync(context.RequestAborted).ConfigureAwait(false);
        }, catalog).ConfigureAwait(false);
    }

    public static async ValueTask<RemoteAddress> ListenAsync(Fixtures fixtures, RequestDelegate respond, RemoteCatalog catalog) {
        WebApplicationBuilder builder = WebApplication.CreateSlimBuilder();
        builder.WebHost.ConfigureKestrel(static options => options.Listen(IPAddress.Loopback, 0, static endpoint => endpoint.Protocols = HttpProtocols.Http2));
        WebApplication app = await fixtures.OwnAsync(_ => ValueTask.FromResult(builder.Build())).ConfigureAwait(false);
        app.Run(respond);
        await app.StartAsync(Xunit.TestContext.Current.CancellationToken).ConfigureAwait(false);
        return new RemoteAddress(new Uri(app.Urls.Single()), catalog, Authenticate: Some<Func<HttpRequestMessage, IO<Unit>>>(static request => IO.lift(() => {
            request.VersionPolicy = HttpVersionPolicy.RequestVersionExact;
            return unit;
        })));
    }
}
