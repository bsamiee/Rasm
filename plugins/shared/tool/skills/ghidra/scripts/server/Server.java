package server;

import module java.base;

import ghidra.util.exception.CancelledException;
import ghidra.util.task.CancelledListener;
import ghidra.util.task.TaskMonitor;

import headless.Fault;
import headless.Result;
import headless.Script;

import org.apache.commons.io.IOUtils;
import org.apache.commons.io.input.BoundedInputStream;

// --- [SERVICES] ------------------------------------------------------------------------

public final class Server {
    private static final int BACKLOG = 32;
    private static final int REQUEST_BYTES = 64 * 1024;
    private static final int TRANSFER_SECONDS = 5;

    private final Path socket;
    private final Function<Run, Result<Optional<String>>> handler;
    private final Consumer<String> log;

    public Server(
            Path socket, Function<Run, Result<Optional<String>>> handler, Consumer<String> log) {
        this.socket = socket;
        this.handler = handler;
        this.log = log;
    }

    // --- [PROTOCOL]

    private sealed interface Request {}

    private record Stop() implements Request {}

    public record Run(String program, String script, List<String> arguments) implements Request {}

    private static Result<Request> parse(String line) {
        List<String> cells = List.of(line.split("\t", -1));
        if (cells.equals(List.of("stop"))) {
            return new Result.Success<>(new Stop());
        }
        return Result.cond(
                cells.size() > 1,
                () -> new Run(cells.getFirst(), cells.get(1), cells.subList(2, cells.size())),
                new Fault.Invalid(
                        "Request",
                        line,
                        "matches no form <program> <script> <argument>... | stop"));
    }

    private static String reply(Result<Optional<String>> outcome, Duration elapsed) {
        String seconds = BigDecimal.valueOf(elapsed.toNanos(), 9).toPlainString() + "s";
        return switch (outcome) {
            case Result.Success(var saved) ->
                    saved.map(program -> "ok %s saved %s\n".formatted(seconds, program))
                            .orElseGet(() -> "ok %s\n".formatted(seconds));
            case Result.Failure(var faults)
                    when faults.stream()
                            .anyMatch(
                                    fault -> fault instanceof Fault.Thrown(CancelledException _)) ->
                    "cancelled %s\n".formatted(seconds);
            case Result.Failure(var faults) ->
                    faults.stream()
                            .map(Fault::text)
                            .collect(
                                    Collectors.joining(
                                            "; ", "failed %s ".formatted(seconds), "\n"));
        };
    }

    // --- [LISTENING]

    public void listen() throws IOException, CancelledException {
        TaskMonitor monitor = Script.MONITOR.get();
        Files.deleteIfExists(socket);
        var server = ServerSocketChannel.open(StandardProtocolFamily.UNIX);
        CancelledListener cancelled = () -> IOUtils.closeQuietly(server);
        monitor.addCancelledListener(cancelled);
        try (server;
                ScheduledExecutorService timer = Executors.newSingleThreadScheduledExecutor()) {
            monitor.checkCancelled();
            server.bind(UnixDomainSocketAddress.of(socket), BACKLOG);
            log.accept(
                    "Listening on %s, process %s".formatted(socket, ProcessHandle.current().pid()));
            while (server.isOpen()) {
                serve(server, timer);
            }
            monitor.checkCancelled();
        } catch (ClosedChannelException closed) {
            monitor.checkCancelled();
            throw closed;
        } finally {
            monitor.removeCancelledListener(cancelled);
            Files.deleteIfExists(socket);
        }
    }

    private void serve(ServerSocketChannel server, ScheduledExecutorService timer)
            throws IOException {
        try (SocketChannel channel = server.accept()) {
            Result<Request> request =
                    timed(timer, "Request", channel::shutdownInput, () -> read(channel))
                            .flatMap(Function.identity());
            switch (request) {
                case Result.Success(Stop _) -> server.close();
                case Result.Success(Run run) -> {
                    long start = System.nanoTime();
                    Result<Optional<String>> outcome = handler.apply(run);
                    Duration elapsed = Duration.ofNanos(System.nanoTime() - start);
                    write(timer, channel, reply(outcome, elapsed));
                }
                case Result.Failure(var faults) ->
                        write(timer, channel, reply(new Result.Failure<>(faults), Duration.ZERO));
            }
        }
    }

    // --- [TRANSFERS]

    private static <T> Result<T> timed(
            ScheduledExecutorService timer, String noun, Callable<?> expire, Callable<T> transfer) {
        ScheduledFuture<?> expiry = timer.schedule(expire, TRANSFER_SECONDS, TimeUnit.SECONDS);
        Result<T> result = Result.attempt(transfer, IOException.class);
        return expiry.cancel(false)
                ? result
                : new Result.Failure<>(new Fault.Exceeded(noun, TRANSFER_SECONDS, "seconds"));
    }

    private static Result<Request> read(SocketChannel channel) throws IOException {
        BoundedInputStream input =
                BoundedInputStream.builder()
                        .setInputStream(Channels.newInputStream(channel))
                        .setMaxCount(REQUEST_BYTES + 1L)
                        .get();
        var decoded = new InputStreamReader(input, StandardCharsets.UTF_8.newDecoder());
        return switch (new BufferedReader(decoded).readLine()) {
            case null -> new Result.Failure<>(new Fault.Refused("request closed before a line"));
            case String _ when input.getCount() > REQUEST_BYTES ->
                    new Result.Failure<>(new Fault.Exceeded("Request", REQUEST_BYTES, "bytes"));
            case String line -> parse(line);
        };
    }

    private void write(ScheduledExecutorService timer, SocketChannel channel, String reply) {
        Callable<Boolean> transfer =
                () -> {
                    Channels.newOutputStream(channel).write(reply.getBytes(StandardCharsets.UTF_8));
                    return true;
                };
        if (timed(timer, "Reply", channel::shutdownOutput, transfer)
                instanceof Result.Failure(var faults)) {
            faults.stream().map(fault -> "Request reply failed, " + fault.text()).forEach(log);
        }
    }
}
