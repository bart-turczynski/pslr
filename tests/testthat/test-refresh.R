# psl_refresh() argument and URL policy, the source-checksum helpers, and the
# activation paths of psl_use("cache") (PRD s7.4, s9, s11.3). The v2 refresh
# outcomes themselves live in test-refresh-integration.R. Nothing here touches
# the network.

test_that("the refresh URL must be absolute https without credentials", {
  local_pslr_clean()
  expect_error(psl_refresh("http://psl.example/list.dat"), "not an https URL")
  expect_error(psl_refresh("ftp://x/list.dat"), "not an https URL")
  expect_error(psl_refresh("https://u:p@x/list.dat"), "embed credentials")
  expect_error(psl_refresh(url = NA_character_), "single non-empty string")
})

test_that("the refresh URL must not carry a query string or fragment", {
  local_pslr_clean()
  # Request URLs are persisted, so a query -- where a token would hide -- is
  # rejected rather than stripped.
  expect_error(psl_refresh("https://x/list.dat?t=1"), "query string")
  expect_error(psl_refresh("https://x/list.dat#top"), "fragment")
})

test_that("a rejected URL is refused before any request is made", {
  local_pslr_clean()
  transport <- local_fake_transport()
  expect_error(psl_refresh("http://psl.example/list.dat"))
  expect_identical(request_count(transport), 0L)
})

test_that("force/activate must be logical scalars", {
  local_pslr_clean()
  expect_error(psl_refresh(force = "yes"), "single TRUE or FALSE")
  expect_error(psl_refresh(activate = NA), "single TRUE or FALSE")
})

test_that("force/activate are named-only", {
  local_pslr_clean()
  transport <- local_fake_transport()
  # The two flags are easy to confuse, so a positional flag is an error rather
  # than a silent change of meaning -- and it is refused before any request.
  # The message has to be actionable: the caller most likely to hit it used the
  # previously released positional form, so it names both flags and shows the
  # named call that replaces it.
  positional <- expect_error(
    psl_refresh("https://psl.example/list.dat", TRUE),
    "takes only `url` positionally"
  )
  expect_match(
    conditionMessage(positional),
    "psl_refresh(url, activate = ",
    fixed = TRUE
  )
  expect_match(
    conditionMessage(positional),
    "psl_refresh(url, force = ",
    fixed = TRUE
  )
  two_flags <- expect_error(
    psl_refresh("https://psl.example/list.dat", TRUE, TRUE),
    "takes only `url` positionally"
  )
  expect_match(
    conditionMessage(two_flags),
    "`activate` and `force`",
    fixed = TRUE
  )
  # A misspelled named flag names the argument that was not recognized, and
  # still points at the two it could have meant.
  misspelled <- expect_error(
    psl_refresh("https://psl.example/list.dat", activte = TRUE),
    "unknown argument\\(s\\): activte"
  )
  expect_match(
    conditionMessage(misspelled),
    "`activate` and `force`",
    fixed = TRUE
  )
  # Both at once: the message names the misspelled one only.
  mixed <- expect_error(
    psl_refresh("https://psl.example/list.dat", TRUE, activte = TRUE),
    "unknown argument"
  )
  expect_match(conditionMessage(mixed), "(s): activte. ", fixed = TRUE)
  expect_identical(request_count(transport), 0L)
})

test_that("the source checksum is always a sha256 identity", {
  expect_match(
    psl_source_checksum(bundled_dat_path()),
    "^sha256:[0-9a-f]{64}$"
  )
})

test_that("a checksum verifies exactly the bytes it names", {
  path <- bundled_dat_path()
  checksum <- psl_source_checksum(path)
  expect_true(psl_verify_checksum(path, checksum))
  expect_true(psl_verify_checksum(path, chartr("abcdef", "ABCDEF", checksum)))
  expect_false(
    psl_verify_checksum(path, paste0("sha256:", strrep("0", 64L)))
  )
  # A value that is no SHA-256 identity is a caller bug, never a mismatch.
  md5 <- paste0("md5:", unname(tools::md5sum(path)))
  for (bad in c(md5, "sha1:abc", "SHA256:nothex", NA_character_)) {
    expect_error(psl_verify_checksum(path, bad), "[Cc]hecksum", info = bad)
  }
})

test_that("an unreadable source file is rejected before parsing", {
  expect_error(
    psl_load_source(tempfile(), "custom path list"),
    "not readable"
  )
})

test_that("a list has the checksum of the bytes it was read from (#38)", {
  local_pslr_clean()
  path <- write_test_list("net")
  checksum <- psl_source_checksum(path)
  parse <- parse_psl_bytes
  # Another process replaces the file between the read and the end.
  local_mocked_bindings(parse_psl_bytes = function(bytes) {
    write_test_list("org", path = path)
    parse(bytes)
  })
  engine <- psl_engine("path", path = path)
  expect_identical(psl_identity(engine), checksum)
  expect_true("net" %in% engine$snapshot$rules$canonical_rule)
})

test_that("a duplicate rule is no invalid list where warnings stop (#38)", {
  local_pslr_clean()
  url <- "https://example.test/list.dat"
  local_fake_transport(list(list(path = write_test_list("com"))))
  expect_warning(psl_refresh(url), "dropped 1 duplicate rule")
  withr::local_options(warn = 2)
  expect_error(psl_refresh(url, force = TRUE), "dropped 1 duplicate rule")
  # Nor is the cached one, which a skip activates.
  expect_error(psl_refresh(url, activate = TRUE), "dropped 1 duplicate rule")
})

test_that("psl_use('cache') activates the selected v2 snapshot", {
  local_pslr_clean()
  local_fake_transport()
  psl_refresh(force = TRUE)
  v <- psl_use("cache")
  expect_identical(v$source, "cache")
  expect_identical(psl_version()$source, "cache")
  expect_identical(public_suffix("www.example.co.uk"), "co.uk")
})

test_that("psl_use('cache') reports missing selected bytes with remediation", {
  local_pslr_clean()
  local_fake_transport()
  result <- psl_refresh(force = TRUE)
  unlink(psl_snapshot_bytes_path(result$checksum))

  expect_error(psl_use("cache"), "source file is missing")
  expect_error(psl_use("cache"), "psl_refresh\\(force = TRUE\\)")
})

test_that("psl_use('cache') reports tampered selected bytes as corruption", {
  local_pslr_clean()
  local_fake_transport()
  result <- psl_refresh(force = TRUE)
  writeLines("changed", psl_snapshot_bytes_path(result$checksum))

  expect_error(psl_use("cache"), "cache is corrupt: checksum mismatch")
  expect_error(psl_use("cache"), "psl_refresh\\(force = TRUE\\)")
})

test_that("a damaged cache never falls back to one an older pslr left", {
  dir <- local_pslr_clean()
  seed_old_cache(dir)
  local_fake_transport(list(list(path = write_test_list())))
  result <- psl_refresh(force = TRUE)
  writeLines("changed", psl_snapshot_bytes_path(result$checksum))

  expect_error(psl_use("cache"), "cache is corrupt: checksum mismatch")
  expect_error(psl_diff("bundled", "cache"), "cache is corrupt")
  expect_identical(psl_status("cache")$state, "unknown")
  expect_identical(psl_version()$source, "bundled")
})
