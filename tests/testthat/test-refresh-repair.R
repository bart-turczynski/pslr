# What a refresh does about damage it can repair, and how it reports that a
# list could not be saved.

repair_url <- "https://repair.example/list.dat"

repair_attempt <- function() {
  psl_read_source_state(repair_url)$record$last_result
}

# Two refreshes of `repair_url`, the second still to be made: the first list is
# cached, selected and active, and the transport now serves another one.
seed_repair <- function(env = parent.frame()) {
  local_pslr_clean(env)
  local_fake_transport(
    list(
      list(path = write_test_list("first.example")),
      list(path = write_test_list("second.example"))
    ),
    .env = env
  )
  psl_refresh(repair_url, activate = TRUE)$checksum
}

test_that("a refresh replaces a damaged descriptor", {
  damage <- list(
    unreadable = \(path) writeLines("not an rds file", path),
    empty = \(path) file.create(path),
    "no record" = \(path) saveRDS("no record", path),
    "missing field" = \(path) saveRDS(readRDS(path)[-3L], path),
    "impossible version" = \(path) {
      record <- readRDS(path)
      record$schema_version <- 0L
      saveRDS(record, path)
    },
    "another size" = \(path) {
      record <- readRDS(path)
      record$size <- 0L
      saveRDS(record, path)
    },
    "other bytes" = \(path) {
      record <- readRDS(path)
      record$checksum <- paste0("sha256:", strrep("0", 64L))
      saveRDS(record, path)
    }
  )
  for (what in names(damage)) {
    local_pslr_clean()
    list <- write_test_list("repaired.example")
    transport <- local_fake_transport(list(
      list(headers = c(ETag = "\"v1\""), path = list),
      list(status = 304L),
      list(path = list)
    ))
    first <- psl_refresh(repair_url)
    path <- psl_snapshot_descriptor_path(first$checksum)
    intact <- readRDS(path)
    damage[[what]](path)

    expect_error(psl_use("cache"), "psl_refresh(force = TRUE)", fixed = TRUE)
    expect_identical(psl_status("cache")$state, "unknown", info = what)
    expect_no_warning(result <- psl_refresh(repair_url, force = TRUE))

    expect_identical(result$outcome, "downloaded_unchanged", info = what)
    expect_identical(request_count(transport), 3L)
    fixed <- readRDS(path)
    expect_identical(fixed$checksum, first$checksum, info = what)
    expect_named(fixed, names(intact))
    expect_identical(psl_use("cache")$checksum, first$checksum)
    # Nothing temporary is left beside the pair.
    expect_length(
      list.files(psl_snapshot_dir(), all.files = TRUE, no.. = TRUE),
      2L
    )
  }
})

test_that("a readable descriptor is never rewritten", {
  local_pslr_clean()
  checksum <- psl_with_publish_lock(
    psl_publish_snapshot(
      write_test_list(),
      origin_url = "https://first.example"
    )
  )$checksum
  before <- folder_state(psl_snapshot_dir())
  again <- psl_with_publish_lock(
    psl_publish_snapshot(
      write_test_list(),
      origin_url = "https://other.example"
    )
  )
  expect_identical(again$origin_url, "https://first.example")
  expect_identical(folder_state(psl_snapshot_dir()), before)
})

test_that("a descriptor in a newer format is named and never replaced", {
  checksum <- seed_repair()
  activate_bundled()
  path <- psl_snapshot_descriptor_path(checksum)
  saveRDS(list(schema_version = 2L, new = "field"), path)
  unlink(file.path(psl_cache_dir(), "locks"), recursive = TRUE)
  before <- folder_state(psl_cache_dir())
  withr::local_options(pslr.transport = \(...) stop("a request was made"))

  expect_error(psl_use("cache"), "Update pslr")
  status <- psl_status("cache")
  expect_identical(status$state, "unknown")
  expect_match(status$message, "Update pslr")
  for (force in c(FALSE, TRUE)) {
    cnd <- expect_error(
      psl_refresh(repair_url, force = force),
      class = "pslr_refresh_schema_error"
    )
    expect_match(conditionMessage(cnd), "Update pslr")
  }
  expect_identical(folder_state(psl_cache_dir()), before)
})

test_that("a download a newer pslr already described is not written over", {
  local_pslr_clean()
  list <- write_test_list("described.example")
  checksum <- psl_source_checksum(list)
  dir.create(psl_snapshot_dir(), recursive = TRUE)
  saveRDS(
    list(schema_version = 2L, new = "field"),
    psl_snapshot_descriptor_path(checksum)
  )
  before <- folder_state(psl_snapshot_dir())
  local_fake_transport(list(list(path = list)))

  expect_error(psl_refresh(repair_url), class = "pslr_refresh_schema_error")
  expect_identical(folder_state(psl_snapshot_dir()), before)
  expect_identical(psl_read_selection()$status, "empty")
  expect_identical(psl_read_source_state(repair_url)$status, "empty")
})

test_that("a list that cannot be saved is a publication error, and recorded", {
  # A full disk, at each step of the commit. Recording the attempt goes through
  # one of those steps as well, so the disk is full only once.
  for (stage in c("bytes", "descriptor", "source_state", "selection")) {
    first <- seed_repair()
    active <- psl_version()
    disk <- new.env()
    disk$full <- TRUE
    withr::local_options(pslr.publish_interrupt = function(at) {
      if (disk$full && identical(at, stage)) {
        disk$full <- FALSE
        stop("No space left on device")
      }
    })

    cnd <- expect_error(
      psl_refresh(repair_url, force = TRUE, activate = TRUE),
      class = "pslr_refresh_publication_error"
    )

    expect_s3_class(cnd, "pslr_refresh_error")
    expect_match(conditionMessage(cnd), "could not be saved")
    expect_match(conditionMessage(cnd), "No space left on device")
    expect_identical(repair_attempt(), "publication_error", info = stage)
    expect_identical(psl_cache_selection()$checksum, first, info = stage)
    expect_identical(psl_version(), active, info = stage)
    expect_length(psl_locks_held(), 0L)

    # And the next refresh finishes the work.
    second <- psl_refresh(repair_url, force = TRUE, activate = TRUE)
    expect_false(identical(second$checksum, first))
    expect_identical(psl_cache_selection()$checksum, second$checksum)
    expect_identical(repair_attempt(), second$outcome)
  }
})

test_that("damage that cannot be replaced is never reported as a success", {
  checksum <- seed_repair()
  bytes <- psl_snapshot_bytes_path(checksum)
  unlink(bytes)
  dir.create(bytes)
  local_fake_transport(list(list(path = write_test_list("first.example"))))
  expect_error(
    psl_refresh(repair_url, force = TRUE),
    "Could not replace the damaged list",
    class = "pslr_refresh_publication_error"
  )
})

test_that("a failed repair is recorded as well", {
  checksum <- seed_repair()
  writeLines("damaged", psl_snapshot_descriptor_path(checksum))
  local_fake_transport(list(list(path = write_test_list("first.example"))))
  withr::local_options(pslr.publish_interrupt = function(at) {
    if (identical(at, "descriptor")) stop("No space left on device")
  })
  expect_error(
    psl_refresh(repair_url),
    class = "pslr_refresh_publication_error"
  )
  expect_identical(repair_attempt(), "publication_error")
})

test_that("a cached list this version cannot parse is a classed error", {
  # An older pslr accepted a rule that this one refuses.
  local_pslr_clean()
  path <- write_test_list("!com")
  local_mocked_bindings(psl_accept_body = function(response, ...) {
    list(checksum = psl_source_checksum(response$body_path), rules = NULL)
  })
  local_fake_transport(list(list(path = path)))
  psl_refresh(repair_url)
  before <- psl_version()
  expect_error(
    psl_refresh(repair_url, activate = TRUE),
    class = "pslr_refresh_validation_error"
  )
  expect_error(psl_use("cache"), "at least two labels")
  expect_identical(psl_version(), before)
})

test_that("a skip that cannot be saved is a publication error as well", {
  first <- seed_repair()
  withr::local_options(pslr.publish_interrupt = function(at) {
    if (identical(at, "selection")) stop("No space left on device")
  })
  expect_error(
    psl_refresh(repair_url),
    class = "pslr_refresh_publication_error"
  )
  expect_identical(repair_attempt(), "publication_error")
  expect_identical(psl_cache_selection()$checksum, first)
})

test_that("a busy cache keeps its class and its single wait", {
  first <- seed_repair()
  start <- as.POSIXct("2026-07-01", tz = "UTC")
  clock <- new.env()
  clock$now <- start
  publish <- psl_lock_path(psl_publish_lock_name)
  withr::local_options(
    pslr.clock = \() clock$now,
    pslr.lock_sleep = \(seconds) clock$now <- clock$now + seconds,
    pslr.lock_try_create = \(path) {
      !identical(path, publish) && dir.create(path, showWarnings = FALSE)
    }
  )
  expect_error(
    psl_refresh(repair_url, force = TRUE),
    class = "pslr_refresh_busy"
  )
  waited <- as.numeric(clock$now - start, units = "secs")
  # The sum of many short waits can miss 10 by a rounding error.
  expect_gte(waited, 9.99)
  expect_lt(waited, 10.1)
  expect_identical(psl_cache_selection()$checksum, first)
})

test_that("a record that arrives cut off never gets a published name", {
  dir <- withr::local_tempdir()
  local_mocked_bindings(
    # What a full disk does to a small record: every write is buffered, and
    # closing the file loses it without an error.
    saveRDS = function(object, file) invisible(NULL),
    .package = "base"
  )
  expect_error(
    psl_store_append(dir, \(g) list(generation = g)),
    "Could not write a complete record"
  )
  expect_length(list.files(dir, all.files = TRUE, no.. = TRUE), 0L)
})
