// cspell:words fchmod linkat NOENT NONBLOCK RDONLY rustix unlinkat WRONLY zeroize Zeroizing
//! Read, publish and remove files relative to the directory the caller verified.

use super::{
    ExistingFile, FsError, PrivateDirectory, directory::validate_child_name, error::io_at,
};
use rustix::fs::{AtFlags, Mode, OFlags, fchmod, linkat, openat, unlinkat};
use std::{
    fs::File,
    io::{self, Read, Write},
    os::unix::fs::MetadataExt,
};
use zeroize::Zeroizing;

/// Prefix of `publish`'s temporary files; final names may not start with it.
const TEMP_PREFIX: &str = ".airlock-publish-";

impl PrivateDirectory {
    /// Return at most the reported length, with permission bits from the same handle.
    /// Return `None` only for a missing name. Symlinks and non-regular files are refused;
    /// one that cannot even be opened (such as a socket) fails as I/O on its path.
    pub fn read_existing(&self, name: &str) -> Result<Option<ExistingFile>, FsError> {
        let path = self.path().join(validate_child_name(name)?);
        let flags = OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC;
        let fd = match openat(&self.file, name, flags, Mode::empty()) {
            Ok(fd) => fd,
            Err(rustix::io::Errno::NOENT) => return Ok(None),
            Err(e) => return Err(io_at(&path, e)),
        };
        let mut file = fs_err::File::from_parts(File::from(fd), path);
        let metadata = file.metadata()?;
        if !metadata.is_file() {
            return Err(FsError::NotRegularFile {
                path: file.path().into(),
            });
        }
        let mode = Mode::from_raw_mode((metadata.mode() & 0o777) as _);
        // The extra byte catches growth between metadata and read, a race on regular files.
        let capacity = usize::try_from(metadata.len())
            .ok()
            .and_then(|len| len.checked_add(1))
            .ok_or_else(|| io_at(file.path(), io::Error::other("file too large to read")))?;
        let mut bytes = Zeroizing::new(Vec::new());
        bytes
            .try_reserve_exact(capacity)
            .map_err(|e| io_at(file.path(), io::Error::other(e)))?;
        bytes.resize(capacity, 0);
        let mut filled = 0;
        while filled < capacity {
            match file.read(&mut bytes[filled..]) {
                Ok(0) => break,
                Ok(n) => filled += n,
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                Err(e) => return Err(e.into()),
            }
        }
        if filled == capacity {
            return Err(io_at(
                file.path(),
                io::Error::other("changed while reading"),
            ));
        }
        bytes.truncate(filled);
        Ok(Some(ExistingFile { bytes, mode }))
    }

    /// Publish complete, synced bytes under a new ASCII name. Never replace an existing entry.
    /// Removes its temporary file when it can.
    pub fn publish(&self, name: &str, mode: Mode, contents: &[u8]) -> Result<(), FsError> {
        let path = self.path().join(validate_child_name(name)?);
        // Temporary names use a prefix no final name may start with. Final names are
        // ASCII and compared without case, so a case-insensitive filesystem (including
        // Unicode folding such as the Kelvin sign) cannot resolve one to a temporary file.
        if !name.is_ascii()
            || name
                .get(..TEMP_PREFIX.len())
                .is_some_and(|start| start.eq_ignore_ascii_case(TEMP_PREFIX))
        {
            return Err(FsError::InvalidName(path));
        }
        let dir = &self.file;
        let flags = OFlags::CREATE | OFlags::EXCL | OFlags::WRONLY | OFlags::CLOEXEC;
        // The directory path only prefixes candidate names. All I/O uses the descriptor.
        let temp = tempfile::Builder::new()
            .prefix(TEMP_PREFIX)
            .disable_cleanup(true)
            .make_in(self.path(), |candidate| {
                let leaf = candidate.file_name().expect("tempfile supplies a name");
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

    /// Remove a file (never a directory) from this directory by name.
    pub fn remove(&self, name: &str) -> Result<(), FsError> {
        let path = self.path().join(validate_child_name(name)?);
        unlinkat(&self.file, name, AtFlags::empty()).map_err(|e| io_at(&path, e))
    }
}
