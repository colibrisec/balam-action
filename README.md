# balam-action
[![Marketplace](https://img.shields.io/badge/marketplace-balam%20upload-blue?logo=github)](https://github.com/marketplace/actions/balam-upload)
[![Release](https://img.shields.io/github/v/release/colibrisec/balam-action?sort=semver)](https://github.com/colibrisec/balam-action/releases/latest)
[![test](https://github.com/colibrisec/balam-action/actions/workflows/test.yml/badge.svg)](https://github.com/colibrisec/balam-action/actions/workflows/test.yml)

GitHub Action that uploads a scan report (Trivy, Semgrep, SARIF, ojo, or any format
[Balam](https://github.com/colibrisec/balam) parses) to Balam via `reimport-scan`.
Run your scanner first, then point this at the report it produced. On pull requests
it can also keep the results as a separate branch, comment a comparison with the default
branch, and gate the merge on new findings.

## Usage

```yaml
jobs:
  scan:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      # ... run your scanner, produce report.json ...
      - uses: colibrisec/balam-action@v1
        with:
          file: report.json
          scan-type: 'Trivy Scan'
          balam-url: https://balam.example.com
          balam-token: ${{ secrets.BALAM_TOKEN }}
          product-name: my-app
          engagement-name: main
```

Mint `balam-token` as a personal API token in Balam and store it as a repo/org secret.

## Inputs

| Input | Required | Notes |
| --- | --- | --- |
| `file` | yes | Path to the report to upload |
| `scan-type` | yes | Balam `scan_type`, e.g. `Trivy Scan`, `Semgrep JSON Report`, `SARIF`, `OJO Scan` — see Balam's supported parsers |
| `balam-url` | yes | Balam base URL |
| `balam-token` | yes | Balam personal API token — pass via a secret |
| `product-name` / `product-id` | one of | Name auto-creates the product |
| `engagement-name` / `engagement-id` | one of | Name auto-creates the engagement |
| `product-type-name` | no | |
| `test-title` | no | |
| `branch-tag` | no | Branch the results belong to. Empty or the product's default branch = default branch (today's behaviour) |
| `commit-hash` | no | Recorded with the import |
| `build-id` | no | Recorded with the import |
| `mode` | no | `upload` (default), `branch-report` or `branch-cleanup` — see below |
| `fail-on` | no | `branch-report`: `Critical`, `High`, `Medium`, `Low` or `Info`. Empty = report only |
| `fail-on-denied-license` | no | `branch-report`: `true` to also fail on new denied licenses |
| `github-token` | no | `branch-report`: posts the PR comment. Defaults to `github.token`; empty = no comment |

`file` and `scan-type` are required in `upload` mode, optional in `branch-report` mode.

## Outputs

| Output | Notes |
| --- | --- |
| `gate` | `branch-report`: `passed` or `failed` |

## Pull requests (feature branches)

Requires Balam v0.3.2 or later. Results imported with a `branch-tag` other than the
product's default branch are kept apart from the default branch's findings.

- `mode: branch-report` imports `file` (if given) as `branch-tag`, fetches Balam's
  comparison of that branch with the default branch, writes it to the job summary,
  posts it as a PR comment (updating the same comment on later pushes), and fails the
  step when the branch adds findings at `fail-on` or above. Leave `file` empty to compare
  after uploading several reports in earlier `upload` steps with the same `branch-tag`.
- `mode: branch-cleanup` deletes the branch's results; run it when the PR is closed.
  The token needs the writer role on the product.

When `branch-tag` is set and the Balam server is older than v0.3.2 (it would ignore the
branch and mix the PR's results into the default branch), the step is skipped with a
warning instead. In the branch modes an empty `balam-token` — secrets are not passed to
pull requests from forks — skips the step with a notice.

```yaml
on:
  pull_request:
    types: [opened, synchronize, reopened, closed]

jobs:
  scan:
    if: github.event.action != 'closed'
    runs-on: ubuntu-latest
    permissions:
      contents: read
      pull-requests: write   # for the comment
    steps:
      - uses: actions/checkout@v4
      # ... run your scanner, produce report.json ...
      - uses: colibrisec/balam-action@v1
        with:
          mode: branch-report
          file: report.json
          scan-type: 'Trivy Scan'
          balam-url: https://balam.example.com
          balam-token: ${{ secrets.BALAM_TOKEN }}
          product-name: my-app
          engagement-name: CI Scans
          branch-tag: ${{ github.head_ref }}
          commit-hash: ${{ github.event.pull_request.head.sha }}
          build-id: ${{ github.run_id }}
          fail-on: High

  cleanup:
    if: github.event.action == 'closed'
    runs-on: ubuntu-latest
    steps:
      - uses: colibrisec/balam-action@v1
        with:
          mode: branch-cleanup
          balam-url: https://balam.example.com
          balam-token: ${{ secrets.BALAM_TOKEN }}
          product-name: my-app
          branch-tag: ${{ github.head_ref }}
```

The branch modes need `jq` (preinstalled on GitHub-hosted runners).

## Development

```console
$ bash test/test_upload.sh
$ bash test/test_branch.sh
```

## License

[GPL-2.0](LICENSE), matching Balam's own license.
