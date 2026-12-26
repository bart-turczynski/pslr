# `psl_status()` is pure inspection: every test here runs offline, against a
# private cache directory, with an injected clock. Nothing in this file makes a
# request, and the state machine is driven by publishing records directly.

status_now <- as.POSIXct("2026-07-20 12:00:00", tz = "UTC")

# Publish snapshot bytes and return their checksum identity. The bytes are
# opaque here -- status never parses a list -- unless a test activates them.
publish_status_bytes <- function(text = "// psl bytes\n", ...) {
  path <- tempfile("pslr-status-", fileext = ".dat")
  con <- file(path, open = "wb")
  writeBin(charToRaw(text), con)
  close(con)
  psl_with_publish_lock(psl_publish_snapshot(path, ...))$checksum
}

publish_status_source <- function(checksum, ..., url = psl_official_url) {
  psl_with_publish_lock(
    psl_publish_source_state(url, checksum = checksum, ...)
  )
}

publish_status_selection <- function(checksum, url = psl_official_url) {
  psl_with_publish_lock(psl_publish_selection(checksum, request_url = url))
}

# Seed the ordinary healthy shape: one published snapshot, one source record
# confirming it `days` ago, and a selection naming it.
seed_confirmed_cache <- function(days = 1, text = "// psl bytes\n") {
  checksum <- publish_status_bytes(text)
  checked_at <- psl_format_time(status_now - days * 86400)
  publish_status_source(
    checksum,
    checked_at = checked_at,
    retrieved_at = checked_at,
    next_check_at = psl_format_time(psl_next_check_at(checked_at))
  )
  publish_status_selection(checksum)
  checksum
}

# Replace the newest generation of a stream with unreadable bytes.
corrupt_stream <- function(dir) {
  generations <- psl_generation_numbers(dir)
  target <- if (length(generations)) max(generations) else 1L
  dir.create(dir, recursive = TRUE, showWarnings = FALSE)
  writeLines("not an rds file", file.path(dir, psl_generation_name(target)))
  invisible(dir)
}

status_lines <- function(x) paste(format(x), collapse = "\n")

test_that("the status row has the documented columns, types, and shape", {
  local_pslr_clean()
  status <- psl_status("bundled", now = status_now)
  expect_s3_class(status, "psl_status")
  expect_s3_class(status, "data.frame")
  expect_identical(nrow(status), 1L)
  expect_named(
    status,
    c(
      "state",
      "snapshot",
      "source_kind",
      "request_url",
      "checksum",
      "source_checksum",
      "content_date",
      "retrieved_at",
      "checked_at",
      "next_check_at",
      "snapshot_age_days",
      "check_age_days",
      "check_due",
      "message"
    )
  )
  expect_type(status$state, "character")
  expect_type(status$snapshot, "character")
  expect_type(status$source_kind, "character")
  expect_type(status$request_url, "character")
  expect_type(status$checksum, "character")
  expect_type(status$source_checksum, "character")
  expect_s3_class(status$content_date, "POSIXct")
  expect_s3_class(status$retrieved_at, "POSIXct")
  expect_s3_class(status$checked_at, "POSIXct")
  expect_s3_class(status$next_check_at, "POSIXct")
  expect_type(status$snapshot_age_days, "double")
  expect_type(status$check_age_days, "double")
  expect_type(status$check_due, "logical")
  expect_type(status$message, "character")
})

test_that("every snapshot selector returns the same one-row schema", {
  local_pslr_clean()
  seed_confirmed_cache()
  rows <- lapply(c("active", "cache", "bundled"), psl_status, now = status_now)
  expect_identical(vapply(rows, nrow, integer(1L)), c(1L, 1L, 1L))
  expect_identical(
    vapply(rows, \(row) row$snapshot, character(1L)),
    c("active", "cache", "bundled")
  )
  expect_named(rows[[2L]], names(rows[[1L]]))
  expect_named(rows[[3L]], names(rows[[1L]]))
})

test_that("an invalid snapshot selector is an error", {
  local_pslr_clean()
  expect_error(psl_status("everything"), "`snapshot` must be one of")
  expect_error(psl_status(c("cache", "bundled")), "`snapshot` must be one of")
  expect_error(psl_status(1L), "`snapshot` must be one of")
})

test_that("unexpected arguments and a bad clock are errors", {
  local_pslr_clean()
  expect_error(psl_status("bundled", nonsense = TRUE), "Unexpected argument")
  expect_error(psl_status("bundled", now = "2026-07-20"), "`now` must be")
  expect_error(psl_status("bundled", now = NA), "`now` must be")
})

test_that("a missing cache is a status, not an error", {
  local_pslr_clean()
  status <- psl_status("cache", now = status_now)
  expect_identical(status$state, "missing")
  expect_identical(status$source_kind, "missing")
  expect_identical(status$checksum, NA_character_)
  expect_match(status$message, "psl_refresh")
  expect_match(status_lines(status), "No cached snapshot")
})

test_that("build provenance associates the bundled bytes with their source", {
  local_pslr_clean()
  status <- psl_status("bundled", now = status_now)
  # The association names a source but proves nothing about its current bytes,
  # so the strongest claim available is `never_checked`.
  expect_identical(status$state, "never_checked")
  expect_identical(status$source_kind, "bundled")
  expect_identical(status$request_url, psl_official_url)
  expect_identical(status$checksum, pslr_bundled$meta$checksum)
  expect_identical(status$source_checksum, NA_character_)
  expect_identical(status$checked_at, psl_as_time(NA))
  expect_false(is.na(status$content_date))
  printed <- status_lines(status)
  expect_match(printed, "Never checked against its source")
  expect_no_match(printed, "No remote source")
})

test_that("bundled metadata without a canonical url stays untracked", {
  local_pslr_clean()
  legacy <- pslr_bundled
  legacy$meta$canonical_url <- NULL
  local_mocked_bindings(pslr_bundled = legacy)
  status <- psl_status("bundled", now = status_now)
  expect_identical(status$state, "untracked")
  expect_identical(status$request_url, NA_character_)
  expect_match(status_lines(status), "No remote source")
})

test_that("a custom path snapshot is untracked", {
  local_pslr_clean()
  psl_use("path", path = write_test_list())
  status <- psl_status("active", now = status_now)
  expect_identical(status$state, "untracked")
  expect_identical(status$source_kind, "path")
  expect_identical(status$request_url, NA_character_)
  expect_not_called_outdated(status)
})

test_that("a known source with no successful check is never_checked", {
  local_pslr_clean()
  checksum <- publish_status_bytes()
  publish_status_source(checksum, retrieved_at = "2026-07-01T00:00:00Z")
  publish_status_selection(checksum)
  status <- psl_status("cache", now = status_now)
  expect_identical(status$state, "never_checked")
  expect_identical(status$source_kind, "cache")
  expect_identical(status$request_url, psl_official_url)
  expect_identical(status$checksum, checksum)
  expect_true(is.na(status$checked_at))
  expect_true(is.na(status$check_age_days))
  expect_match(status_lines(status), "Never checked")
  expect_not_called_outdated(status)
})

test_that("a confirmed checksum inside the interval is confirmed_current", {
  local_pslr_clean()
  checksum <- seed_confirmed_cache(days = 2)
  status <- psl_status("cache", now = status_now)
  expect_identical(status$state, "confirmed_current")
  expect_identical(status$source_checksum, checksum)
  expect_false(status$check_due)
  expect_equal(status$check_age_days, 2)
  expect_false(is.na(status$next_check_at))
  expect_identical(status$message, NA_character_)
  expect_match(status_lines(status), "Confirmed current")
})

test_that("an elapsed interval is check_due and never reads as an update", {
  local_pslr_clean()
  seed_confirmed_cache(days = 9)
  status <- psl_status("cache", now = status_now)
  expect_identical(status$state, "check_due")
  expect_true(status$check_due)
  expect_equal(status$check_age_days, 9)
  expect_match(status_lines(status), "Freshness check due")
  # The whole point of the redesign: age alone is never phrased as an update.
  expect_not_called_outdated(status)
  expect_identical(status$message, NA_character_)
})

test_that("check_due honors a retained reminder interval", {
  local_pslr_clean()
  psl_store_append(
    psl_reminder_stream_dir(),
    \(g) new_psl_reminder_pref(TRUE, interval = 30L, generation = g),
    validate_psl_reminder_pref
  )
  seed_confirmed_cache(days = 9)
  status <- psl_status("cache", now = status_now)
  expect_identical(status$state, "confirmed_current")
  expect_false(status$check_due)
})

test_that("an observed different source checksum is update_available", {
  local_pslr_clean()
  selected <- publish_status_bytes("// selected bytes\n")
  newer <- publish_status_bytes("// newer bytes\n")
  publish_status_selection(selected)
  publish_status_source(
    newer,
    checked_at = psl_format_time(status_now - 3600)
  )
  status <- psl_status("cache", now = status_now)
  expect_identical(status$state, "update_available")
  expect_identical(status$checksum, selected)
  expect_identical(status$source_checksum, newer)
  expect_false(status$check_due)
  expect_match(status_lines(status), "A newer snapshot was downloaded")
  expect_not_called_outdated(status)
})

test_that("the active engine reports its own cached snapshot", {
  local_pslr_clean()
  path <- write_test_list()
  checksum <- psl_source_checksum(path)
  checked_at <- psl_format_time(status_now - 86400)
  psl_with_publish_lock(psl_publish_snapshot(path, checksum = checksum))
  publish_status_source(checksum, checked_at = checked_at)
  publish_status_selection(checksum)
  psl_use("cache")
  status <- psl_status("active", now = status_now)
  expect_identical(status$state, "confirmed_current")
  expect_identical(status$source_kind, "cache")
  expect_identical(status$checksum, checksum)
  expect_identical(status$request_url, psl_official_url)
})

test_that("an active snapshot older than the source is update_available", {
  local_pslr_clean()
  path <- write_test_list()
  active_checksum <- psl_source_checksum(path)
  psl_with_publish_lock(
    psl_publish_snapshot(path, checksum = active_checksum)
  )
  publish_status_selection(active_checksum)
  psl_use("cache")
  newer <- publish_status_bytes("// newer bytes\n")
  publish_status_source(
    newer,
    checked_at = psl_format_time(status_now - 3600)
  )
  status <- psl_status("active", now = status_now)
  expect_identical(status$state, "update_available")
  expect_identical(status$source_checksum, newer)
  expect_match(status_lines(status), "is not active")
})

test_that("the active list is compared with the source it came from", {
  first <- "https://first.example/psl.dat"
  second <- "https://second.example/psl.dat"
  activate <- list(
    refresh = \() psl_refresh(first, activate = TRUE),
    use = \() {
      psl_refresh(first)
      psl_use("cache")
    }
  )
  for (how in names(activate)) {
    local_pslr_clean()
    local_fake_transport(list(
      list(path = write_test_list()),
      list(path = write_test_list("other.example"))
    ))
    activate[[how]]()
    # Selects a list of another source, and activates nothing.
    psl_refresh(second)
    active <- psl_status("active")
    expect_identical(active$request_url, first, info = how)
    expect_identical(active$state, "confirmed_current", info = how)
    expect_identical(active$source_checksum, active$checksum, info = how)
    expect_identical(psl_status("cache")$request_url, second, info = how)
  }
})

test_that("the advice for another source asks for its address", {
  local_pslr_clean()
  advice <- function(state, url) {
    row <- psl_status("bundled", now = status_now)
    row$state <- state
    row$request_url <- url
    row$check_age_days <- 9
    gsub("\\s+", " ", status_lines(row))
  }
  for (state in c("update_available", "never_checked", "check_due")) {
    expect_no_match(advice(state, psl_official_url), "with the address")
    expect_match(
      advice(state, "https://lists.example/psl.dat"),
      "\\) with the address of its source to"
    )
  }
})

test_that("one status call reads the cache selection once", {
  local_pslr_clean()
  seed_confirmed_cache()
  reads <- new.env(parent = emptyenv())
  reads$n <- 0L
  read_selection <- psl_cache_selection
  local_mocked_bindings(psl_cache_selection = function() {
    reads$n <- reads$n + 1L
    read_selection()
  })
  expect_identical(
    psl_status("cache", now = status_now)$state,
    "confirmed_current"
  )
  expect_identical(reads$n, 1L)
})

test_that("a corrupt selection record degrades to unknown, not an error", {
  local_pslr_clean()
  seed_confirmed_cache()
  corrupt_stream(psl_selection_stream_dir())
  status <- psl_status("cache", now = status_now)
  expect_identical(status$state, "unknown")
  expect_match(status$message, "psl_refresh\\(force = TRUE\\)")
  expect_match(status_lines(status), "Freshness unknown")
})

test_that("a corrupt source record leaves the active engine inspectable", {
  local_pslr_clean()
  path <- write_test_list()
  checksum <- psl_source_checksum(path)
  psl_with_publish_lock(psl_publish_snapshot(path, checksum = checksum))
  publish_status_source(checksum, checked_at = psl_format_time(status_now))
  publish_status_selection(checksum)
  psl_use("cache")
  corrupt_stream(psl_source_stream_dir(psl_official_url))
  status <- psl_status("active", now = status_now)
  expect_identical(status$state, "unknown")
  expect_identical(status$source_kind, "cache")
  expect_identical(status$checksum, checksum)
  expect_match(status$message, "could not read")
  # The engine itself keeps working; inspection never took it away.
  expect_identical(public_suffix("a.co.uk"), "co.uk")
})

test_that("a selected snapshot whose bytes are gone is unknown", {
  local_pslr_clean()
  checksum <- seed_confirmed_cache()
  unlink(psl_snapshot_bytes_path(checksum))
  status <- psl_status("cache", now = status_now)
  expect_identical(status$state, "unknown")
  expect_match(status$message, "not published")
})

test_that("tampered snapshot bytes are unknown rather than confirmed", {
  local_pslr_clean()
  checksum <- seed_confirmed_cache()
  writeLines("// tampered", psl_snapshot_bytes_path(checksum))
  status <- psl_status("cache", now = status_now)
  expect_identical(status$state, "unknown")
  expect_match(status$message, "no longer match their checksum")
})

test_that("a backwards clock yields NA ages and unknown, not a claim", {
  local_pslr_clean()
  checksum <- publish_status_bytes()
  url <- "https://example.test/list.dat"
  publish_status_source(
    checksum,
    checked_at = psl_format_time(status_now + 86400),
    url = url
  )
  publish_status_selection(checksum, url = url)
  skewed <- psl_status("cache", now = status_now)
  expect_identical(skewed$state, "unknown")
  expect_true(is.na(skewed$check_age_days))
  expect_true(is.na(skewed$check_due))
  expect_match(skewed$message, "clock")
  # The list comes from another address than the one a bare call asks (#36).
  expect_match(
    skewed$message,
    "psl_refresh(force = TRUE) with the address of its source",
    fixed = TRUE
  )
})

test_that("a future content date reports an unknown snapshot age", {
  local_pslr_clean()
  checksum <- publish_status_bytes(
    content_date = psl_format_time(status_now + 86400)
  )
  publish_status_selection(checksum)
  status <- psl_status("cache", now = status_now)
  expect_true(is.na(status$snapshot_age_days))
  expect_false(is.na(status$content_date))
})

# ---------------------------------------------------------------------------
# The bundled list against the official download
# ---------------------------------------------------------------------------

# Publish a list naming this upstream version as the last thing the official
# address served, `days` ago, and report the bundled list's status.
status_after_download <- function(version = NULL, commit = NULL, days = 1) {
  local_pslr_clean(parent.frame())
  path <- write_test_list(header = upstream_header(version, commit))
  header <- psl_read_list_header(path)
  published <- psl_with_publish_lock(psl_publish_snapshot(
    path,
    content_date = header$content_date,
    commit = header$commit
  ))
  publish_status_source(
    published$checksum,
    checked_at = psl_format_time(status_now - days * 86400)
  )
  status <- psl_status("bundled", now = status_now)
  expect_identical(status$source_checksum, published$checksum)
  status
}

test_that("a download of the bundled commit is the bundled list", {
  same <- pslr_bundled$meta$commit
  bundled_at <- psl_parse_list_date(pslr_bundled$meta$list_date)
  version <- format(bundled_at, "%Y-%m-%d_%H-%M-%S_UTC", tz = "UTC")
  status <- status_after_download(version, same)
  expect_identical(status$state, "confirmed_current")
  expect_false(status$checksum == status$source_checksum)
  expect_match(status_lines(status), "The source confirmed this list 1.0 days")

  status <- status_after_download(version, same, days = 9)
  expect_identical(status$state, "check_due")
  # The commit alone decides that: neither a missing nor another date does.
  status <- status_after_download(NULL, same)
  expect_identical(status$state, "confirmed_current")
  status <- status_after_download("2020-01-01_00-00-00_UTC", same)
  expect_identical(status$state, "confirmed_current")
})

test_that("only a download newer than the bundled list is an update", {
  other <- strrep("0a", 20L)
  bundled_at <- psl_parse_list_date(pslr_bundled$meta$list_date)
  spell <- \(at) format(at, "%Y-%m-%d_%H-%M-%S_UTC", tz = "UTC")

  older <- status_after_download(spell(bundled_at - 1), other)
  expect_identical(older$state, "never_checked")
  expect_not_called_outdated(older)
  expect_match(status_lines(older), "The last check found an older list")
  expect_match(status_lines(older), "Run\\s+psl_refresh\\(\\)\\s+to\\s+check")
  # The date is enough on its own.
  older <- status_after_download(spell(bundled_at - 1))
  expect_identical(older$state, "never_checked")

  newer <- status_after_download(spell(bundled_at + 1), other)
  expect_identical(newer$state, "update_available")
  expect_match(status_lines(newer), "found a newer list")
  # Another commit of the same second is not from before the bundled one.
  level <- status_after_download(spell(bundled_at), other)
  expect_identical(level$state, "update_available")
})

test_that("a download without usable version lines compares by checksum", {
  other <- strrep("0a", 20L)
  for (header in list(
    list(NULL, NULL),
    list("some time in 2020", NULL),
    list("some time in 2020", "abc"),
    list(NULL, other)
  )) {
    status <- status_after_download(header[[1L]], header[[2L]])
    expect_identical(status$state, "update_available")
  }
  # The very bytes of the bundled list, which carry neither line.
  local_pslr_clean()
  path <- tempfile(fileext = ".dat")
  file.copy(bundled_dat_path(), path)
  checksum <- psl_with_publish_lock(psl_publish_snapshot(path))$checksum
  publish_status_source(
    checksum,
    checked_at = psl_format_time(status_now - 86400)
  )
  status <- psl_status("bundled", now = status_now)
  expect_identical(status$state, "confirmed_current")
})

test_that("two downloads from one address compare by checksum alone", {
  # A mirror could change rules and keep the commit line, so the lines decide
  # nothing here, not even that the later download names an older version.
  local_pslr_clean()
  same <- upstream_header("2026-09-05_14-17-12_UTC", strrep("0a", 20L))
  old <- upstream_header("2020-01-01_00-00-00_UTC", strrep("1b", 20L))
  publish <- function(path) {
    header <- psl_read_list_header(path)
    psl_with_publish_lock(psl_publish_snapshot(
      path,
      content_date = header$content_date,
      commit = header$commit
    ))$checksum
  }
  selected <- publish(write_test_list(header = same))
  publish_status_selection(selected)
  for (path in c(
    write_test_list("changed.example", header = same),
    write_test_list("changed.example", header = old)
  )) {
    observed <- publish(path)
    publish_status_source(
      observed,
      checked_at = psl_format_time(status_now - 86400)
    )
    status <- psl_status("cache", now = status_now)
    expect_identical(status$state, "update_available")
  }
})

test_that("a refresh stores the date and commit the download names", {
  local_pslr_clean()
  commit <- strrep("0a", 20L)
  path <- write_test_list(
    header = upstream_header("2026-12-23_14-22-00_UTC", commit)
  )
  local_fake_transport(list(list(path = path)))
  result <- psl_refresh()
  expect_identical(result$snapshot$content_date, "2026-12-23T14:22:00Z")
  expect_identical(result$snapshot$commit, commit)

  at <- as.POSIXct("2026-12-23 14:22:00", tz = "UTC")
  expect_identical(psl_status("cache")$content_date, at)
  row <- psl_snapshots()
  expect_identical(row$content_date[row$checksum == result$checksum], at)
})

test_that("a list saved without its date and commit is read for them", {
  # pslr 1.2.x stored neither, and a descriptor is never rewritten.
  local_pslr_clean()
  at <- as.POSIXct("2020-01-01 00:00:00", tz = "UTC")
  path <- write_test_list(header = upstream_header("2020-01-01_00-00-00_UTC"))
  checksum <- psl_with_publish_lock(psl_publish_snapshot(path))$checksum
  expect_identical(
    psl_read_snapshot_descriptor(checksum)$content_date,
    NA_character_
  )
  publish_status_selection(checksum)
  publish_status_source(
    checksum,
    checked_at = psl_format_time(status_now - 86400)
  )
  dated <- function() {
    row <- psl_snapshots(verify = TRUE)
    row$content_date[row$checksum == checksum]
  }
  expect_identical(psl_status("cache", now = status_now)$content_date, at)
  expect_identical(dated(), at)
  expect_identical(
    psl_status("bundled", now = status_now)$state,
    "never_checked"
  )

  # Changed bytes are not the list that was saved, so they say nothing. The
  # inventory notices the same number of them only when asked to verify.
  bytes <- psl_snapshot_bytes_path(checksum)
  writeLines(sub("2020-01", "2030-01", readLines(bytes), fixed = TRUE), bytes)
  expect_true(is.na(dated()))
  expect_identical(psl_status("bundled", now = status_now)$state, "unknown")
  unlink(bytes)
  expect_true(is.na(dated()))
  expect_identical(psl_status("bundled", now = status_now)$state, "unknown")
})

test_that("the bundled list under a later upstream commit is the same list", {
  # The official address names the newest commit of the upstream repository,
  # which need not have touched the list.
  local_pslr_clean()
  bundled <- readBin(bundled_dat_path(), "raw", file.size(bundled_dat_path()))
  state_of <- function(header, extra = character()) {
    path <- withr::local_tempfile(fileext = ".dat")
    con <- file(path, open = "wb")
    writeLines(header, con, sep = "\n")
    writeBin(bundled, con)
    writeLines(extra, con, sep = "\n")
    close(con)
    checksum <- psl_with_publish_lock(psl_publish_snapshot(path))$checksum
    publish_status_source(
      checksum,
      checked_at = psl_format_time(status_now - 86400)
    )
    psl_status("bundled", now = status_now)$state
  }
  # Later than the bundled list, whichever that is.
  later <- psl_parse_list_date(pslr_bundled$meta$list_date) + 86400
  header <- c(
    format(later, "// VERSION: %Y-%m-%d_%H-%M-%S_UTC", tz = "UTC"),
    paste0("// COMMIT: ", strrep("0a", 20L)),
    ""
  )
  expect_identical(state_of(header), "confirmed_current")
  expect_identical(state_of(header, "// one more line"), "update_available")
})

test_that("a damaged copy of the last download makes no claim about it", {
  damage <- list(
    descriptor = \(checksum) {
      writeLines("not an rds file", psl_snapshot_descriptor_path(checksum))
    },
    bytes = \(checksum) {
      writeLines("// changed", psl_snapshot_bytes_path(checksum))
    },
    folder = \(checksum) {
      unlink(psl_snapshot_bytes_path(checksum))
      dir.create(psl_snapshot_bytes_path(checksum))
    }
  )
  for (what in names(damage)) {
    local_pslr_clean()
    checksum <- publish_status_bytes("// newer bytes\n")
    publish_status_source(
      checksum,
      checked_at = psl_format_time(status_now - 86400)
    )
    expect_identical(
      psl_status("bundled", now = status_now)$state,
      "update_available"
    )
    damage[[what]](checksum)
    status <- psl_status("bundled", now = status_now)
    expect_identical(status$state, "unknown", info = what)
    expect_match(status$message, "could not read the last downloaded list")
    expect_s3_class(psl_snapshots(), "psl_snapshots")
    expect_s3_class(psl_snapshots(verify = TRUE), "psl_snapshots")
  }
  local_pslr_clean()
  checksum <- publish_status_bytes("// newer bytes\n")
  publish_status_source(
    checksum,
    checked_at = psl_format_time(status_now - 86400)
  )
  saveRDS(list(schema_version = 2L), psl_snapshot_descriptor_path(checksum))
  status <- psl_status("bundled", now = status_now)
  expect_identical(status$state, "unknown")
  expect_match(status$message, "Update pslr")
})

test_that("inspection writes nothing to the cache directory", {
  cache <- local_pslr_clean()
  seed_confirmed_cache(days = 9)
  before <- sort(list.files(cache, recursive = TRUE))
  for (selector in c("active", "cache", "bundled")) {
    psl_status(selector, now = status_now)
  }
  expect_identical(sort(list.files(cache, recursive = TRUE)), before)
})

test_that("printing returns the row invisibly and shows the source", {
  local_pslr_clean()
  seed_confirmed_cache(days = 2)
  status <- psl_status("cache", now = status_now)
  printed <- paste(capture.output(result <- print(status)), collapse = "\n")
  expect_identical(result, status)
  expect_match(printed, "<psl_status: confirmed_current>")
  expect_match(printed, "source:", fixed = TRUE)
  expect_match(printed, psl_official_url, fixed = TRUE)
  expect_match(printed, "checked:", fixed = TRUE)
  expect_type(format(status), "character")
})

test_that("a cache record that names an address with a login is damaged", {
  local_pslr_clean()
  # Written by hand: pslr itself refuses such an address, so it saves none.
  plant <- function(dir, field) {
    path <- file.path(dir, psl_generation_name(1L))
    record <- readRDS(path)
    record[[field]] <- "https://user:secret@e.test/"
    saveRDS(record, path)
  }
  seen <- function(expr) {
    warned <- capture_warnings(
      out <- tryCatch(
        capture.output(print(expr), print(as.list(expr))),
        error = condition_text
      )
    )
    paste(c(out, warned), collapse = "\n")
  }
  checksum <- seed_confirmed_cache()
  plant(psl_selection_stream_dir(), "request_url")
  path <- psl_snapshot_descriptor_path(checksum)
  descriptor <- readRDS(path)
  descriptor$origin_url <- "https://user:secret@e.test/"
  saveRDS(descriptor, path)

  expect_identical(psl_status("cache", now = status_now)$state, "unknown")
  expect_no_match(seen(psl_status("cache", now = status_now)), "secret")
  expect_no_match(seen(psl_status("bundled", now = status_now)), "secret")
  expect_no_match(seen(psl_snapshots(verify = TRUE)), "secret")
  expect_no_match(seen(psl_use("cache")), "secret")
  expect_no_match(seen(psl_diff("bundled", "cache")), "secret")
  expect_no_match(seen(psl_cache_prune()), "secret")
})

test_that("part of a status prints as a data frame", {
  part <- psl_status("bundled")[c("state", "message")]
  expect_output(print(part), "never_checked")
  expect_length(format(part), 2L)
})

test_that("a status filtered to an NA row prints as a data frame (#39)", {
  local_pslr_clean()
  status <- psl_status("bundled")
  none <- status[NA_integer_, ]
  expect_output(print(none), "NA")
  expect_no_error(format(none))
  expect_output(print(status[status$check_due, ]), "NA")
})

test_that("a POSIXlt `now` is the same moment as its POSIXct (#36)", {
  local_pslr_clean()
  now <- as.POSIXct("2026-12-24 12:00:00", tz = "UTC")
  expect_identical(
    psl_status(now = as.POSIXlt(now, tz = "America/New_York")),
    psl_status(now = now)
  )
})
