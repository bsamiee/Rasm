use std::io;
use std::sync::nonpoison::Mutex;

use indexmap::map::Entry;
use typst::foundations::Bytes;
use typst::syntax::VirtualPath;
use typst_bundle::VirtualFs;

use super::{Commit, File, Receipt, Retirement, Sink};

// --- [OPERATIONS] ----------------------------------------------------------------------

impl Sink for Mutex<VirtualFs> {
    type File = Bytes;
    type Directory = !;

    const HIERARCHICAL: bool = false;

    fn write(&self, File { path, bytes }: &File, previous: Option<&Bytes>, _: &mut dyn FnMut(VirtualPath, Self::Directory)) -> io::Result<Commit<Bytes>> {
        match self.lock().entry(path.clone()) {
            Entry::Occupied(entry) if previous.is_some_and(|prior| prior.as_slice() != entry.get().as_slice()) => Err(io::ErrorKind::AlreadyExists.into()),
            Entry::Occupied(entry) if previous.is_some() && entry.get().as_slice() == bytes.as_slice() => Ok(Commit::Reused(bytes.clone())),
            entry => {
                entry.insert_entry(bytes.clone());
                Ok(Commit::Written(bytes.clone()))
            }
        }
    }

    fn retire(&self, path: &VirtualPath, receipt: &Receipt<Bytes, Self::Directory>) -> io::Result<Retirement> {
        let Receipt::File(receipt) = receipt;
        Ok(match self.lock().entry(path.clone()) {
            Entry::Occupied(entry) if entry.get().as_slice() == receipt.as_slice() => {
                entry.swap_remove();
                Retirement::Removed
            }
            Entry::Occupied(_) => Retirement::Modified,
            Entry::Vacant(_) => Retirement::Missing,
        })
    }
}
