use std::io;
use std::os::fd::{AsFd, AsRawFd as _, OwnedFd};
use std::os::unix::net;

use nix::fcntl::{self, OFlag};
use nix::sys::stat::Mode;
use rustix::fs::{FileType, fstat};
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::net::UnixStream;
use tokio::net::unix::pipe;
use tokio_util::either::Either;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn is_file_or_pipe(descriptor: impl AsFd) -> io::Result<bool> { Ok(matches!(FileType::from_raw_mode(fstat(descriptor)?.st_mode), FileType::Fifo | FileType::RegularFile)) }

#[expect(unsafe_code, reason = "TIOCNOTTY ioctl releases the controlling terminal through FFI")]
pub fn detach() -> io::Result<()> {
    nix::ioctl_none_bad!(tiocnotty, nix::libc::TIOCNOTTY);
    match fcntl::open("/dev/tty", OFlag::O_RDWR | OFlag::O_NOCTTY | OFlag::O_CLOEXEC, Mode::empty()) {
        Err(nix::errno::Errno::ENXIO) => Ok(()),
        opened => unsafe { tiocnotty(opened?.as_raw_fd()) }.map(drop).map_err(io::Error::from),
    }
}

pub fn streams() -> io::Result<(impl AsyncRead + Send + Unpin + 'static, impl AsyncWrite + Send + Unpin + 'static)> {
    fn attached<P, B>(descriptor: impl AsFd, piped: impl FnOnce(OwnedFd) -> io::Result<P>, blocking: impl FnOnce() -> B) -> io::Result<Either<UnixStream, Either<P, B>>> {
        let descriptor = descriptor.as_fd();
        match FileType::from_raw_mode(fstat(descriptor)?.st_mode) {
            FileType::Socket => {
                let socket = net::UnixStream::from(descriptor.try_clone_to_owned()?);
                socket.set_nonblocking(true)?;
                UnixStream::from_std(socket).map(Either::Left)
            }
            FileType::Fifo => piped(descriptor.try_clone_to_owned()?).map(|pipe| Either::Right(Either::Left(pipe))),
            _ => Ok(Either::Right(Either::Right(blocking()))),
        }
    }
    Ok((attached(io::stdin(), pipe::Receiver::from_owned_fd, tokio::io::stdin)?, attached(io::stdout(), pipe::Sender::from_owned_fd, tokio::io::stdout)?))
}
