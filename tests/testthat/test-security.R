# OSS Index dependency vulnerability audit (Sonatype Guide).
#
# `guide_audit_description()` (helper-guide.R) resolves the installed
# DESCRIPTION and audits pslr's hard dependencies against Sonatype Guide's OSS
# Index compatibility endpoint. Until SEOR-xrxmvpnd this file called
# oysteR::audit_description(), whose CRAN release (0.1.4) is fixed to the OSS
# Index endpoint Sonatype shuts down on 2026-12-31; the helper builds the same
# set of components. It is a network test that requires the credentials
# OSSINDEX_USER / OSSINDEX_TOKEN (a Guide personal access token): the API
# rejects unauthenticated requests with HTTP 401.
#
# Scope: hard dependencies only -- `Depends` + `Imports`, never `Suggests`.
#
# The audit once ran through `oysteR::expect_secure()`, which audits `Depends`
# + `Imports` + `Suggests`, and `Suggests` drags in the recursive dependency
# trees of the dev tooling -- including oysteR's own, which reaches `curl`
# through httr. So the gate was failing on a vulnerability in the auditor
# rather than in anything a user of pslr installs.
#
# Measured 2026-09-10, same machine and credentials:
#
#     fields = Depends+Imports              6 packages audited, clean
#     fields = Depends+Imports+Suggests    82 packages audited, reports curl
#
# `curl` is absent from pslr's hard dependency tree entirely. The two flagged
# advisories -- CVE-2026-18924 (CWE-416 use-after-free, CVSS 9.1) and
# CVE-2026-3783 (CWE-522 insufficiently protected credentials, CVSS 6.9) --
# both name libcurl ranges that include CRAN's current `curl` 8.0.0, so no
# available version clears them and no local action could make the old scope
# pass. PSLR-xqedxjeb carries the full measurement.
#
# A package's security posture is what it makes users install, so the audit
# passes the narrower `fields`, and names the CRAN mirror whose metadata
# expands the closure (`repos`).
#
# The contract is "every reported advisory has a current, explicit
# disposition": the allow-list and the rules that keep it honest are in
# helper-security.R (SEOR-fftbjnpl).
#
# WHERE THIS RUNS, AND WHY THE PRECONDITIONS ARE NOT ALWAYS SKIPS.
#
# Everywhere ordinary -- a local `testthat::test_local()`, a plain
# `R CMD check --as-cran`, the T2 check legs -- a missing precondition is a
# skip. That is right: a developer without OSS Index credentials is not a
# security regression. Every CI job but one drops OSSINDEX_USER and
# OSSINDEX_TOKEN before it runs, so the audit skips there.
#
# Where the audit is the point, it is not right. A skip there reports success
# having audited nothing, and a green result that audited nothing is worse than
# no result, because it answers a question it was never asked (the failure
# `PUNY-rsxtbbln` records in punycoder). pslr has one such place: fleet-ci's
# `security-audit` job, in T2 (the weekly deep-check schedule and every
# release pipeline). The template sets OSSINDEX_AUDIT_REQUIRED=true there and
# nowhere else, and under it every precondition below becomes a hard failure
# with a message naming what is missing.
#
# NOTE ON THE LOCAL GATE. `.fleet-ci.yml`'s `exclude_tests` drops this file
# from the T1 gate, whose R CMD check runs with NOT_CRAN=true and fails on a
# skip it does not allow: a developer without credentials would otherwise be
# blocked, and this audit is the scheduled `security-audit` job's to run. The
# offline allow-list tests are in test-security-allowlist.R, which the gate
# does run.

test_that("hard dependencies report only allow-listed OSS Index advisories", {
  # The dedicated, credentialed audit job. A precondition it cannot meet is a
  # failure there, never a skip -- see the header.
  required <- identical(Sys.getenv("OSSINDEX_AUDIT_REQUIRED"), "true")
  no_credentials <- Sys.getenv("OSSINDEX_USER") == "" ||
    Sys.getenv("OSSINDEX_TOKEN") == ""

  client <- c("curl", "jsonlite")

  if (required) {
    missing <- client[!vapply(client, requireNamespace, NA, quietly = TRUE)]
    if (length(missing) > 0) {
      stop(
        "OSSINDEX_AUDIT_REQUIRED is set but the audit client's packages ",
        "are not installed (",
        toString(missing),
        "), so this job cannot ",
        "audit anything. Install them or unset the flag; do not let the job ",
        "report success."
      )
    }
    if (no_credentials) {
      stop(
        "OSSINDEX_AUDIT_REQUIRED is set but OSSINDEX_USER / OSSINDEX_TOKEN ",
        "are absent, so Sonatype Guide would reject every request with HTTP ",
        "401 and this job would report success having audited nothing. Add ",
        "both as masked CI/CD variables (project Settings > CI/CD > ",
        "Variables), OSSINDEX_USER as the literal 'x'; see ",
        "docs/git-workflow.md, \"Project settings CI depends on\", and ",
        "PSLR-njeqwltb."
      )
    }
    # Deliberately no skip_if_offline() on this path: a network the job cannot
    # reach is the same vacuous green as a credential it does not have, so let
    # the audit attempt the call and fail on the transport error.
  } else {
    skip_on_cran()
    for (package in client) {
      skip_if_not_installed(package)
    }
    skip_if_offline()
    skip_if(
      no_credentials,
      "OSS Index credentials (OSSINDEX_USER / OSSINDEX_TOKEN) not set"
    )
  }

  audit <- guide_audit_description(
    dirname(system.file("DESCRIPTION", package = "pslr")),
    fields = c("Depends", "Imports"),
    repos = c(CRAN = "https://cran.rstudio.com")
  )
  found <- oss_index_reported(audit)
  findings <- oss_index_rule_findings(found, oss_index_allowlist)

  # An audit that resolved nothing is not a clean audit. Without this an empty
  # result satisfies rules A and B vacuously, which is the same green-on-
  # nothing failure the credential guard above exists to stop.
  expect_gt(nrow(audit), 0)

  # Rule A -- an advisory reported and not allow-listed.
  expect_equal(findings$unexpected, character())

  # Rule B -- an allow-listed advisory no longer reported. The list may not
  # over-permit, so a row that has outlived its justification fails here.
  expect_equal(findings$stale, character())

  # Rule C -- drift warns, never fails. See helper-security.R.
  oss_index_warn_drift(found, oss_index_allowlist)
})
