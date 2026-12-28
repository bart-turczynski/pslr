# pslr

R package implementing the Public Suffix List: eTLD and eTLD+1 queries against a pinned, bundled snapshot.

## Verification

Gate: local
Verify: .fleet-ci/gate auto
Branch pushes, merge requests, and `main` pushes create no CI pipeline; the local gate is the merge gate.

## Project rules

- Generated files (`man/`, `NAMESPACE`, `R/cpp11.R`, `src/cpp11.cpp`): edit roxygen in `R/` and run `devtools::document()`, or `cpp11::cpp_register()` after `[[cpp11::register]]` signature changes.
- `docs/`: committed source, not pkgdown output (`_pkgdown.yml` sets `destination: site`).
- `NEWS.md`: one terse line per user-facing change, citing a deciding standard clause and at most one trailing issue or MR ref; no housekeeping bullets or Internal section (`news-terse` hook).
- Scratch notes: `_scratch/`; keep `_scratch/` and `.fp/` uncommitted.
- Git follows the `agent-workflow` skill.
- Issues: [pslr GitLab Issues](https://gitlab.com/bart-turczynski/pslr/-/work_items); cross-repository work: seor's tracker. New issue: `confidential=true`; one status label, `status-todo` or `status-in-progress`. fp: read-only archive.

## Documentation

For R style, tests, roxygen, NEWS details, and new-function requirements, see docs/r-conventions.md.
For hooks, verify tiers, CI jobs, toolchain drift, fleet-ci gaps, and issue tracker details, see docs/git-workflow.md.
For the normative contract, see docs/PRD.md.
For the code map and package layers, see docs/architecture.md.
For design decisions and rationale, see docs/decisions.md.
