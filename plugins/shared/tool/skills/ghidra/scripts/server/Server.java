package server;

import module java.base;

import ghidra.util.exception.CancelledException;
import ghidra.util.task.CancelledListener;
import ghidra.util.task.TaskMonitor;

import headless.Fault;
import headless.Result;
import headless.Script;

import org.apache.commons.io.IOUtils;
import org.apache.commons.io.function.Uncheck;
import org.apache.commons.io.input.BoundedInputStream;

// --- [SERVICES] ------------------------------------------------------------------------

public record Server(Path socket, Function<Message.Run, Reply> handler, Consumer<String> log) {
    private static final int REQUEST_BYTES = 64 * 1024;
    private static final int BACKLOG = 32;
    private static final Duration TRANSFER = Duration.ofSeconds(5);

    sealed interface Event {
        record Received(SocketChannel channel, Result<Message> message) implements Event {}
    }

    sealed interface Ending {
        record Stopped() implements Ending {}
    }

    record Closed(IOException cause) implements Event, Ending {}

    record Cancelled() implements Event, Ending {}

    // --- [LISTENING]

    public void listen() throws IOException, CancelledException {
        TaskMonitor monitor = Script.MONITOR.get();
        Files.deleteIfExists(socket);
        BlockingQueue<Event> events = new LinkedBlockingQueue<>();
        CancelledListener cancelled = () -> events.add(new Cancelled());
        monitor.addCancelledListener(cancelled);
        try (ExecutorService transfers = Executors.newVirtualThreadPerTaskExecutor();
                ServerSocketChannel server =
                        ServerSocketChannel.open(StandardProtocolFamily.UNIX)) {
            server.bind(UnixDomainSocketAddress.of(socket), BACKLOG);
            log.accept(
                    "Listening on %s, process %s".formatted(socket, ProcessHandle.current().pid()));
            transfers.execute(() -> accept(server, transfers, events));
            monitor.checkCancelled();
            Ending ending =
                    Stream.generate(() -> next(events))
                            .map(event -> serve(event, transfers))
                            .flatMap(Optional::stream)
                            .findFirst()
                            .orElseThrow();
            switch (ending) {
                case Ending.Stopped _ -> {}
                case Closed(var cause) -> throw cause;
                case Cancelled _ -> throw new CancelledException();
            }
        } finally {
            monitor.removeCancelledListener(cancelled);
            Files.deleteIfExists(socket);
        }
    }

    private static Event next(BlockingQueue<Event> events) {
        try {
            return events.take();
        } catch (InterruptedException _) {
            Thread.currentThread().interrupt();
            return new Cancelled();
        }
    }

    // --- [INTAKE]

    private void accept(
            ServerSocketChannel server, ExecutorService transfers, BlockingQueue<Event> events) {
        try {
            Stream.generate(() -> Uncheck.get(server::accept))
                    .forEach(channel ->
                            CompletableFuture.supplyAsync(() -> read(channel), transfers)
                                    .orTimeout(TRANSFER.toMillis(), TimeUnit.MILLISECONDS)
                                    .handle((message, failure) ->
                                            new Event.Received(
                                                    channel,
                                                    failure == null
                                                            ? message
                                                            : new Result.Failure<>(new Fault.Thrown(failure))))
                                    .thenAccept(events::add));
        } catch (UncheckedIOException exception) {
            events.add(new Closed(exception.getCause()));
        }
    }

    private static Result<Message> read(SocketChannel channel) {
        return Result.<Result<Message>>attempt(
                        () -> {
                            try (BoundedInputStream input =
                                            BoundedInputStream.builder()
                                                    .setInputStream(Channels.newInputStream(channel))
                                                    .setMaxCount(REQUEST_BYTES + 1L)
                                                    .setPropagateClose(false)
                                                    .get();
                                    var reader =
                                            new BufferedReader(
                                                    new InputStreamReader(
                                                            input, StandardCharsets.UTF_8.newDecoder()))) {
                                return switch (reader.readLine()) {
                                    case null ->
                                            new Result.Failure<>(
                                                    new Fault.Refused("request closed before a line"));
                                    case String _ when input.getCount() > REQUEST_BYTES ->
                                            new Result.Failure<>(
                                                    new Fault.Refused(
                                                            "request exceeds %s bytes".formatted(REQUEST_BYTES)));
                                    case String line -> Message.parse(line);
                                };
                            }
                        },
                        IOException.class)
                .flatMap(Function.identity());
    }

    // --- [REPLIES]

    private Optional<Ending> serve(Event event, ExecutorService transfers) {
        return switch (event) {
            case Event.Received(var channel, Result.Success(Message.Stop _)) -> {
                close(channel);
                yield Optional.of(new Ending.Stopped());
            }
            case Event.Received(var channel, Result.Success(Message.Run run)) -> {
                reply(channel, handler.apply(run), transfers);
                yield Optional.empty();
            }
            case Event.Received(var channel, Result.Failure(var faults)) -> {
                reply(channel, new Reply.Failed(Duration.ZERO, faults), transfers);
                yield Optional.empty();
            }
            case Closed closed -> Optional.of(closed);
            case Cancelled cancelled -> Optional.of(cancelled);
        };
    }

    private void reply(SocketChannel channel, Reply reply, ExecutorService transfers) {
        byte[] bytes = reply.text().getBytes(StandardCharsets.UTF_8);
        try {
            CompletableFuture.runAsync(
                            () -> Uncheck.accept(Channels.newOutputStream(channel)::write, bytes),
                            transfers)
                    .orTimeout(TRANSFER.toMillis(), TimeUnit.MILLISECONDS)
                    .join();
        } catch (CompletionException exception) {
            log.accept("Request reply failed, " + exception.getCause());
        } finally {
            close(channel);
        }
    }

    private void close(SocketChannel channel) {
        IOUtils.closeQuietly(
                channel, exception -> log.accept("Request connection did not close, " + exception));
    }
}
