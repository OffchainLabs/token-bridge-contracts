# Test coverage

Coverage is measured with Foundry over the tests in `test-foundry`. For what the metrics mean and how `forge coverage` works, see the [Foundry documentation](https://getfoundry.sh/reference/forge/coverage); the HTML report is produced by [lcov](https://github.com/linux-test-project/lcov). Behaviour that is only exercised by the Hardhat tests in `test` or by the e2e tests in `test-e2e` shows as uncovered.

## 1. Running coverage locally

Prerequisites: Foundry and the `lcov` package, which provides `genhtml`:

```shell
brew install lcov        # macOS
sudo apt install lcov    # Debian/Ubuntu
```

Generate the report and the HTML view:

```shell
yarn coverage
```

This writes two things at the repository root, both gitignored:

- `lcov.info`, the raw report in LCOV format
- `coverage/`, an HTML report; open `coverage/index.html` in a browser

It also prints a per-file summary table in the terminal. To get only the table and `lcov.info`, without the HTML step, run what CI runs:

```shell
yarn coverage:ci
```

A full run takes about two minutes and recompiles every contract without the optimizer. To iterate on one area, pass the usual Forge filters through, for example:

```shell
forge coverage --match-contract '^L1ERC20GatewayTest$'
genhtml lcov.info --branch-coverage --output-dir coverage --ignore-errors inconsistent
```

The second command refreshes the HTML report, which `forge coverage` itself does not touch.

## 2. Configuration

Coverage settings live in `foundry.toml` under `[profile.default.coverage]`.

`yarn coverage` passes `--ignore-errors inconsistent` to `genhtml`. Forge records a single branch for an `if (...) revert` guard with no `else`, so when the revert side is never taken, the LCOV file contains a line that executed with zero branches taken. Recent `lcov` releases treat that as a corrupt file by default. The flag turns it into a warning and does not affect the numbers.

## 3. Coverage in CI

The `Coverage (Foundry)` job in `.github/workflows/coverage.yml` uploads `lcov.info` to [Codecov](https://about.codecov.io/). Codecov behaviour is configured in `codecov.yml` at the repository root:

- **A comment on the PR** with the overall coverage, its change against the base branch, the patch coverage, and the changed files with uncovered lines.
- **An informational `codecov/patch` status** that shows patch coverage but always passes.
- **No `codecov/project` status.** The repository-wide number is not used to judge a PR, because deleting well-tested code or adding code that is intentionally left untested lowers it for good reasons.

Keep in mind that the CI job sets no fuzz seed. `forge coverage` already uses a fixed one, so the base and head commits of a PR draw the same fuzz inputs, patch coverage does not drift between pushes, and a local `yarn coverage` reproduces the CI numbers. The exception is the invariant suite in `test-foundry/libraries/vault/invariant`, which changes the hit counts of some lines in `MasterVault.sol` and `ERC20Upgradeable.sol` from one run to the next. Repeated local runs covered the same lines and reported the same percentages.
