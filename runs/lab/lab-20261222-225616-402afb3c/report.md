# Combine: run #570 + run #586

Merged da4ed74 into the branch (which started at run #570).

**Conflict** (`test/integration/smoke_checkout_push_test.rb`): both sides made `assert_nothing_left` ignore other runs' processes. #570 filtered by the test's TMPDIR (`own_tmp`). #586 filtered by the `SMOKE_TEST_RUN` marker (`own_processes`), and a later assertion in that file already calls `own_processes`. I kept #586's version and dropped `own_tmp`.

**Cross-piece fix:** #586 added the `files_commit` capability and bumped the version to 2.18. #570's case `wire/cases/refs/clone_made_bare_from_origin.yml` hard-coded version 2.17 and listed no `files_commit`, so it failed. It now uses `$client_version` and lists `files_commit: true`.

**Checks:** the full suite passed with 280 runs and 0 failures in 250 s. No paid runs.

**Not shown:** nothing beyond the repo's tests.
