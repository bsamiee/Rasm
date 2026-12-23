#![feature(can_vector)]
#![cfg_attr(dylint_lib = "taraz", allow(forwarding_function, single_reader, reason = "these lints fire incidentally here and are exercised by their own fixtures"))]

use core::hint::black_box;
use core::time::Duration;
use std::fs::File;
use std::io::{self, BufRead as _, BufReader, Read as _};
use std::net::ToSocketAddrs;
use std::path::{Path, PathBuf};
use std::thread;

use fs_err::PathExt as _;
use fs_err::tokio::read_to_string;
use tokio::task;

// --- [TYPES] ---------------------------------------------------------------------------

struct Memory<T> {
    bytes: io::Cursor<Vec<u8>>,
    marker: core::marker::PhantomData<T>,
}

impl<T> io::Read for Memory<T> {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> { self.bytes.read(buffer) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

macro_rules! both {
    ($path:expr) => {
        fs_err::read($path).and_then(|_| fs_err::read($path))
    };
}

fn called<F: FnOnce() + 'static>(call: F) { call(); }

// --- [THREADS_AND_CALLBACKS]

async fn slept() { thread::sleep(Duration::ZERO); } //~ blocking_call_in_async

async fn inline_callback() { called(|| thread::sleep(Duration::ZERO)); }

async fn scoped() {
    //~v blocking_call_in_async
    thread::scope(|scope| {
        scope.spawn(|| thread::sleep(Duration::ZERO));
    });
}

async fn rayon_offloaded() { rayon::spawn(|| thread::sleep(Duration::ZERO)); }

async fn deferred_callback() -> impl FnOnce() { || thread::sleep(Duration::ZERO) }

async fn parallel_callback() {
    use rayon::prelude::*;

    [0_u8].par_iter().for_each(|_| thread::sleep(Duration::ZERO));
}

async fn blocked_frame() {
    //~v blocking_call_in_async
    futures::executor::block_on(async {
        let state = std::rc::Rc::new(());
        core::future::pending::<()>().await;
        black_box(state);
    });
}

fn spawned_frame() -> task::JoinHandle<()> { task::spawn(blocked_frame()) }

// --- [FILES]

async fn module_function(path: &Path) -> io::Result<String> { fs_err::read_to_string(path) } //~ blocking_call_in_async

async fn native_read(path: &Path) -> io::Result<Vec<u8>> { std::fs::read(path) } //~ blocking_call_in_async

async fn described(path: &Path) -> io::Result<u64> { path.fs_err_metadata().map(|metadata| metadata.len()) } //~ blocking_call_in_async

async fn first_line(file: io::Result<File>) -> io::Result<String> {
    let mut line = String::new();
    BufReader::new(file?).read_line(&mut line)?; //~ blocking_call_in_async
    Ok(line)
}

async fn sizes(paths: &[PathBuf]) -> io::Result<Vec<usize>> { paths.iter().map(|path| fs_err::read(path).map(|bytes| bytes.len())).collect() }

async fn doubled(path: &Path) -> io::Result<Vec<u8>> { both!(path) } //~ blocking_call_in_async

async fn offloaded(path: PathBuf) -> io::Result<String> { task::spawn_blocking(move || fs_err::read_to_string(path)).await? }

async fn awaited(path: &Path) -> io::Result<String> { read_to_string(path).await }

async fn qualified_read(file: &mut File) -> io::Result<usize> { File::read(file, &mut [0; 1]) } //~ blocking_call_in_async

async fn buffered_lines(reader: BufReader<File>) -> io::Lines<BufReader<File>> { reader.lines() }

async fn capabilities(file: &File) -> bool { file.is_read_vectored() }

async fn copied_to_file(mut reader: &[u8], writer: &mut File) -> io::Result<u64> { io::copy(&mut reader, writer) } //~ blocking_call_in_async

fn size(path: &Path) -> io::Result<u64> { Ok(fs_err::metadata(path)?.len()) }

// --- [MEMORY]

async fn in_memory() -> io::Result<Vec<u8>> {
    let mut bytes = Vec::new();
    b"text".as_slice().read_to_end(&mut bytes)?;
    Ok(bytes)
}

async fn copied_in_memory(mut reader: &[u8], mut writer: &mut [u8]) -> io::Result<(String, u64)> { Ok((io::read_to_string(reader)?, io::copy(&mut reader, &mut writer)?)) }

async fn metadata_file(memory: &mut Memory<File>) -> io::Result<usize> { memory.read(&mut [0; 1]) }

// --- [CHANNELS]

async fn drained(received: std::sync::mpsc::Receiver<u8>) -> usize { received.iter().count() } //~ blocking_call_in_async

async fn polled(received: &std::sync::mpsc::Receiver<u8>) -> (usize, usize) { (received.try_iter().count(), received.iter().take(0).count()) }

async fn prepared(received: &std::sync::mpsc::Receiver<u8>) -> std::sync::mpsc::Iter<'_, u8> { received.iter() }

async fn timed_received(received: &std::sync::mpsc::Receiver<u8>) -> Result<u8, std::sync::mpsc::RecvTimeoutError> { received.recv_timeout(Duration::from_secs(1)) } //~ blocking_call_in_async

// --- [NETWORK]

async fn addresses(host: (&str, u16), fixed: std::net::SocketAddr) -> io::Result<usize> {
    let remote = host.to_socket_addrs()?; //~ blocking_call_in_async
    Ok(remote.count().strict_add(fixed.to_socket_addrs()?.count()))
}

async fn served(listener: std::net::TcpListener) -> usize { listener.incoming().take(1).count() } //~ blocking_call_in_async

async fn timed_connect(address: &std::net::SocketAddr) -> io::Result<std::net::TcpStream> { std::net::TcpStream::connect_timeout(address, Duration::from_secs(1)) } //~ blocking_call_in_async

// --- [ENTRY_POINTS] --------------------------------------------------------------------

#[tokio::main]
async fn main() {
    let path = Path::new("Cargo.toml");
    slept().await;
    inline_callback().await;
    scoped().await;
    black_box(&(
        module_function(path).await,
        described(path).await,
        first_line(File::open(path)).await,
        sizes(&[path.to_path_buf()]).await,
        doubled(path).await,
        offloaded(path.to_path_buf()).await,
        awaited(path).await,
        in_memory().await,
        size(path),
        drained(std::sync::mpsc::channel().1).await,
        std::net::TcpListener::bind("127.0.0.1:0").map(served),
    ));
    let (_, received) = std::sync::mpsc::channel::<u8>();
    let mut memory = Memory { bytes: io::Cursor::new(Vec::new()), marker: core::marker::PhantomData };
    black_box(&copied_in_memory(b"ink", &mut [0; 3]).await);
    rayon_offloaded().await;
    parallel_callback().await;
    black_box(&(
        native_read(path).await,
        addresses(("localhost", 80), std::net::SocketAddr::from(([127, 0, 0, 1], 80))).await,
        metadata_file(&mut memory).await,
        prepared(&received).await,
        polled(&received).await,
        timed_received(&received).await,
        timed_connect(&std::net::SocketAddr::from(([127, 0, 0, 1], 0))).await,
        deferred_callback().await,
        spawned_frame().await,
        async {
            let mut file = File::open(path)?;
            Ok::<_, io::Error>((qualified_read(&mut file).await?, capabilities(&file).await, copied_to_file(b"ink", &mut file).await, buffered_lines(BufReader::new(file)).await))
        }
        .await,
    ));
}
