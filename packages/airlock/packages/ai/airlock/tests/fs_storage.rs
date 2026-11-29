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
    assert!(matches!(
        dir.read_existing("../absent"),
        Err(FsError::InvalidName(_))
    ));
}

#[test]
fn refuses_a_pipe_without_waiting_for_a_writer() {
    let Some(root) = private_root::trusted_root() else {
        return;
    };
    let dir = PrivateDirectory::open(root.path(), &["data"], WalkPolicy::PRIVATE).unwrap();
    let pipe = dir.path().join("pipe");
    let name = std::ffi::CString::new(pipe.as_os_str().as_encoded_bytes()).unwrap();
    // SAFETY: name is a live, null-terminated path.
    assert_eq!(unsafe { libc::mkfifo(name.as_ptr(), 0o600) }, 0);
    fs::set_permissions(&pipe, fs::Permissions::from_mode(0o600)).unwrap();
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || tx.send(dir.read_existing("pipe")).unwrap());
    let result = rx
        .recv_timeout(std::time::Duration::from_secs(2))
        .expect("read blocked waiting for a writer");
    assert!(matches!(result, Err(FsError::NotRegularFile { path }) if path == pipe));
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
    if !private_root::permission_bits_apply(root.path()) {
        return;
    }
    let dir = PrivateDirectory::open(root.path(), &["data"], WalkPolicy::PRIVATE).unwrap();
    fs::set_permissions(dir.path(), fs::Permissions::from_mode(0o500)).unwrap();
    let result = dir.publish("saved", Mode::RUSR, b"bytes");
    fs::set_permissions(dir.path(), fs::Permissions::from_mode(0o700)).unwrap();
    assert!(
        matches!(result, Err(FsError::DescriptorIo {source, path}) if source.kind() == ErrorKind::PermissionDenied && path == dir.path().join("saved"))
    );
    assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 0);
}

#[test]
fn removes_a_file_through_the_open_directory_but_not_a_directory() {
    let Some(root) = private_root::trusted_root() else {
        return;
    };
    let dir = PrivateDirectory::open(root.path(), &["data"], WalkPolicy::PRIVATE).unwrap();
    dir.publish("saved", Mode::RUSR, b"bytes").unwrap();
    let moved = root.path().join("moved");
    fs::rename(dir.path(), &moved).unwrap();
    dir.remove("saved").unwrap();
    assert!(!moved.join("saved").exists());
    fs::create_dir(moved.join("nested")).unwrap();
    let nested = dir.path().join("nested");
    assert!(
        matches!(dir.remove("nested"), Err(FsError::DescriptorIo { ref path, .. }) if path == &nested),
        "a directory is refused with its path"
    );
    assert!(moved.join("nested").is_dir());
}

#[test]
fn refuses_final_names_that_could_alias_a_temporary_file_or_fold_case() {
    let Some(root) = private_root::trusted_root() else {
        return;
    };
    let dir = PrivateDirectory::open(root.path(), &["data"], WalkPolicy::PRIVATE).unwrap();
    for name in [
        ".airlock-publish-x",
        ".AIRLOCK-Publish-x",
        ".air\u{212A}-kelvin",
    ] {
        assert!(
            matches!(
                dir.publish(name, Mode::RUSR, b"bytes"),
                Err(FsError::InvalidName(_))
            ),
            "{name}"
        );
    }
    dir.publish("saved", Mode::RUSR, b"bytes").unwrap();
    assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 1);
}
