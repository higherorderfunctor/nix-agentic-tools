{
  workingCopyConflict = jobs: ''
    git.branchless.settings.test.jobs = ${toString jobs} contradicts git.branchless.settings.test.strategy = "working-copy".
    git-branchless runs one job at a time with the working-copy strategy, and a configured jobs value does not change the strategy, so every `git test run` would fail. Set test.strategy = "worktree".
  '';
  inheritedStrategyWarning = jobs: ''
    git.branchless.settings.test.jobs = ${toString jobs} with git.branchless.settings.test.strategy unset: every `git test run` in this repository fails unless the user-global configuration sets branchless.test.strategy = "worktree". Set it here to make the repository self-contained.
  '';
}
