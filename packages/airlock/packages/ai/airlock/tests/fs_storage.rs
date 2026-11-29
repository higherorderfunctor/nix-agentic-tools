// cspell:words ELOOP mkfifo rustix RUSR WUSR
//! Check reads, publication and refusals against the files in the verified directory.

#[path = "common/private_root.rs"]
mod private_root;

use airlock::fs::{FsError, PrivateDirectory, WalkPolicy};
use rustix::fs::Mode;
use std::{
    fs,
    io::ErrorKind,
    os::unix::fs::{MetadataExt, PermissionsExt, symlink},
};

#[test]
fn reads_one_file_and_distinguishes_missing_from_unreadable() {
    let Some(root) = private_root::trusted_root() else {
        return;
    };
    let dir = PrivateDirectory::open(root.path(), &["data"], WalkPolicy::PRIVATE).unwrap();
    let moved = root.path().join("moved");
    fs::rename(dir.path(), &moved).unwrap();
    assert!(dir.read_existing("absent").unwrap().is_none());
    let file = moved.join("saved");
    fs::write(&file, b"saved bytes").unwrap();
    fs::set_permissions(&file, fs::Permissions::from_mode(0o640)).unwrap();
    let existing = dir.read_existing("saved").unwrap().unwrap();
    assert_eq!(&**existing.bytes, b"saved bytes");
    assert_eq!(existing.mode.as_raw_mode(), 0o640);
    symlink("saved", moved.join("alias")).unwrap();
    assert!(
        matches!(dir.read_existing("alias"), Err(FsError::DescriptorIo {source, ..}) if source.raw_os_error() == Some(libc::ELOOP))
    );
    fs::create_dir(moved.join("folder")).unwrap();
    fs::set_permissions(moved.join("folder"), fs::Permissions::from_mode(0o700)).unwrap();
    assert!(
        matches!(dir.read_existing("folder"), Err(FsError::Io(e)) if e.kind() == ErrorKind::IsADirectory)
    );
    assert!(matches!(
        dir.read_existing("../absent"),
        Err(FsError::InvalidName(_))
    ));
}

#[test]
fn refuses_bytes_beyond_the_reported_length() {
    let Some(root) = private_root::trusted_root() else {
        return;
    };
    let dir = PrivateDirectory::open(root.path(), &["data"], WalkPolicy::PRIVATE).unwrap();
    // A pipe reports zero length but supplies bytes, without racing a regular file writer.
    let pipe = dir.path().join("pipe");
    let name = std::ffi::CString::new(pipe.as_os_str().as_encoded_bytes()).unwrap();
    // SAFETY: name is a live, null-terminated path.
    assert_eq!(unsafe { libc::mkfifo(name.as_ptr(), 0o600) }, 0);
    fs::set_permissions(&pipe, fs::Permissions::from_mode(0o600)).unwrap();
    std::thread::scope(|scope| {
        scope.spawn(|| fs::write(&pipe, b"x").unwrap());
        assert!(
            matches!(dir.read_existing("pipe"), Err(FsError::DescriptorIo {path, source}) if path == pipe && source.to_string() == "changed while reading")
        );
    });
}

#[test]
fn publishes_complete_bytes_once_in_the_open_directory() {
    let Some(root) = private_root::trusted_root() else {
        return;
    };
    let dir = PrivateDirectory::open(root.path(), &["data"], WalkPolicy::PRIVATE).unwrap();
    let moved = root.path().join("moved");
    fs::rename(dir.path(), &moved).unwrap();
    let file = moved.join("saved");
    dir.publish("saved", Mode::RUSR, b"first bytes").unwrap();
    assert_eq!(file.metadata().unwrap().mode() & 0o777, 0o400);
    let result = dir.publish("saved", Mode::WUSR, b"second bytes");
    assert!(
        matches!(result, Err(FsError::DescriptorIo {source, ..}) if source.kind() == ErrorKind::AlreadyExists)
    );
    assert_eq!(fs::read(file).unwrap(), b"first bytes");
    assert_eq!(fs::read_dir(&moved).unwrap().count(), 1);
    assert!(matches!(
        dir.publish("../outside", Mode::RUSR, b""),
        Err(FsError::InvalidName(_))
    ));
}

#[test]
fn failure_before_publication_leaves_the_final_name_absent() {
    let Some(root) = private_root::trusted_root() else {
        return;
    };
    let dir = PrivateDirectory::open(root.path(), &["data"], WalkPolicy::PRIVATE).unwrap();
    fs::set_permissions(dir.path(), fs::Permissions::from_mode(0o500)).unwrap();
    let result = dir.publish("saved", Mode::RUSR, b"bytes");
    fs::set_permissions(dir.path(), fs::Permissions::from_mode(0o700)).unwrap();
    assert!(
        matches!(result, Err(FsError::DescriptorIo {source, path}) if source.kind() == ErrorKind::PermissionDenied && path == dir.path().join("saved"))
    );
    assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 0);
}
