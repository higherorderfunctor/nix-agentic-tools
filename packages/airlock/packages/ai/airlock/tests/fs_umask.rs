// cspell:words rustix umask
//! Check exact directory creation modes in a separate process: umask affects all threads.

#[path = "common/private_root.rs"]
mod private_root;

use airlock::fs::{PrivateDirectory, WalkPolicy};
use rustix::{fs::Mode, process::umask};
use std::os::unix::fs::MetadataExt;

#[test]
fn created_directories_ignore_a_restrictive_umask() {
    let Some(root) = private_root::trusted_root() else {
        return;
    };
    let previous = umask(Mode::from_raw_mode(0o277));
    let directory = PrivateDirectory::open(root.path(), &["parent", "leaf"], WalkPolicy::PRIVATE);
    umask(previous);
    let directory = directory.unwrap();
    for path in [root.path().join("parent"), directory.path().into()] {
        assert_eq!(path.metadata().unwrap().mode() & 0o777, 0o700);
    }
}
