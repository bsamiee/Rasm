import module java.base;

import com.google.common.base.Preconditions;
import com.google.common.collect.Iterables;

import db.Transaction;

import ghidra.app.script.GhidraScript;
import ghidra.app.script.GhidraState;
import ghidra.framework.model.DomainFile;
import ghidra.framework.model.DomainFolder;
import ghidra.framework.model.ProjectLocator;
import ghidra.program.model.listing.Program;
import ghidra.util.exception.CancelledException;
import ghidra.util.exception.VersionException;
import ghidra.util.task.CancelledListener;

import headless.Report;

import org.apache.commons.io.IOUtils;
import org.apache.commons.io.function.IOStream;
import org.apache.commons.io.function.Uncheck;
import org.apache.commons.io.input.BoundedInputStream;
import org.apache.commons.lang3.StringUtils;
import org.apache.commons.lang3.Strings;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Serve extends GhidraScript {

    // --- [REQUESTS]

    private static final int REQUEST_BYTES = 64 * 1024;
    private static final int CONNECTIONS = 32;
    private static final long TRANSFER_SECONDS = 5;

    private final Map<String, Program> programs = new ConcurrentHashMap<>();

    private record Connection(SocketChannel channel, String line) {}

    record Request(String program, String script, List<String> arguments) {
        static Report.Result<Request> of(String line) {
            return switch (List.of(StringUtils.split(line, '\t'))) {
                case List<String> cells when cells.size() > 1 ->
                        new Report.Success<>(
                                new Request(
                                        cells.getFirst(),
                                        cells.get(1),
                                        cells.subList(2, cells.size())));
                case List<String> _ ->
                        new Report.Failure<>(
                                "Request `%s` matches no form <program> <script> <argument>..."
                                        .formatted(line));
            };
        }
    }

    private String answer(String line) {
        long start = System.nanoTime();
        Function<String, Report.Result<Program>> open =
                name -> {
                    String path = Strings.CS.prependIfMissing(name, DomainFolder.SEPARATOR);
                    return switch (programs.get(path)) {
                        case Program cached -> new Report.Success<>(cached);
                        case null ->
                                switch (state.getProject().getProjectData().getFile(path)) {
                                    case DomainFile file -> {
                                        try {
                                            var opened =
                                                    (Program)
                                                            file.getDomainObject(
                                                                    this, true, false, monitor);
                                            programs.put(path, opened);
                                            yield new Report.Success<>(opened);
                                        } catch (VersionException
                                                | IOException
                                                | CancelledException exception) {
                                            yield new Report.Failure<>(
                                                    "Program `%s` did not open, %s"
                                                            .formatted(path, exception));
                                        }
                                    }
                                    case null ->
                                            new Report.Failure<>(
                                                    "Project holds no program `%s`"
                                                            .formatted(path));
                                };
                    };
                };
        BiFunction<Request, Program, Report.Result<Optional<DomainFile>>> execute =
                (request, program) -> {
                    try (Transaction transaction = program.openTransaction(request.script())) {
                        transaction.abortOnClose();
                        runScript(
                                request.script(),
                                request.arguments().toArray(String[]::new),
                                new GhidraState(
                                        state.getTool(),
                                        state.getProject(),
                                        program,
                                        null,
                                        null,
                                        null));
                        transaction.commit();
                        return new Report.Success<>(
                                switch (program) {
                                    case Program changed when changed.isChanged() -> {
                                        changed.save(
                                                String.join(
                                                        " ",
                                                        Iterables.concat(
                                                                List.of(request.script()),
                                                                request.arguments())),
                                                monitor);
                                        yield Optional.of(changed.getDomainFile());
                                    }
                                    case Program _ -> Optional.empty();
                                });
                    } catch (Exception exception) {
                        return new Report.Failure<>(
                                Objects.requireNonNullElseGet(
                                        exception.getMessage(), exception::toString));
                    }
                };
        Report.Result<Optional<DomainFile>> outcome =
                Request.of(line)
                        .flatMap(request ->
                                open.apply(request.program())
                                        .flatMap(program -> execute.apply(request, program)));
        String elapsed = String.format(Locale.ROOT, "%.1fs", (System.nanoTime() - start) / 1e9);
        return switch (outcome) {
            case Report.Success(var saved) ->
                    saved.map(file -> "ok %s saved %s\n".formatted(elapsed, file.getPathname()))
                            .orElseGet(() -> "ok %s\n".formatted(elapsed));
            case Report.Failure(var cause) -> "failed %s %s\n".formatted(elapsed, cause);
        };
    }

    // --- [CONNECTIONS]

    private static Report.Result<Connection> read(SocketChannel channel) {
        try (BoundedInputStream input =
                        BoundedInputStream.builder()
                                .setInputStream(Channels.newInputStream(channel))
                                .setMaxCount(REQUEST_BYTES + 1L)
                                .setPropagateClose(false)
                                .get();
                BufferedReader reader =
                        new BufferedReader(
                                Channels.newReader(
                                        Channels.newChannel(input), StandardCharsets.UTF_8))) {
            return switch (reader.readLine()) {
                case String _ when input.getCount() > REQUEST_BYTES ->
                        new Report.Failure<>(
                                String.format(
                                        Locale.ROOT, "Request exceeds %d bytes", REQUEST_BYTES));
                case String line -> new Report.Success<>(new Connection(channel, line.strip()));
                case null -> new Report.Failure<>("Request closed before a line");
            };
        } catch (IOException exception) {
            return new Report.Failure<>(exception.toString());
        }
    }

    private void disconnect(Set<SocketChannel> clients, SocketChannel channel) {
        IOUtils.closeQuietly(
                channel,
                exception -> printerr("Request connection did not close, %s".formatted(exception)));
        clients.remove(channel);
    }

    private void receive(
            ServerSocketChannel server,
            ExecutorService transfers,
            Set<SocketChannel> clients,
            BlockingQueue<Report.Result<Connection>> pending) {
        try {
            IOStream.adapt(Stream.generate(() -> server))
                    .map(ServerSocketChannel::accept)
                    .forEach(accepted -> {
                        switch (accepted) {
                            case SocketChannel channel when clients.size() >= CONNECTIONS ->
                                    channel.close();
                            case SocketChannel channel -> {
                                clients.add(channel);
                                var _ =
                                        CompletableFuture.supplyAsync(
                                                        () -> read(channel), transfers)
                                                .orTimeout(TRANSFER_SECONDS, TimeUnit.SECONDS)
                                                .whenComplete((result, failure) -> {
                                                    switch (Objects.requireNonNullElseGet(
                                                            result,
                                                            () ->
                                                                    new Report.Failure<Connection>(
                                                                            String.valueOf(
                                                                                    failure)))) {
                                                        case Report.Success<Connection> admitted ->
                                                                pending.add(admitted);
                                                        case Report.Failure(var cause) -> {
                                                            disconnect(clients, channel);
                                                            printerr(
                                                                    "Request intake failed, %s"
                                                                            .formatted(cause));
                                                        }
                                                    }
                                                });
                            }
                        }
                    });
        } catch (IOException exception) {
            pending.add(new Report.Failure<>(exception.toString()));
        } finally {
            clients.forEach(channel -> disconnect(clients, channel));
        }
    }

    private void respond(
            ExecutorService transfers, Set<SocketChannel> clients, Connection request) {
        try {
            byte[] reply = answer(request.line()).getBytes(StandardCharsets.UTF_8);
            CompletableFuture.runAsync(
                            () ->
                                    Uncheck.accept(
                                            Channels.newOutputStream(request.channel())::write,
                                            reply),
                            transfers)
                    .orTimeout(TRANSFER_SECONDS, TimeUnit.SECONDS)
                    .join();
        } catch (CompletionException exception) {
            printerr("Request reply failed, %s".formatted(exception.getCause()));
        } finally {
            disconnect(clients, request.channel());
        }
    }

    // --- [EXECUTION]

    @Override
    public void run() throws CancelledException, IOException, InterruptedException {
        String[] args = getScriptArgs();
        Preconditions.checkArgument(
                args.length == 0,
                "%s takes no arguments, got `%s`",
                getScriptName(),
                String.join(" ", args));
        ProjectLocator locator = state.getProject().getProjectLocator();
        Path socket = locator.getMarkerFile().toPath().resolveSibling(locator.getName() + ".sock");
        end(true);
        programs.put(currentProgram.getDomainFile().getPathname(), currentProgram);
        Files.deleteIfExists(socket);
        try (ExecutorService transfers = Executors.newVirtualThreadPerTaskExecutor();
                ServerSocketChannel server =
                        ServerSocketChannel.open(StandardProtocolFamily.UNIX)) {
            server.bind(UnixDomainSocketAddress.of(socket), CONNECTIONS);
            println(
                    String.format(
                            Locale.ROOT,
                            "Listening on %s, process %d",
                            socket,
                            ProcessHandle.current().pid()));
            BlockingQueue<Report.Result<Connection>> pending = new LinkedBlockingQueue<>();
            Set<SocketChannel> clients = ConcurrentHashMap.newKeySet();
            CancelledListener cancelled =
                    () -> pending.add(new Report.Failure<>("Ghidra cancelled the server"));
            monitor.addCancelledListener(cancelled);
            transfers.execute(() -> receive(server, transfers, clients, pending));
            try {
                monitor.checkCancelled();
                for (; ; ) {
                    Report.Result<Connection> received = pending.take();
                    monitor.checkCancelled();
                    switch (received) {
                        case Report.Success(var request)
                                when Objects.equals(request.line(), "stop") -> {
                            return;
                        }
                        case Report.Success(var request) -> respond(transfers, clients, request);
                        case Report.Failure(var cause) -> throw new IOException(cause);
                    }
                }
            } finally {
                monitor.removeCancelledListener(cancelled);
            }
        } finally {
            Files.deleteIfExists(socket);
            programs.values().stream()
                    .filter(Predicate.not(currentProgram::equals))
                    .forEach(program -> program.release(this));
        }
    }
}
