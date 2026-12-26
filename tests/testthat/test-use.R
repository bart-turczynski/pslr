# psl_use() active-list state management (PRD s7.4, s9).

test_that("psl_use validates the source and the path argument", {
  local_pslr_clean()
  expect_error(psl_use("nope"), "must be one of")
  # An explicit non-scalar source aborts, even when equal to the default vector.
  expect_error(
    psl_use(c("bundled", "cache", "path")),
    "must be one of"
  )
  expect_error(psl_use("bundled", path = "x"), "only used when")
  expect_error(psl_use("path"), "single file path")
  expect_error(psl_use("path", path = tempfile()), "not found")
})

test_that("psl_use('cache') errors with remediation when no cache exists", {
  local_pslr_clean()
  expect_error(psl_use("cache"), "No validated PSL cache")
})

test_that("psl_use('cache') reports a missing source file with remediation", {
  local_pslr_clean()
  local_fake_transport()
  result <- psl_refresh(force = TRUE)
  unlink(psl_snapshot_bytes_path(result$checksum))

  expect_error(psl_use("cache"), "source file is missing")
  expect_error(psl_use("cache"), "psl_refresh\\(force = TRUE\\)")
})

test_that("psl_use('cache') reports a checksum mismatch with remediation", {
  local_pslr_clean()
  local_fake_transport()
  result <- psl_refresh(force = TRUE)
  writeLines("changed", psl_snapshot_bytes_path(result$checksum))

  expect_error(psl_use("cache"), "checksum mismatch")
  expect_error(psl_use("cache"), "psl_refresh\\(force = TRUE\\)")
})

test_that("psl_use('bundled') is the offline default and returns metadata", {
  local_pslr_clean()
  meta <- withVisible(psl_use("bundled"))
  expect_false(meta$visible)
  expect_identical(meta$value$source, "bundled")
  expect_identical(public_suffix("www.example.co.uk"), "co.uk")
})

test_that("psl_use('path') loads a custom list and indexes it at runtime", {
  local_pslr_clean()
  v <- psl_use("path", path = bundled_dat_path())
  expect_identical(v$source, "path")
  expect_false(is.na(v$path))
  expect_match(v$checksum, "^sha256:")
  # The custom list resolves the same as the bundled snapshot it copies.
  expect_identical(public_suffix("foo.github.io"), "github.io")
})

test_that("psl_use('path') rejects a file missing an official section", {
  local_pslr_clean()
  only_icann <- tempfile(fileext = ".dat")
  writeLines(
    c("// ===BEGIN ICANN DOMAINS===", "com", "// ===END ICANN DOMAINS==="),
    only_icann
  )
  expect_error(
    psl_use("path", path = only_icann),
    "needs an ICANN and a PRIVATE section .*, each with at least one rule"
  )
})

test_that("a folder is no list file", {
  local_pslr_clean()
  expect_no_warning(
    expect_error(psl_use("path", path = tempdir()), "source file not found")
  )
})

test_that("psl_use('path') rejects a file with a repeated section", {
  local_pslr_clean()
  repeated <- tempfile(fileext = ".dat")
  writeLines(
    c(
      "// ===BEGIN ICANN DOMAINS===",
      "com",
      "// ===END ICANN DOMAINS===",
      "// ===BEGIN ICANN DOMAINS===",
      "net",
      "// ===END ICANN DOMAINS===",
      "// ===BEGIN PRIVATE DOMAINS===",
      "github.io",
      "// ===END PRIVATE DOMAINS==="
    ),
    repeated
  )
  expect_error(
    psl_use("path", path = repeated),
    "appears more than once"
  )
})

test_that("a failed path activation leaves the previous list usable", {
  local_pslr_clean()
  psl_use("path", path = bundled_dat_path())
  before <- psl_version()
  bad <- tempfile(fileext = ".dat")
  writeLines(c("// ===BEGIN ICANN DOMAINS===", "com"), bad) # unclosed section
  expect_error(psl_use("path", path = bad))
  expect_identical(psl_version(), before)
  expect_identical(public_suffix("www.example.com"), "com")
})

test_that("switching lists clears the match-result cache", {
  local_pslr_clean()
  psl_use("bundled")
  public_suffix("www.example.com") # populate the cache
  expect_gt(active_cache()$n, 0L)
  psl_use("path", path = bundled_dat_path())
  expect_identical(active_cache()$n, 0L)
})

test_that("an address given as a file or a host keeps its login private", {
  local_pslr_clean()
  table <- data.frame(
    rule = "a",
    canonical_rule = "a.com",
    kind = "normal",
    section = "icann",
    labels = 1L
  )
  engine <- psl_engine()
  as_list <- withr::local_tempfile()
  undefined <- "https://user:secret\x81@e.test/"
  Encoding(undefined) <- "latin1"
  check <- function(url) {
    con <- file(as_list, "wb")
    writeBin(charToRaw(paste0("// ===BEGIN ICANN DOMAINS===\n", url)), con)
    close(con)
    calls <- list(
      \() psl_use("path", path = url),
      \() psl_use("path", path = as_list),
      \() psl_use(url),
      \() psl_engine("path", path = url),
      \() psl_diff(engine, url),
      \() psl_diff(engine, transform(table, canonical_rule = url)),
      \() psl_diff(engine, transform(table, kind = url)),
      \() registrable_domain(url, invalid = "error")
    )
    for (call in calls) {
      warned <- capture_warnings(cnd <- expect_error(call()))
      expect_no_match(c(condition_text(cnd), warned), "secret", all = TRUE)
    }
  }
  check_all <- function() {
    for (url in c(secret_urls, "https://us\u00e9r:secret@e.test/", undefined)) {
      check(url)
    }
  }
  # R warns about, and quotes, a path that a C session cannot translate.
  withr::with_locale(c(LC_CTYPE = "C"), check_all())
  local_utf8_ctype()
  check_all()
})
