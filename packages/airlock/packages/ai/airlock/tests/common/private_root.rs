// cspell:words geteuid rustix
//! Give filesystem and caller tests a writable fixture beneath trusted canonical parents.

use std::{
    env, fs,
    os::unix::fs::{MetadataExt, PermissionsExt},
    path::PathBuf,
};
use tempfile::TempDir;

/// Skip only tests that need a trusted base when the host provides none.
#[track_caller]
pub fn trusted_root() -> Option<TempDir> {
    let uid = rustix::process::geteuid().as_raw();
    let candidates = [
        env::var_os("XDG_RUNTIME_DIR").map(PathBuf::from),
        Some(env::temp_dir()),
        env::var_os("HOME").map(PathBuf::from),
    ];
    for base in candidates.into_iter().flatten() {
        let Ok(base) = base.canonicalize() else {
            continue;
        };
        if base.ancestors().all(|p| {
            p.metadata()
                .is_ok_and(|m| (m.uid() == 0 || m.uid() == uid) && m.mode() & 0o022 == 0)
        }) && let Ok(root) = tempfile::Builder::new()
            .permissions(fs::Permissions::from_mode(0o700))
            .tempdir_in(base)
        {
            return Some(root);
        }
    }
    let message = format!(
        "{}: no writable trusted base in XDG_RUNTIME_DIR, temporary directory or HOME",
        std::panic::Location::caller()
    );
    // The package build sets this so its test run cannot pass by skipping.
    assert!(
        env::var_os("AIRLOCK_TEST_REQUIRE_TRUSTED_ROOT").is_none(),
        "{message}"
    );
    eprintln!("SKIPPED {message}");
    None
}
