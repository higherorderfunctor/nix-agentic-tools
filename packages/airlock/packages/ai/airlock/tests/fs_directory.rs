// cspell:words geteuid rustix
//! Exercise the directory walk and lock with real filesystem names and independent handles.

#[path = "common/private_root.rs"]
mod private_root;

use airlock::fs::{DirectoryProblem, FsError, PrivateDirectory, WalkPolicy};
use private_root::trusted_root;
use std::{
    fs::{self, File, TryLockError},
    os::unix::fs::{MetadataExt, PermissionsExt, symlink},
    path::Path,
    sync::mpsc,
    thread,
    time::Duration,
};

fn walk(base: &Path) -> Result<PrivateDirectory, FsError> {
    PrivateDirectory::open(base, &["parent", "leaf"], WalkPolicy::PRIVATE)
}

fn chmod(path: &Path, mode: u32) {
    fs::set_permissions(path, fs::Permissions::from_mode(mode)).unwrap();
}

#[test]
fn existing_private_walk_leaves_a_missing_child_absent() {
    let Some(root) = trusted_root() else { return };
    let parent = PrivateDirectory::open(root.path(), &["parent"], WalkPolicy::PRIVATE).unwrap();
    let result = PrivateDirectory::open(
        root.path(),
        &["parent", "leaf"],
        WalkPolicy::EXISTING_PRIVATE,
    );
    assert!(
        matches!(result, Err(FsError::UnsafeDirectory {path, problem: DirectoryProblem::Missing}) if path == parent.path().join("leaf"))
    );
    assert_eq!(parent.path().read_dir().unwrap().count(), 0);
}

#[test]
fn creates_private_children_below_the_canonical_base() {
    let Some(root) = trusted_root() else { return };
    let base = root.path().join("base");
    let alias = root.path().join("alias");
    fs::create_dir(&base).unwrap();
    chmod(&base, 0o700);
    symlink(&base, &alias).unwrap();
    let directory = walk(&alias).unwrap();
    let parent = base.join("parent");
    let leaf = parent.join("leaf");
    assert_eq!(directory.path(), leaf);
    for path in [&parent, &leaf] {
        let metadata = path.symlink_metadata().unwrap();
        assert_eq!(metadata.uid(), rustix::process::geteuid().as_raw());
    }
    chmod(&base, 0o755);
    chmod(&leaf, 0o500);
    walk(&base).expect("readable shared base and stricter private leaf are valid");
}

#[test]
fn rejects_links_and_shared_access_at_either_owned_position() {
    let Some(root) = trusted_root() else { return };
    let base = root.path();
    let target = base.join("target");
    fs::create_dir(&target).unwrap();
    chmod(&target, 0o700);
    for path in [base.join("parent"), base.join("parent/leaf")] {
        symlink(&target, &path).unwrap();
        let error = walk(base).unwrap_err();
        assert!(
            matches!(error, FsError::UnsafeDirectory {path: ref refused, problem: DirectoryProblem::Symlink} if refused == &path),
            "{error}"
        );
        assert_eq!(target.read_dir().unwrap().count(), 0);
        fs::remove_file(&path).unwrap();
        fs::create_dir(&path).unwrap();
        for mode in [0o001, 0o750, 0o701] {
            chmod(&path, mode);
            let error = walk(base).unwrap_err();
            assert!(
                matches!(error, FsError::UnsafeDirectory {path: ref refused, problem: DirectoryProblem::ForbiddenPermissions} if refused == &path),
                "{path:?} {mode:o}: {error}"
            );
            chmod(&path, 0o700);
            assert_eq!(path.read_dir().unwrap().count(), 0);
        }
    }
    walk(base).unwrap();
}

#[test]
fn refuses_writable_canonical_ancestor_before_creating_children() {
    let root = tempfile::tempdir().unwrap();
    let shared = root.path().canonicalize().unwrap().join("shared");
    let base = shared.join("base");
    fs::create_dir_all(&base).unwrap();
    chmod(&base, 0o700);
    let alias = root.path().join("alias");
    symlink(&base, &alias).unwrap();
    for mode in [0o707, 0o770, 0o1777] {
        chmod(&shared, mode);
        let error = walk(&alias).unwrap_err();
        assert!(
            matches!(error, FsError::UnsafeAncestor {path: ref refused, problem: DirectoryProblem::ForbiddenPermissions} if refused == &shared),
            "{mode:o}: {error}"
        );
        assert_eq!(base.read_dir().unwrap().count(), 0);
    }
    chmod(&base, 0o777);
    let error = walk(&base).unwrap_err();
    assert!(
        matches!(error, FsError::UnsafeAncestor {path, problem: DirectoryProblem::ForbiddenPermissions} if path == base)
    );
}

#[test]
fn does_not_create_missing_bases_or_accept_paths_as_child_names() {
    let root = tempfile::tempdir().unwrap();
    let missing = root.path().join("missing");
    assert!(
        matches!(walk(&missing), Err(FsError::UnsafeAncestor {path, problem: DirectoryProblem::Missing}) if path == missing)
    );
    assert!(!missing.exists());
    for name in ["", "..", ".", "/", "one/two", "bad\0name"] {
        let error =
            PrivateDirectory::open(root.path(), &["first", name], WalkPolicy::PRIVATE).unwrap_err();
        assert!(matches!(error, FsError::InvalidName(path) if path == Path::new(name)));
        assert!(!root.path().join("first").exists());
    }
}

#[test]
fn lock_serializes_independent_handles_to_the_verified_directory() {
    let Some(root) = trusted_root() else { return };
    let first = walk(root.path()).unwrap();
    let second = walk(root.path()).unwrap();
    let probe = File::open(first.path()).unwrap();
    // Reopening by name would lock the replacement rather than either verified handle.
    fs::rename(first.path(), root.path().join("moved")).unwrap();
    fs::create_dir(first.path()).unwrap();
    let held = first.lock().unwrap();
    assert!(matches!(probe.try_lock(), Err(TryLockError::WouldBlock)));
    let (attempt, started) = mpsc::channel();
    let (locked, acquired) = mpsc::channel();
    let contender = thread::spawn(move || {
        attempt.send(()).unwrap();
        locked.send(second.lock().unwrap()).unwrap();
    });
    started.recv().unwrap();
    assert!(matches!(
        acquired.recv_timeout(Duration::from_millis(100)),
        Err(mpsc::RecvTimeoutError::Timeout)
    ));
    drop(held);
    let held = acquired.recv_timeout(Duration::from_secs(5)).unwrap();
    assert!(matches!(probe.try_lock(), Err(TryLockError::WouldBlock)));
    drop(held);
    probe
        .try_lock()
        .expect("dropping the second guard releases the directory");
    contender.join().unwrap();
}
