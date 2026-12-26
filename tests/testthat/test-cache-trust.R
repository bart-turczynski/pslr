# Which cached list is selected, and what happens when the record that says so
# cannot be trusted: a damaged record never brings back an older list, and a
# cache in a newer format is never written to.

trust_url <- "https://example.test/list.dat"

# Refresh `trust_url` once per list, so the cache holds that history and the
# last list is selected. Returns the checksums, oldest first.
seed_trust_cache <- function(n = 2L, env = parent.frame()) {
  local_pslr_clean(env)
  vapply(
    seq_len(n),
    function(i) {
      list <- write_test_list(sprintf("trust%d.example", i))
      local_fake_transport(list(list(path = list)))
      psl_refresh(trust_url, force = TRUE)$checksum
    },
    character(1L)
  )
}

trust_streams <- function() {
  c(
    selection = psl_selection_stream_dir(),
    source = psl_source_stream_dir(trust_url)
  )
}

# Damage the given generations of a stream: `bytes` is not an RDS file, `value`
# is one that holds no record, and `version` is a record no pslr ever wrote.
damage_generations <- function(dir, generations, how = "bytes") {
  for (generation in generations) {
    path <- file.path(dir, psl_generation_name(generation))
    record <- readRDS(path)
    switch(
      how,
      bytes = writeLines("not an rds file", path),
      value = saveRDS("no record", path),
      version = {
        record$schema_version <- 0L
        saveRDS(record, path)
      }
    )
  }
}

# Add the generation a later pslr with a newer format would write.
add_newer_generation <- function(dir, version = 2L) {
  generation <- max(0L, psl_generation_numbers(dir)) + 1L
  dir.create(dir, recursive = TRUE, showWarnings = FALSE)
  saveRDS(
    list(schema_version = version, generation = generation, new = "field"),
    file.path(dir, psl_generation_name(generation))
  )
}

# A transport no test may reach.
local_no_request <- function(env = parent.frame()) {
  withr::local_options(
    pslr.transport = function(...) stop("a request was made"),
    .local_envir = env
  )
}

# The two sources that need no cache still work, and the error left the active
# list alone.
expect_other_sources_work <- function() {
  before <- psl_version()
  expect_error(psl_use("cache"))
  expect_identical(psl_version(), before)
  custom <- write_test_list("custom.example")
  expect_identical(psl_use("path", path = custom)$source, "path")
  expect_identical(public_suffix("a.custom.example"), "custom.example")
  expect_identical(psl_use("bundled")$source, "bundled")
  expect_identical(public_suffix("a.co.uk"), "co.uk")
}

test_that("a damaged newest selection never brings back an older list", {
  for (how in c("bytes", "value", "version")) {
    lists <- seed_trust_cache()
    damage_generations(psl_selection_stream_dir(), 2L, how)

    expect_error(psl_use("cache"), "Run psl_refresh().", fixed = TRUE)
    expect_error(
      psl_diff("bundled", "cache"),
      "the record of the selected list is damaged"
    )
    expect_other_sources_work()
    status <- psl_status("cache")
    expect_identical(status$state, "unknown")
    expect_match(status$message, "could not read the cache selection record")
    expect_false(any(psl_snapshots()$selected_cache))
    expect_warning(removed <- psl_cache_prune(keep = 0L), "No list was deleted")
    expect_identical(nrow(removed), 0L)

    # A plain refresh, here one that makes no request, repairs the record.
    local_no_request()
    expect_identical(psl_refresh(trust_url)$outcome, "skipped_recently")
    expect_identical(psl_use("cache")$checksum, lists[[2L]])
    expect_identical(nrow(psl_diff("cache", "cache")), 0L)
  }
})

test_that("a damaged newest source record never brings back an older list", {
  lists <- seed_trust_cache()
  dir <- psl_source_stream_dir(trust_url)
  damage_generations(dir, 2L)

  # The older record would still be inside its courtesy window. A refresh that
  # fails must not record it as the current one either.
  withr::local_options(pslr.transport = function(...) {
    stop(psl_refresh_transport_error("down", reason = "connect"))
  })
  before <- list.files(dir)
  expect_error(psl_refresh(trust_url), class = "pslr_refresh_transport_error")
  expect_identical(list.files(dir), before)
  expect_identical(psl_status("cache")$state, "unknown")

  transport <- local_fake_transport(
    list(list(path = write_test_list("trust2.example")))
  )
  result <- psl_refresh(trust_url)
  expect_identical(request_count(transport), 1L)
  expect_identical(result$checksum, lists[[2L]])
  expect_identical(psl_use("cache")$checksum, lists[[2L]])
  expect_identical(psl_status("cache")$state, "confirmed_current")
})

test_that("a half-saved refresh over a damaged record keeps the newer one", {
  lists <- seed_trust_cache()
  dir <- psl_source_stream_dir(trust_url)
  damage_generations(dir, 2L)
  local_fake_transport(list(list(path = write_test_list("trust3.example"))))
  withr::local_options(pslr.publish_interrupt = function(at) {
    if (identical(at, "selection")) stop("No space left on device")
  })
  expect_error(
    psl_refresh(trust_url),
    class = "pslr_refresh_publication_error"
  )
  # The list just downloaded is what the source has, not the oldest one.
  current <- psl_read_source_state(trust_url)$record$checksum
  expect_false(current %in% lists)
  expect_identical(psl_cache_selection()$checksum, lists[[2L]])
})

test_that("a record in the wrong place, or with a field twice, is damage", {
  other <- "https://other.test/list.dat"
  cases <- list(
    "older selection over the newest" = \() {
      dir <- psl_selection_stream_dir()
      file.copy(
        file.path(dir, psl_generation_name(1L)),
        file.path(dir, psl_generation_name(2L)),
        overwrite = TRUE
      )
    },
    "a field twice" = \() {
      path <- file.path(psl_selection_stream_dir(), psl_generation_name(2L))
      old <- readRDS(
        file.path(psl_selection_stream_dir(), psl_generation_name(1L))
      )
      saveRDS(c(old["checksum"], readRDS(path)), path)
    },
    "a stored condition" = \() {
      path <- file.path(psl_selection_stream_dir(), psl_generation_name(2L))
      saveRDS(structure(42L, class = "condition"), path)
    }
  )
  for (what in names(cases)) {
    seed_trust_cache()
    cases[[what]]()
    expect_error(psl_use("cache"), "PSL cache is corrupt", info = what)
    expect_identical(psl_status("cache")$state, "unknown", info = what)
  }

  seed_trust_cache()
  local_fake_transport(list(list(path = write_test_list("other.example"))))
  psl_refresh(other)
  file.copy(
    file.path(psl_source_stream_dir(other), psl_generation_name(1L)),
    file.path(psl_source_stream_dir(trust_url), psl_generation_name(1L)),
    overwrite = TRUE
  )
  unlink(file.path(psl_source_stream_dir(trust_url), psl_generation_name(2L)))
  expect_identical(psl_read_source_state(trust_url)$status, "corrupt")
})

test_that("a file that is no generation, or in place of a stream, is safe", {
  lists <- seed_trust_cache()
  dir <- psl_selection_stream_dir()
  file.create(file.path(dir, "00000000.rds"))
  expect_identical(psl_use("cache")$checksum, lists[[2L]])

  unlink(dir, recursive = TRUE)
  writeLines("not a folder", dir)
  expect_error(psl_use("cache"), "PSL cache is corrupt")
  expect_identical(psl_status("cache")$state, "unknown")
  expect_warning(removed <- psl_cache_prune(keep = 0L), "No list was deleted")
  expect_identical(nrow(removed), 0L)
  local_no_request()
  expect_error(psl_refresh(trust_url), class = "pslr_refresh_publication_error")
})

test_that("a selection stream with no readable record is repaired as well", {
  lists <- seed_trust_cache()
  damage_generations(psl_selection_stream_dir(), 1:2)

  expect_error(psl_use("cache"), "Run psl_refresh().", fixed = TRUE)
  expect_error(psl_diff("cache", "bundled"), "PSL cache is corrupt")
  # A bare psl_refresh() would select the official list instead.
  expect_error(psl_use("cache"), "another address")
  expect_match(psl_status("cache")$message, "another address")
  expect_other_sources_work()
  expect_identical(psl_status("cache")$state, "unknown")

  local_no_request()
  psl_refresh(trust_url)
  expect_identical(psl_use("cache")$checksum, lists[[2L]])
  expect_identical(nrow(psl_diff("cache", "cache")), 0L)
})

test_that("a cache in a newer format is named and never written to", {
  for (stream in c("selection", "source")) {
    for (version in list(2L, 3)) {
      seed_trust_cache()
      add_newer_generation(trust_streams()[[stream]], version)
      # The one folder a refresh creates before its first request.
      unlink(file.path(psl_cache_dir(), "locks"), recursive = TRUE)
      before <- folder_state(psl_cache_dir())
      snapshots <- folder_state(psl_snapshot_dir())
      local_no_request()

      for (force in c(FALSE, TRUE)) {
        cnd <- expect_error(
          psl_refresh(trust_url, force = force, activate = TRUE),
          class = "pslr_refresh_schema_error"
        )
        expect_match(conditionMessage(cnd), "A newer pslr wrote the cache")
        expect_match(conditionMessage(cnd), "Update pslr")
      }
      expect_identical(folder_state(psl_cache_dir()), before)
      expect_identical(psl_version()$source, "bundled")

      status <- psl_status("cache")
      expect_identical(status$state, "unknown")
      expect_match(status$message, "Update pslr")
      expect_identical(folder_state(psl_cache_dir()), before)
      expect_warning(
        removed <- psl_cache_prune(keep = 0L),
        "No list was deleted"
      )
      expect_identical(nrow(removed), 0L)
      expect_identical(folder_state(psl_snapshot_dir()), snapshots)
    }
  }
})

test_that("only a newer selection record keeps the cached list from loading", {
  lists <- seed_trust_cache()
  add_newer_generation(psl_source_stream_dir(trust_url))
  expect_identical(psl_use("cache")$checksum, lists[[2L]])
  activate_bundled()

  add_newer_generation(psl_selection_stream_dir())
  expect_error(psl_use("cache"), "Update pslr")
  expect_error(psl_diff("bundled", "cache"), "Update pslr")
  expect_false(any(psl_snapshots()$selected_cache))
  expect_other_sources_work()
})

test_that("a cache holding nothing but a newer format is left alone", {
  for (stream in c("selection", "source")) {
    local_pslr_clean()
    add_newer_generation(trust_streams()[[stream]])
    before <- folder_state(psl_cache_dir())
    local_no_request()
    expect_error(psl_refresh(trust_url), class = "pslr_refresh_schema_error")
    expect_identical(folder_state(psl_cache_dir()), before)
    expect_other_sources_work()
  }
})

test_that("a newer record is kept even behind a later one", {
  # Damage after it, or a record a pslr without this rule appended on top.
  seed_trust_cache()
  dir <- psl_selection_stream_dir()
  add_newer_generation(dir)
  file.copy(
    file.path(dir, psl_generation_name(2L)),
    file.path(dir, psl_generation_name(4L))
  )
  damage_generations(dir, 4L)
  expect_error(psl_use("cache"), "Update pslr")

  file.remove(file.path(dir, psl_generation_name(4L)))
  record <- readRDS(file.path(dir, psl_generation_name(2L)))
  record$generation <- 4L
  saveRDS(record, file.path(dir, psl_generation_name(4L)))
  expect_identical(psl_use("cache")$source, "cache")
  before <- folder_state(psl_cache_dir())
  local_no_request()
  expect_error(psl_refresh(trust_url), class = "pslr_refresh_schema_error")
  expect_identical(folder_state(psl_cache_dir()), before)
})

test_that("a newer pslr that writes during a refresh is not written over", {
  for (stream in c("selection", "source")) {
    seed_trust_cache()
    dir <- trust_streams()[[stream]]
    list <- write_test_list("during.example")
    withr::local_options(
      pslr.transport = function(request) {
        add_newer_generation(dir)
        file.copy(list, request$destfile, overwrite = TRUE)
        new_psl_transport_response(
          200L,
          body_path = request$destfile,
          bytes_downloaded = file.size(list)
        )
      }
    )
    kept <- lapply(trust_streams(), list.files)
    kept[[stream]] <- c(kept[[stream]], psl_generation_name(3L))
    snapshots <- folder_state(psl_snapshot_dir())

    expect_error(
      psl_refresh(trust_url, force = TRUE, activate = TRUE),
      class = "pslr_refresh_schema_error"
    )
    expect_identical(lapply(trust_streams(), list.files), kept)
    expect_identical(folder_state(psl_snapshot_dir()), snapshots)
    expect_identical(psl_version()$source, "bundled")
  }
})

test_that("only a whole number above the supported version is a newer format", {
  expect_true(psl_is_newer_schema(2L, 1L))
  expect_true(psl_is_newer_schema(2, 1L))
  for (other in list(1L, 1, 0L, -1L, 1.5, NA, NaN, Inf, "2", NULL, 2:3, TRUE)) {
    expect_false(psl_is_newer_schema(other, 1L))
  }
})

test_that("each reader of the source records keeps its own rule for damage", {
  # Two generations of one source name the same list, the selection names that
  # list but no source, and a second list is there for pruning to collect.
  stream <- function() psl_source_stream_dir(trust_url)
  damage <- list(
    none = \() NULL,
    newest = \() damage_generations(stream(), 2L),
    all = \() damage_generations(stream(), 1:2),
    newer = \() add_newer_generation(stream()),
    folder = \() {
      unlink(dirname(stream()), recursive = TRUE)
      writeLines("in the way", dirname(stream()))
    }
  )
  rows <- lapply(damage, function(break_it) {
    listed <- seed_trust_cache(1L)
    local_fake_transport(list(list(path = write_test_list("trust1.example"))))
    psl_refresh(trust_url, force = TRUE)
    spare <- write_test_list("spare.example")
    psl_with_publish_lock({
      psl_publish_snapshot(spare)
      psl_publish_selection(listed)
    })
    break_it()
    status <- psl_status("cache")
    row <- psl_snapshots()
    row <- row[row$checksum == listed, ]
    data.frame(
      status = status$state,
      from = !is.na(status$request_url),
      sources = row$source_count,
      current = row$current_for_any_source,
      pruned = nrow(suppressWarnings(psl_cache_prune(keep = 0L)))
    )
  })

  # Status ignores the source, the inventory counts it as not current, and
  # pruning deletes nothing.
  expect_identical(
    do.call(rbind, rows),
    data.frame(
      status = c("confirmed_current", rep("untracked", 4L)),
      from = c(TRUE, rep(FALSE, 4L)),
      sources = c(1L, 1L, 0L, 1L, 0L),
      current = c(TRUE, rep(FALSE, 4L)),
      pruned = c(1L, rep(0L, 4L)),
      row.names = names(damage)
    )
  )
})

test_that("a list that goes while it is read is never activated", {
  spoil <- list(
    descriptor = \(id) psl_unlink(psl_snapshot_descriptor_path(id)),
    bytes = \(id) {
      other <- write_test_list("other.example")
      file.copy(other, psl_snapshot_bytes_path(id), overwrite = TRUE)
    }
  )
  # Found intact, and changed by another process right after.
  check <- function(part, activate) {
    selected <- seed_trust_cache()[[2L]]
    before <- psl_version()
    integrity <- psl_snapshot_integrity
    local_mocked_bindings(psl_snapshot_integrity = function(...) {
      found <- integrity(...)
      spoil[[part]](selected)
      found
    })
    expect_error(activate(), info = part)
    expect_identical(psl_version(), before, info = part)
  }
  for (part in names(spoil)) {
    check(part, \() psl_use("cache"))
    check(part, \() psl_refresh(trust_url, activate = TRUE))
  }
})
