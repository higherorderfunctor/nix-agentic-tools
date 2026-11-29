// cspell:words fchmod linkat NOENT RDONLY rustix unlinkat WRONLY zeroize Zeroizing
//! Read and publish files relative to the directory the caller verified.

use super::{ExistingFile, FsError, PrivateDirectory, directory::child_name, error::io_at};
use rustix::fs::{AtFlags, Mode, OFlags, fchmod, linkat, openat, unlinkat};
use std::{
    fs::File,
    io::{self, Read, Write},
    os::unix::fs::MetadataExt,
};
use zeroize::Zeroizing;

impl PrivateDirectory {
    /// Read a named file from this directory, returning `None` only if the name is missing.
    pub fn read_existing(&self, name: &str) -> Result<Option<ExistingFile>, FsError> {
        let path = self.path().join(child_name(name)?);
        let flags = OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::CLOEXEC;
        let fd = match openat(&self.file, name, flags, Mode::empty()) {
            Ok(fd) => fd,
            Err(rustix::io::Errno::NOENT) => return Ok(None),
            Err(e) => return Err(io_at(&path, e)),
        };
        let mut file = fs_err::File::from_parts(File::from(fd), path);
        let metadata = file.metadata()?;
        let mode = Mode::from_raw_mode((metadata.mode() & 0o777) as _);
        // Leave room for the EOF probe so a growing buffer never leaves copies that are not zeroed.
        let capacity = usize::try_from(metadata.len())
            .unwrap_or(0)
            .saturating_add(1);
        let mut bytes = Zeroizing::new(Vec::with_capacity(capacity));
        file.read_to_end(&mut bytes)?;
        Ok(Some(ExistingFile { bytes, mode }))
    }

    /// Publish complete, synced bytes under a new name. Never replace an existing entry.
    pub fn publish(&self, name: &str, mode: Mode, contents: &[u8]) -> Result<(), FsError> {
        let path = self.path().join(child_name(name)?);
        let dir = &self.file;
        let flags = OFlags::CREATE | OFlags::EXCL | OFlags::WRONLY | OFlags::CLOEXEC;
        // tempfile supplies collision retries; creation and cleanup must use our descriptor.
        let temp = tempfile::Builder::new()
            .disable_cleanup(true)
            .make_in(self.path(), |candidate| {
                let leaf = candidate.file_name().expect("tempfile supplies a name");
                if leaf == name {
                    return Err(io::ErrorKind::AlreadyExists.into());
                }
                Ok(File::from(openat(dir, leaf, flags, Mode::empty())?))
            })
            .map_err(|e| io_at(&path, e))?;
        let (mut file, temp_name) = temp.into_parts();
        let leaf = temp_name.file_name().expect("tempfile supplies a name");
        let result = (|| -> io::Result<()> {
            fchmod(&file, mode)?;
            file.write_all(contents)?;
            file.sync_all()?;
            Ok(linkat(dir, leaf, dir, name, AtFlags::empty())?)
        })();
        let _ = unlinkat(dir, leaf, AtFlags::empty());
        result.map_err(|e| io_at(&path, e))
    }
}
