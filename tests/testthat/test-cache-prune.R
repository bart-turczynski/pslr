# `psl_cache_prune()` is the one explicit destructive storage operation
# (PSLR-kdjvxtpk). Every test here is offline and runs against a private cache
# directory: nothing makes a request, and nothing writes outside its temporary
# directory.

# Publish snapshot bytes with a chosen first-retrieval time and return their
# checksum identity. The bytes only have to be a valid PSL when a test
# activates them, so they default to opaque filler.
publish_prune_bytes <- function(text = NULL, retrieved = "2024-01-01") {
  path <- tempfile("pslr-prune-", fileext = ".dat")
  if (is.null(text)) {
    text <- paste0("// prune fixture ", basename(path), "\n")
  }
  con <- file(path, open = "wb")
  writeBin(charToRaw(text), con)
  close(con)
  psl_with_publish_lock(
    psl_publish_snapshot(
      path,
      first_retrieved_at = as.POSIXct(retrieved, tz = "UTC")
    )
  )$checksum
}

# Publish a real Public Suffix List so the snapshot can also be activated.
publish_prune_list <- function(extra = character(), retrieved = "2024-01-01") {
  publish_prune_bytes(
    paste(readLines(write_test_list(extra)), collapse = "\n"),
    retrieved = retrieved
  )
}

publish_prune_source <- function(checksum, url = psl_official_url) {
  psl_with_publish_lock(
    psl_publish_source_state(url, checksum = checksum)
  )
}

publish_prune_selection <- function(checksum, url = psl_official_url) {
  psl_with_publish_lock(psl_publish_selection(checksum, request_url = url))
}

snapshot_pair_exists <- function(checksum) {
  c(
    bytes = file.exists(psl_snapshot_bytes_path(checksum)),
    descriptor = file.exists(psl_snapshot_descriptor_path(checksum))
  )
}

# Replace the newest generation of a stream with bytes that are not an RDS
# object, which is what a `recovered` read looks like on disk.
corrupt_newest_generation <- function(dir) {
  generations <- psl_generation_numbers(dir)
  target <- if (length(generations)) max(generations) else 1L
  writeLines("not an rds file", file.path(dir, psl_generation_name(target)))
  invisible(dir)
}

# Every file under `dir` with its size and modification time.
tree_fingerprint <- function(dir) {
  files <- sort(
    list.files(dir, recursive = TRUE, all.files = TRUE, no.. = TRUE),
    method = "radix"
  )
  info <- file.info(file.path(dir, files))
  list(files = files, size = info$size, mtime = info$mtime)
}

test_that("the selected cache snapshot survives even with keep = 0", {
  local_pslr_clean()
  selected <- publish_prune_bytes()
  stale <- publish_prune_bytes()
  publish_prune_selection(selected)

  removed <- psl_cache_prune(keep = 0L)

  expect_identical(removed$checksum, stale)
  expect_true(all(snapshot_pair_exists(selected)))
  expect_false(any(snapshot_pair_exists(stale)))
})

test_that("every source stream protects the snapshot it references", {
  local_pslr_clean()
  official <- publish_prune_bytes()
  custom <- publish_prune_bytes()
  stale <- publish_prune_bytes()
  publish_prune_source(official)
  publish_prune_source(custom, url = "https://example.org/custom.dat")

  removed <- psl_cache_prune(keep = 0L)

  # Both sources are references, even though neither is the selection.
  expect_identical(removed$checksum, stale)
  expect_true(all(snapshot_pair_exists(official)))
  expect_true(all(snapshot_pair_exists(custom)))
})

test_that("the snapshot active in this process survives", {
  local_pslr_clean()
  active <- publish_prune_list()
  other <- publish_prune_list(extra = "example.test")
  publish_prune_selection(active)
  psl_use("cache")
  # Move both the selection and the only source off the active snapshot, so
  # nothing but this session's engine still refers to it.
  publish_prune_selection(other)
  publish_prune_source(other)

  removed <- psl_cache_prune(keep = 0L)

  expect_identical(nrow(removed), 0L)
  expect_true(all(snapshot_pair_exists(active)))
  expect_identical(public_suffix("www.example.co.uk"), "co.uk")
})

test_that("keep retains that many otherwise-unreferenced snapshots", {
  local_pslr_clean()
  selected <- publish_prune_bytes(retrieved = "2024-01-01")
  oldest <- publish_prune_bytes(retrieved = "2024-02-01")
  middle <- publish_prune_bytes(retrieved = "2024-03-01")
  newest <- publish_prune_bytes(retrieved = "2024-04-01")
  publish_prune_selection(selected)

  removed <- psl_cache_prune(keep = 2L)

  expect_identical(removed$checksum, oldest)
  expect_true(all(snapshot_pair_exists(middle)))
  expect_true(all(snapshot_pair_exists(newest)))
})

test_that("retention follows first retrieval, not file modification time", {
  local_pslr_clean()
  selected <- publish_prune_bytes()
  publish_prune_selection(selected)
  older <- publish_prune_bytes(retrieved = "2024-01-01")
  newer <- publish_prune_bytes(retrieved = "2024-06-01")
  # Make mtime contradict retrieval order: the snapshot retrieved FIRST is the
  # one whose files were touched most recently. Ordering by mtime would keep
  # `older` and delete `newer`.
  touch <- function(checksum, when) {
    Sys.setFileTime(psl_snapshot_bytes_path(checksum), when)
    Sys.setFileTime(psl_snapshot_descriptor_path(checksum), when)
  }
  touch(newer, as.POSIXct("2020-01-01", tz = "UTC"))
  touch(older, as.POSIXct("2030-01-01", tz = "UTC"))

  removed <- psl_cache_prune(keep = 1L)

  expect_identical(removed$checksum, older)
  expect_true(all(snapshot_pair_exists(newer)))
})

test_that("a snapshot is removed strictly as a .dat/.rds pair", {
  local_pslr_clean()
  selected <- publish_prune_bytes()
  stale <- publish_prune_bytes()
  publish_prune_selection(selected)

  removed <- psl_cache_prune(keep = 0L)

  expect_identical(removed$bytes_path, psl_snapshot_bytes_path(stale))
  expect_identical(
    removed$descriptor_path,
    psl_snapshot_descriptor_path(stale)
  )
  expect_identical(unname(snapshot_pair_exists(stale)), c(FALSE, FALSE))
  expect_identical(unname(snapshot_pair_exists(selected)), c(TRUE, TRUE))
})

test_that("keep = 0 removes nothing when every snapshot is referenced", {
  local_pslr_clean()
  selected <- publish_prune_bytes()
  referenced <- publish_prune_bytes()
  publish_prune_selection(selected)
  publish_prune_source(referenced, url = "https://example.org/custom.dat")

  removed <- psl_cache_prune(keep = 0L)

  expect_identical(nrow(removed), 0L)
  expect_true(all(snapshot_pair_exists(selected)))
  expect_true(all(snapshot_pair_exists(referenced)))
})

test_that("an empty or absent store is a safe no-op", {
  local_pslr_clean()
  expect_identical(nrow(psl_cache_prune()), 0L)

  withr::local_options(
    pslr.cache_dir = file.path(tempdir(), "pslr-absent-cache-dir")
  )
  expect_identical(nrow(psl_cache_prune()), 0L)
})

test_that("the result has the documented columns and is returned invisibly", {
  local_pslr_clean()
  selected <- publish_prune_bytes()
  stale <- publish_prune_bytes()
  publish_prune_selection(selected)
  size <- sum(file.size(c(
    psl_snapshot_bytes_path(stale),
    psl_snapshot_descriptor_path(stale)
  )))

  expect_invisible(removed <- psl_cache_prune(keep = 0L))

  expect_s3_class(removed, "data.frame")
  expect_named(
    removed,
    c("checksum", "bytes_path", "descriptor_path", "bytes_reclaimed")
  )
  expect_identical(nrow(removed), 1L)
  expect_type(removed$bytes_reclaimed, "double")
  expect_identical(removed$bytes_reclaimed, as.numeric(size))
})

test_that("keep = Inf and other huge counts keep every snapshot", {
  for (keep in c(Inf, 3e9)) {
    local_pslr_clean()
    selected <- publish_prune_bytes()
    stale <- publish_prune_bytes()
    publish_prune_selection(selected)
    old <- seed_old_cache(psl_cache_dir())

    expect_no_warning(removed <- psl_cache_prune(keep = keep))
    # What an older pslr left is not history, so `keep` says nothing about it.
    expect_identical(removed$checksum, c(NA_character_, NA_character_))
    expect_false(any(file.exists(old)))
    expect_true(all(snapshot_pair_exists(selected)))
    expect_true(all(snapshot_pair_exists(stale)))
  }
})

test_that("keep must be a single non-negative whole number", {
  local_pslr_clean()
  expect_error(psl_cache_prune(keep = -1L), "non-negative whole number")
  expect_error(psl_cache_prune(keep = -Inf), "non-negative whole number")
  expect_error(psl_cache_prune(keep = 1.5), "non-negative whole number")
  expect_error(psl_cache_prune(keep = NA_integer_), "non-negative whole number")
  expect_error(psl_cache_prune(keep = c(1L, 2L)), "non-negative whole number")
  expect_error(psl_cache_prune(keep = "1"), "non-negative whole number")
})

test_that("a damaged source stream protects every snapshot", {
  local_pslr_clean()
  selected <- publish_prune_bytes()
  referenced <- publish_prune_bytes()
  unreferenced <- publish_prune_bytes()
  publish_prune_selection(selected)
  publish_prune_source(referenced, url = "https://example.org/custom.dat")
  publish_prune_source(referenced, url = "https://example.org/custom.dat")
  corrupt_newest_generation(
    psl_source_stream_dir("https://example.org/custom.dat")
  )
  expect_identical(
    psl_read_source_state("https://example.org/custom.dat")$status,
    "recovered"
  )

  expect_warning(removed <- psl_cache_prune(keep = 0L), "is damaged")

  # The unreadable generation could name anything, so nothing is collectable.
  expect_identical(nrow(removed), 0L)
  expect_true(all(snapshot_pair_exists(unreferenced)))
})

test_that("a damaged selection stream protects every snapshot", {
  local_pslr_clean()
  selected <- publish_prune_bytes()
  unreferenced <- publish_prune_bytes()
  publish_prune_selection(selected)
  corrupt_newest_generation(psl_selection_stream_dir())
  expect_identical(psl_read_selection()$status, "corrupt")

  expect_warning(removed <- psl_cache_prune(keep = 0L), "is damaged")

  expect_identical(nrow(removed), 0L)
  expect_true(all(snapshot_pair_exists(unreferenced)))
})

test_that("a partial deletion is a classed error naming what was removed", {
  local_pslr_clean()
  selected <- publish_prune_bytes()
  publish_prune_selection(selected)
  doomed <- publish_prune_bytes(retrieved = "2024-01-01")
  stubborn <- publish_prune_bytes(retrieved = "2024-02-01")
  protected <- psl_snapshot_bytes_path(stubborn)
  withr::local_options(
    pslr.prune_unlink = function(path) {
      if (identical(path, protected)) invisible(NULL) else unlink(path)
    }
  )

  condition <- tryCatch(psl_cache_prune(keep = 0L), error = identity)

  expect_s3_class(condition, "pslr_prune_partial_error")
  expect_s3_class(condition, "pslr_refresh_error")
  expect_identical(condition$failed, stubborn)
  # The sweep does not abort early, so the snapshot it could remove is gone
  # and is reported on the condition's result frame.
  expect_true(doomed %in% condition$result$checksum)
  expect_false(any(snapshot_pair_exists(doomed)))
  expect_true(file.exists(protected))
})

test_that("pruning never touches the reminder preference", {
  local_pslr_clean()
  psl_store_append(
    psl_reminder_stream_dir(),
    \(g) list(generation = g, enabled = TRUE)
  )
  before <- tree_fingerprint(psl_config_dir())
  selected <- publish_prune_bytes()
  publish_prune_selection(selected)
  publish_prune_bytes()

  psl_cache_prune(keep = 0L)

  expect_identical(tree_fingerprint(psl_config_dir()), before)
})

test_that("a prune deletes only what an older pslr named, and links stay", {
  dir <- local_pslr_clean()
  selected <- publish_prune_bytes()
  publish_prune_selection(selected)
  old <- seed_old_cache(dir)
  md5 <- file.path(dir, paste0("psl-", strrep("0a", 16L), ".dat"))
  writeLines("md5 era", md5)

  hex <- strrep("a", 64L)
  outside <- withr::local_tempdir()
  target <- file.path(outside, "target.dat")
  writeLines("not in the cache", target)
  near <- c(
    "current.rds.bak",
    "Xcurrent.rds",
    "current-rds",
    ".current.rds",
    "psl-.dat",
    "psl-abc.dat",
    paste0("psl-", strrep("a", 63L), ".dat"),
    paste0("psl-", strrep("a", 65L), ".dat"),
    paste0("psl-", strrep("A", 64L), ".dat"),
    paste0("psl-", strrep("g", 64L), ".dat"),
    paste0("psl-", hex, ".dat.bak"),
    paste0("psl-", hex, "-dat"),
    paste0("my-psl-", hex, ".dat"),
    paste0("psl-", hex, ".rds"),
    "my_list.dat"
  )
  for (name in near) {
    writeLines("the user's own file", file.path(dir, name))
  }
  # The exact names, but one folder down.
  for (sub in c("sub", "snapshots", "sources")) {
    dir.create(file.path(dir, sub), showWarnings = FALSE)
    writeLines("a", file.path(dir, sub, "current.rds"))
    writeLines("b", file.path(dir, sub, paste0("psl-", hex, ".dat")))
  }
  # A folder with an exact name.
  folder <- file.path(dir, paste0("psl-", strrep("b", 64L), ".dat"))
  dir.create(folder)
  writeLines("inside", file.path(folder, "inside.txt"))
  kept <- setdiff(
    list.files(dir, all.files = TRUE, recursive = TRUE),
    basename(c(old, md5))
  )

  removed <- psl_cache_prune(keep = 0L)

  expect_setequal(removed$bytes_path, c(old, md5))
  expect_setequal(
    list.files(dir, all.files = TRUE, recursive = TRUE),
    kept
  )
  expect_true(dir.exists(folder))
  expect_identical(readLines(target), "not in the cache")
})

test_that("a prune follows no symbolic link an old name points through", {
  skip_on_os("windows")
  dir <- local_pslr_clean()
  selected <- publish_prune_bytes()
  publish_prune_selection(selected)
  outside <- withr::local_tempdir()
  target <- file.path(outside, "target.dat")
  writeLines("not in the cache", target)
  links <- file.path(
    dir,
    c("current.rds", paste0("psl-", strrep("a", 64L), ".dat"))
  )
  file.symlink(target, links[[1L]])
  file.symlink(outside, links[[2L]])

  expect_identical(nrow(psl_cache_prune(keep = 0L)), 0L)

  expect_identical(Sys.readlink(links), c(target, outside))
  expect_identical(readLines(target), "not in the cache")
})

test_that("a prune in a folder named like a wildcard stays in that folder", {
  skip_on_os("windows")
  outer <- local_pslr_clean()
  dir <- file.path(outer, "a[1]")
  sibling <- file.path(outer, "a1")
  dir.create(dir)
  dir.create(sibling)
  withr::local_options(pslr.cache_dir = dir)
  selected <- publish_prune_bytes()
  publish_prune_selection(selected)
  old <- seed_old_cache(dir)
  other <- seed_old_cache(sibling)

  expect_setequal(psl_cache_prune()$bytes_path, old)

  expect_false(any(file.exists(old)))
  expect_true(all(file.exists(other)))
})

test_that("an old cache survives a prune while the current one is damaged", {
  damage <- list(
    "no selection" = \(checksum) {
      unlink(psl_selection_stream_dir(), recursive = TRUE)
    },
    "damaged selection" = \(checksum) {
      corrupt_newest_generation(psl_selection_stream_dir())
    },
    "damaged source record" = \(checksum) {
      corrupt_newest_generation(psl_source_stream_dir(psl_official_url))
    },
    "missing list" = \(checksum) unlink(psl_snapshot_bytes_path(checksum)),
    "changed list" = \(checksum) {
      writeLines("changed", psl_snapshot_bytes_path(checksum))
    },
    "damaged descriptor" = \(checksum) {
      writeLines("changed", psl_snapshot_descriptor_path(checksum))
    }
  )
  for (what in names(damage)) {
    dir <- local_pslr_clean()
    old <- seed_old_cache(dir)
    checksum <- publish_prune_list()
    publish_prune_source(checksum)
    publish_prune_selection(checksum)
    damage[[what]](checksum)
    before <- tree_fingerprint(dir)

    # Reading a source record is no part of activation, so that cache works.
    if (!identical(what, "damaged source record")) {
      expect_error(psl_use("cache"), info = what)
    }
    removed <- suppressWarnings(psl_cache_prune(keep = 0L))
    expect_identical(nrow(removed), 0L, info = what)

    expect_true(all(file.exists(old)), info = what)
    expect_identical(tree_fingerprint(dir), before, info = what)
  }
})

test_that("a leftover that cannot be removed is a partial prune", {
  dir <- local_pslr_clean()
  selected <- publish_prune_bytes()
  publish_prune_selection(selected)
  old <- seed_old_cache(dir)
  withr::local_options(
    pslr.prune_unlink = \(path) {
      if (!identical(path, old[["dat"]])) unlink(path)
    }
  )

  failure <- expect_error(
    psl_cache_prune(),
    class = "pslr_prune_partial_error"
  )

  expect_identical(failure$failed, old[["dat"]])
  expect_identical(failure$result$bytes_path, old[["marker"]])
  expect_true(file.exists(old[["dat"]]))
})

test_that("refresh still works after a prune", {
  local_pslr_clean()
  state <- local_fake_transport()
  psl_refresh(force = TRUE, activate = TRUE)
  stale <- publish_prune_bytes()

  psl_cache_prune(keep = 0L)

  expect_false(any(snapshot_pair_exists(stale)))
  result <- psl_refresh(force = TRUE, activate = TRUE)
  expect_identical(result$outcome, "downloaded_unchanged")
  expect_identical(psl_use("cache")$source, "cache")
  expect_gt(request_count(state), 1L)
})

test_that("nothing is pruned while anything is in a newer format", {
  newer <- list(
    descriptor = \(stale) {
      saveRDS(list(schema_version = 2L), psl_snapshot_descriptor_path(stale))
    },
    "buried selection" = \(stale) {
      path <- file.path(psl_selection_stream_dir(), psl_generation_name(1L))
      saveRDS(list(schema_version = 2L), path)
    }
  )
  for (what in names(newer)) {
    local_pslr_clean()
    stale <- publish_prune_bytes()
    selected <- publish_prune_bytes()
    publish_prune_selection(stale)
    publish_prune_selection(selected)
    seed_old_cache(psl_cache_dir())
    newer[[what]](stale)
    psl_with_publish_lock(NULL)
    before <- folder_state(psl_cache_dir())
    expect_warning(removed <- psl_cache_prune(keep = 0L), "newer pslr")
    expect_identical(nrow(removed), 0L, info = what)
    after <- folder_state(psl_cache_dir())
    expect_identical(after[c("path", "md5")], before[c("path", "md5")])
  }
})

test_that("a source folder that cannot be listed protects every snapshot", {
  skip_on_os("windows")
  local_pslr_clean()
  stale <- publish_prune_bytes()
  selected <- publish_prune_bytes()
  publish_prune_selection(selected)
  # A file where the folder of all sources belongs, which root cannot list
  # either.
  writeLines("not a folder", file.path(psl_cache_dir(), "sources"))
  expect_warning(removed <- psl_cache_prune(keep = 0L), "is damaged")
  expect_identical(nrow(removed), 0L)
  expect_true(all(snapshot_pair_exists(stale)))
})

test_that("a leftover that the active list was read from survives", {
  local_pslr_clean()
  selected <- publish_prune_bytes()
  publish_prune_selection(selected)
  old <- seed_old_cache(psl_cache_dir())
  write_test_list("active.example", path = old[["dat"]])
  psl_use("path", path = old[["dat"]])

  removed <- psl_cache_prune(keep = Inf)
  expect_identical(removed$bytes_path, old[["marker"]])
  expect_true(file.exists(psl_version()$path))
})

test_that("a file in place of a source's folder is damage", {
  local_pslr_clean()
  selected <- publish_prune_bytes()
  publish_prune_selection(selected)
  stale <- publish_prune_bytes()
  sources <- psl_sources_dir()
  dir.create(sources, showWarnings = FALSE)
  # Any other file there is no stream.
  writeLines("a note", file.path(sources, "README"))
  damaged <- file.path(
    sources,
    psl_source_stream_name("https://a.example/l.dat")
  )
  writeLines("not a folder", damaged)
  expect_warning(removed <- psl_cache_prune(keep = 0L), "is damaged")
  expect_identical(nrow(removed), 0L)
  unlink(damaged)
  expect_identical(psl_cache_prune(keep = 0L)$checksum, stale)
})

test_that("a leftover that stores the selected list survives", {
  skip_on_os("windows")
  local_pslr_clean()
  selected <- publish_prune_bytes()
  publish_prune_selection(selected)
  old <- seed_old_cache(psl_cache_dir())
  stored <- psl_snapshot_bytes_path(selected)
  file.copy(stored, old[["dat"]], overwrite = TRUE)
  unlink(stored)
  file.symlink(old[["dat"]], stored)

  removed <- psl_cache_prune(keep = 0L)
  expect_identical(removed$bytes_path, old[["marker"]])
  expect_true(psl_snapshot_verified(selected))
})

test_that("a prune that deletes no list says why (#37)", {
  local_pslr_clean()
  url <- "https://mirror.example/list.dat"
  lists <- replicate(4L, publish_prune_bytes())
  publish_prune_selection(lists[1L])
  source <- psl_source_stream_dir(url)
  publish_prune_source(lists[3L], url)
  publish_prune_source(lists[4L], url)
  corrupt_newest_generation(source)
  # An older record still names the address.
  expect_warning(removed <- psl_cache_prune(0), url, fixed = TRUE)
  expect_identical(nrow(removed), 0L)
  for (file in list.files(source, full.names = TRUE)) {
    writeLines("not an rds file", file)
  }
  expect_warning(psl_cache_prune(0), psl_sources_dir(), fixed = TRUE)
  # The way out that the warning names.
  unlink(source, recursive = TRUE)
  expect_no_warning(removed <- psl_cache_prune(0))
  expect_identical(nrow(removed), 3L)
  corrupt_newest_generation(psl_selection_stream_dir())
  expect_warning(psl_cache_prune(0), "selected list is damaged")
})

test_that("files of a killed refresh go once they are old (#37)", {
  sweeps <- list(
    prune = \() psl_cache_prune(),
    refresh = \() psl_refresh("https://example.test/list.dat", force = TRUE)
  )
  for (sweep in sweeps) {
    local_pslr_clean()
    local_fake_transport(list(list(path = write_test_list())))
    psl_refresh("https://example.test/list.dat")
    dirs <- c(
      psl_cache_dir(),
      psl_snapshot_dir(),
      psl_selection_stream_dir(),
      list.dirs(psl_sources_dir(), recursive = FALSE)
    )
    old <- file.path(dirs, c("pslr-body-1a2b.part", rep("tmp-1a2b.part", 3L)))
    new <- file.path(dirs, c("pslr-body-3c4d.part", rep("tmp-3c4d.part", 3L)))
    # Names pslr does not give, or not there, and a folder.
    dir.create(file.path(psl_sources_dir(), "mine"))
    foreign <- c(
      file.path(psl_cache_dir(), c("thesis.part", "tmp-1a2b.part")),
      file.path(psl_snapshot_dir(), c("tmp-1a2b.part.txt", "pslr-body-1.part")),
      file.path(psl_sources_dir(), "mine", "tmp-1a2b.part")
    )
    folder <- file.path(psl_snapshot_dir(), "tmp-5e6f.part")
    dir.create(folder)
    file.create(old, new, foreign)
    Sys.setFileTime(c(old, foreign, folder), Sys.time() - 3600)
    expect_length(old, 4L)
    sweep()
    expect_false(any(file.exists(old)))
    expect_true(all(file.exists(c(new, foreign, folder))))
  }
})

test_that("a list whose bytes are gone does not count as history (#37)", {
  local_pslr_clean()
  selected <- publish_prune_bytes()
  publish_prune_selection(selected)
  whole <- publish_prune_bytes(retrieved = "2024-01-01")
  half <- publish_prune_bytes(retrieved = "2024-06-01")
  unlink(psl_snapshot_bytes_path(half))
  removed <- psl_cache_prune(keep = 1)
  expect_identical(removed$checksum, half)
  expect_true(all(snapshot_pair_exists(whole)))
})

test_that("a prune in the middle of a refresh does not make it fail (#37)", {
  local_pslr_clean()
  url <- "https://example.test/list.dat"
  first <- write_test_list()
  local_fake_transport(list(
    list(path = first),
    list(path = write_test_list("net")),
    list(path = first)
  ))
  checksum <- psl_refresh(url)$checksum
  psl_refresh(url, force = TRUE)
  expect_true(all(snapshot_pair_exists(checksum)))
  # Upstream goes back to the first list. Another session prunes that one after
  # the download was accepted and before it is saved.
  commit <- psl_commit_plan
  local_mocked_bindings(psl_commit_plan = function(...) {
    psl_cache_prune(keep = 0)
    expect_false(any(snapshot_pair_exists(checksum)))
    commit(...)
  })
  again <- psl_refresh(url, force = TRUE)
  expect_identical(again$checksum, checksum)
  expect_true(all(snapshot_pair_exists(checksum)))
})
