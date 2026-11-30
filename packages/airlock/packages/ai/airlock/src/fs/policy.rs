// cspell:words rustix RWXG RWXO RWXU WGRP WOTH
//! The walker checks shared parents and private children against different rules.

use rustix::fs::Mode;

#[derive(Clone, Copy)]
pub(super) enum Owner {
    User,
    UserOrRoot,
}

#[derive(Clone, Copy)]
pub(super) enum Symlinks {
    Follow,
    Refuse,
}

#[derive(Clone, Copy)]
pub(super) struct DirPolicy {
    pub owner: Owner,
    pub forbidden: Mode,
    pub symlinks: Symlinks,
    pub create: Option<Mode>,
}

const PRIVATE: DirPolicy = DirPolicy {
    owner: Owner::User,
    forbidden: Mode::RWXG.union(Mode::RWXO),
    symlinks: Symlinks::Refuse,
    create: Some(Mode::RWXU),
};
const SHARED_PARENT: DirPolicy = DirPolicy {
    owner: Owner::UserOrRoot,
    forbidden: Mode::WGRP.union(Mode::WOTH),
    symlinks: Symlinks::Follow,
    create: None,
};

/// Directory rules for callers walking from a shared base into private storage.
#[derive(Clone, Copy)]
pub struct WalkPolicy {
    pub(super) ancestors: DirPolicy,
    pub(super) owned: DirPolicy,
}

impl WalkPolicy {
    /// Require every private child to exist; never create missing directories.
    pub const EXISTING_PRIVATE: Self = Self {
        owned: DirPolicy {
            create: None,
            ..PRIVATE
        },
        ..Self::PRIVATE
    };

    pub const PRIVATE: Self = Self {
        ancestors: SHARED_PARENT,
        owned: PRIVATE,
    };
}
