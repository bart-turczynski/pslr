# What a refresh deletes by itself (#47): old lists that nothing refers to, and
# nothing in doubt. Every test runs offline against a private cache folder.

keep_url <- "https://example.test/list.dat"
mirror_url <- "https://mirror.test/list.dat"

# Save a list as pslr does, first downloaded on day `day` of 2024. Its bytes are
# never parsed. Returns its checksum.
save_list <- function(day) {
  path <- tempfile("pslr-keep-", fileext = ".dat")
  writeLines(paste("// list of day", day), path)
  psl_with_publish_lock(
    psl_publish_snapshot(
      path,
      first_retrieved_at = as.POSIXct("2024-01-01", tz = "UTC") + day * 86400
    )
  )$checksum
}

save_lists <- function(days) vapply(days, save_list, character(1L))

save_source <- function(checksum, url = mirror_url) {
  psl_with_publish_lock(psl_publish_source_state(url, checksum = checksum))
}

save_selection <- function(checksum) {
  psl_with_publish_lock(psl_publish_selection(checksum))
}

# Which of these lists still have both files?
is_saved <- function(checksums) {
  file.exists(vapply(checksums, psl_snapshot_bytes_path, "")) &
    file.exists(vapply(checksums, psl_snapshot_descriptor_path, ""))
}

# Put bytes that are no record in place of the newest record of a stream.
damage_newest <- function(dir) {
  newest <- psl_generation_name(max(psl_generation_numbers(dir)))
  writeLines("not a record", file.path(dir, newest))
}

# Lines for `run_other_session()` that refresh `url`, which answers with `path`.
fake_refresh_lines <- function(path, url, keep) {
  c(
    "options(pslr.transport = function(request) {",
    sprintf("  file.copy(%s, request$destfile, TRUE)", deparse(path)),
    "  pslr:::new_psl_transport_response(",
    "    status = 200L, headers = pslr:::psl_empty_headers(),",
    "    effective_url = request$url, body_path = request$destfile,",
    "    bytes_downloaded = as.integer(file.size(request$destfile))",
    "  )",
    "})",
    sprintf("pslr::psl_refresh(%s, keep = %s)", deparse(url), keep)
  )
}

# Let the record of a list state one byte more than the list has.
change_size <- function(checksum) {
  record <- psl_read_snapshot_descriptor(checksum)
  record$size <- record$size + 1L
  saveRDS(record, psl_snapshot_descriptor_path(checksum))
}

test_that("a refresh keeps the 10 newest unreferenced lists (#47)", {
  local_pslr_clean()
  bodies <- vapply(
    sprintf("rule%d.example", 1:13),
    write_test_list,
    character(1L)
  )
  local_fake_transport(lapply(unname(bodies), \(path) list(path = path)))
  day <- 0
  withr::local_options(
    pslr.clock = \() as.POSIXct("2026-01-01", tz = "UTC") + day * 86400
  )
  lists <- character()
  for (day in 1:13) {
    lists[day] <- psl_refresh(keep_url, force = TRUE)$checksum
    # The newest one is selected, so it is not among the 10.
    expect_setequal(
      psl_snapshots_published(),
      lists[seq(max(1, day - 10), day)]
    )
  }
  expect_true(all(is_saved(lists[3:13])))
  expect_length(list.files(psl_snapshot_dir()), 22L)
})

test_that("`keep` sets how many older lists stay (#47)", {
  for (keep in c(0, 3, 12, Inf)) {
    local_pslr_clean()
    lists <- save_lists(1:12)
    local_fake_transport()
    result <- psl_refresh(keep_url, keep = keep)
    kept <- utils::tail(lists, min(keep, 12))
    expect_setequal(psl_snapshots_published(), c(kept, result$checksum))
  }
})

test_that("a wrong `keep` stops before any request (#47)", {
  local_pslr_clean()
  state <- local_fake_transport()
  for (keep in list(-1, 1.5, NA, "all", c(1, 2), NULL)) {
    expect_error(psl_refresh(keep_url, keep = keep), "non-negative whole")
  }
  expect_identical(request_count(state), 0L)
  expect_error(psl_refresh(keep_url, FALSE, FALSE, 3), "only `url`")
})

test_that("the list of a refresh and the replaced one stay (#47)", {
  local_pslr_clean()
  # Both were first downloaded before all others, as after upstream took a
  # change back.
  first <- write_test_list()
  second <- write_test_list("net")
  local_fake_transport(list(
    list(path = first),
    list(path = second),
    list(path = first)
  ))
  withr::with_options(
    list(pslr.clock = \() as.POSIXct("2020-01-01", tz = "UTC")),
    {
      a <- psl_refresh(keep_url)$checksum
      b <- psl_refresh(keep_url, force = TRUE, keep = 0)$checksum
    }
  )
  # Another session may be using the replaced list.
  expect_true(all(is_saved(c(a, b))))
  lists <- save_lists(1:12)

  again <- psl_refresh(keep_url, force = TRUE, keep = 0, activate = FALSE)
  expect_identical(again$checksum, a)
  expect_true(all(is_saved(c(a, b))))
  expect_false(any(is_saved(lists)))

  psl_refresh(keep_url, force = TRUE, keep = 0)
  expect_identical(psl_snapshots_published(), a)
})

test_that("a list in use or named by a source stays, however old (#47)", {
  local_pslr_clean()
  local_fake_transport(list(
    list(path = write_test_list()),
    list(path = write_test_list("net")),
    list(path = write_test_list("org"))
  ))
  withr::with_options(
    list(pslr.clock = \() as.POSIXct("2020-01-01", tz = "UTC")),
    {
      active <- psl_refresh(keep_url, activate = TRUE)$checksum
      psl_refresh(keep_url, force = TRUE)
    }
  )
  named <- save_list(1)
  save_source(named)
  lists <- save_lists(2:13)

  psl_refresh(keep_url, force = TRUE)
  expect_true(all(is_saved(c(active, named))))
  expect_identical(psl_version()$checksum, active)
  expect_identical(unname(is_saved(lists)), rep(c(FALSE, TRUE), c(2L, 10L)))
})

test_that("a selected list stays while another source is refreshed (#47)", {
  local_pslr_clean()
  selected <- save_list(1)
  save_selection(selected)
  lists <- save_lists(2:13)
  local_fake_transport()
  # The refresh selects its own list. The one selected until then stays once.
  psl_refresh(keep_url)
  expect_true(is_saved(selected))
  psl_refresh(keep_url)
  expect_false(is_saved(selected))
  expect_identical(unname(is_saved(lists)), rep(c(FALSE, TRUE), c(2L, 10L)))
})

test_that("a refresh checks the selection again before publication (#47)", {
  for (damaged in c(FALSE, TRUE)) {
    local_pslr_clean()
    lists <- save_lists(1:3)
    save_selection(lists[1L])
    local_fake_transport(list(list(path = write_test_list())))
    scripted <- getOption("pslr.transport")
    withr::local_options(pslr.transport = function(request) {
      save_selection(lists[2L])
      if (damaged) {
        damage_newest(psl_selection_stream_dir())
      }
      scripted(request)
    })

    result <- psl_refresh(keep_url, keep = 0)
    expect_identical(psl_cache_selection()$checksum, result$checksum)
    # Both selections stay. Damage that publication repaired spares all three.
    expect_identical(unname(is_saved(lists)), c(TRUE, TRUE, damaged))
  }
})

test_that("a refresh spares the list active before activation (#47)", {
  local_pslr_clean()
  local_fake_transport(list(
    list(path = write_test_list("net")),
    list(path = write_test_list("org"))
  ))
  active <- psl_refresh(keep_url, activate = TRUE)$checksum
  current <- psl_refresh(keep_url, force = TRUE)$checksum
  old <- save_list(1)
  psl_refresh(keep_url, activate = TRUE, keep = 0)
  expect_identical(psl_version()$checksum, current)
  expect_true(is_saved(active))
  expect_false(is_saved(old))
})

test_that("a refresh that finds nothing new cleans up as well (#47)", {
  for (what in c("skipped_recently", "not_modified", "downloaded_unchanged")) {
    local_pslr_clean()
    same <- write_test_list()
    local_fake_transport(list(
      list(path = same, headers = c(etag = "\"v1\"")),
      if (what == "not_modified") list(status = 304L) else list(path = same)
    ))
    current <- psl_refresh(keep_url)$checksum
    lists <- save_lists(1:12)
    result <- psl_refresh(keep_url, force = what != "skipped_recently")
    expect_identical(result$outcome, what)
    expect_setequal(psl_snapshots_published(), c(current, lists[3:12]))
    before <- folder_state(psl_snapshot_dir())
    psl_refresh(keep_url)
    expect_identical(folder_state(psl_snapshot_dir()), before)
  }
})

test_that("a failed refresh deletes nothing (#47)", {
  local_pslr_clean()
  lists <- save_lists(1:12)
  local_fake_transport(list(list(status = 500L)))
  expect_error(psl_refresh(keep_url, keep = 0), class = "pslr_refresh_error")
  expect_true(all(is_saved(lists)))
})

test_that("a damaged or newer record means that nothing goes (#47)", {
  damage <- list(
    selection = \(lists) damage_newest(psl_selection_stream_dir()),
    "all selections" = \(lists) {
      dir <- psl_selection_stream_dir()
      for (path in list.files(dir, full.names = TRUE)) {
        writeLines("not a record", path)
      }
    },
    "this source" = \(lists) damage_newest(psl_source_stream_dir(keep_url)),
    "another source" = \(lists) {
      damage_newest(psl_source_stream_dir(mirror_url))
    },
    "file for a source" = \(lists) {
      name <- psl_source_stream_name("https://a.test/list.dat")
      writeLines("not a folder", file.path(psl_sources_dir(), name))
    },
    "record of a list" = \(lists) {
      writeLines("not a record", psl_snapshot_descriptor_path(lists[5L]))
    },
    # The refresh writes this one again.
    "record of this list" = \(lists) {
      checksum <- psl_cache_selection()$checksum
      writeLines("not a record", psl_snapshot_descriptor_path(checksum))
    },
    "size of this list" = \(lists) {
      change_size(psl_cache_selection()$checksum)
    },
    "size of another list" = \(lists) change_size(lists[5L]),
    "newer record of a list" = \(lists) {
      path <- psl_snapshot_descriptor_path(lists[5L])
      saveRDS(list(schema_version = 2L), path)
    },
    "newer record of another source" = \(lists) {
      path <- file.path(
        psl_source_stream_dir(mirror_url),
        psl_generation_name(1L)
      )
      saveRDS(list(schema_version = 2L), path)
    }
  )
  for (what in names(damage)) {
    local_pslr_clean()
    local_fake_transport(list(list(path = write_test_list())))
    lists <- save_lists(1:12)
    psl_refresh(keep_url, keep = Inf)
    psl_refresh(keep_url, keep = Inf, force = TRUE)
    save_source(lists[1L])
    save_source(lists[2L])
    damage[[what]](lists)
    # The refresh repairs what it can, so only the names are compared.
    before <- list.files(psl_snapshot_dir())
    expect_no_warning(result <- psl_refresh(keep_url, force = TRUE, keep = 0))
    expect_s3_class(result, "psl_refresh_result")
    expect_identical(list.files(psl_snapshot_dir()), before, info = what)
  }
})

test_that("the refresh after a repaired record cleans up again (#47)", {
  local_pslr_clean()
  local_fake_transport()
  lists <- save_lists(1:12)
  psl_refresh(keep_url, keep = Inf)
  damage_newest(psl_selection_stream_dir())
  psl_refresh(keep_url)
  expect_true(all(is_saved(lists)))
  psl_refresh(keep_url)
  expect_identical(unname(is_saved(lists)), rep(c(FALSE, TRUE), c(2L, 10L)))
})

test_that("a record must name its own cache file before cleanup (#47)", {
  for (field in c("storage", "path")) {
    local_pslr_clean()
    local_fake_transport()
    lists <- save_lists(1:2)
    path <- psl_snapshot_descriptor_path(lists[1L])
    record <- readRDS(path)
    record[[field]] <- if (field == "path") "other.dat" else "bundled"
    saveRDS(record, path)
    expect_no_warning(result <- psl_refresh(keep_url, keep = 0))
    expect_s3_class(result, "psl_refresh_result")
    expect_true(all(is_saved(lists)), info = field)
  }
})

test_that("only a whole list that pslr saved goes (#47)", {
  local_pslr_clean()
  local_fake_transport()
  lists <- save_lists(1:16)
  bytes <- vapply(lists, psl_snapshot_bytes_path, "")
  # Half a list, the other half, other bytes, and a list of unknown age.
  unlink(psl_snapshot_descriptor_path(lists[1L]))
  unlink(bytes[2L])
  writeLines("the user's own notes", bytes[3L])
  unknown <- psl_read_snapshot_descriptor(lists[4L])
  unknown$first_retrieved_at <- NA_character_
  saveRDS(unknown, psl_snapshot_descriptor_path(lists[4L]))
  # Names pslr does not give, and one it does, for a file it did not write.
  hex <- strrep("a", 64L)
  foreign <- file.path(
    psl_snapshot_dir(),
    c("thesis.dat", paste0("sha256-", hex, c(".dat", ".dat.bak")))
  )
  file.create(foreign)
  folder <- file.path(
    psl_snapshot_dir(),
    paste0("sha256-", strrep("b", 64L), ".dat")
  )
  dir.create(folder)
  writeLines("inside", file.path(folder, "inside.txt"))
  old <- seed_old_cache(psl_cache_dir())
  before <- list.files(psl_cache_dir(), recursive = TRUE, full.names = TRUE)

  psl_refresh(keep_url)
  after <- list.files(psl_cache_dir(), recursive = TRUE, full.names = TRUE)
  # None of the four counts as one of the 10.
  gone <- c(bytes[5:6], vapply(lists[5:6], psl_snapshot_descriptor_path, ""))
  expect_setequal(basename(setdiff(before, after)), basename(gone))
  expect_true(all(file.exists(c(foreign, folder, old))))
})

test_that("a link in the cache folder means that nothing goes (#47)", {
  skip_on_os("windows")
  link <- list(
    # Another list is stored in one of the old ones.
    "list in a list" = \(lists, outside) {
      path <- psl_snapshot_bytes_path(lists[12L])
      unlink(path)
      file.symlink(psl_snapshot_bytes_path(lists[1L]), path)
    },
    "list elsewhere" = \(lists, outside) {
      path <- psl_snapshot_bytes_path(lists[1L])
      file.rename(path, file.path(outside, "mine.dat"))
      file.symlink(file.path(outside, "mine.dat"), path)
    },
    "name for a list" = \(lists, outside) {
      path <- file.path(psl_cache_dir(), "latest.dat")
      file.symlink(psl_snapshot_bytes_path(lists[1L]), path)
    },
    "name among the selections" = \(lists, outside) {
      path <- file.path(psl_selection_stream_dir(), "my-list.dat")
      file.symlink(psl_snapshot_bytes_path(lists[1L]), path)
    },
    "name in a folder of the user" = \(lists, outside) {
      dir <- file.path(psl_cache_dir(), "mine", "old")
      dir.create(dir, recursive = TRUE)
      path <- file.path(dir, "list.dat")
      file.symlink(psl_snapshot_bytes_path(lists[1L]), path)
    },
    "folder of the lists" = \(lists, outside) {
      # `file.rename()` cannot always move a folder to another disk.
      dir <- psl_snapshot_dir()
      moved <- file.path(outside, "moved")
      dir.create(moved)
      file.copy(list.files(dir, full.names = TRUE), moved)
      unlink(dir, recursive = TRUE)
      file.symlink(moved, dir)
    }
  )
  for (what in names(link)) {
    local_pslr_clean()
    outside <- withr::local_tempdir()
    local_fake_transport()
    lists <- save_lists(1:12)
    psl_refresh(keep_url, keep = Inf)
    link[[what]](lists, outside)
    psl_refresh(keep_url, force = TRUE, keep = 0)
    expect_true(all(is_saved(lists)), info = what)
  }
})

test_that("an unreadable folder can hide a link to a list (#47)", {
  skip_on_os("windows")
  local_pslr_clean()
  local_fake_transport()
  lists <- save_lists(1:2)
  dir <- file.path(psl_cache_dir(), "mine")
  dir.create(dir)
  link <- file.path(dir, "list.dat")
  expect_true(file.symlink(psl_snapshot_bytes_path(lists[1L]), link))
  withr::defer(Sys.chmod(dir, "0700"))
  Sys.chmod(dir, "0111")
  skip_if(file.access(dir, 4L) == 0L, "can still list the folder")
  expect_no_warning(result <- psl_refresh(keep_url, keep = 0))
  expect_s3_class(result, "psl_refresh_result")
  expect_true(all(is_saved(lists)))
})

test_that("a damaged record that a newer one replaced does not count (#47)", {
  for (empty in c(TRUE, FALSE)) {
    local_pslr_clean()
    local_fake_transport()
    lists <- save_lists(1:2)
    save_source(lists[1L])
    save_source(lists[2L])
    dir <- psl_source_stream_dir(mirror_url)
    old <- file.path(dir, psl_generation_name(1L))
    if (empty) {
      file.create(old)
    } else {
      writeLines("not a record", old)
    }
    psl_refresh(keep_url, keep = 0)
    expect_identical(unname(is_saved(lists)), c(FALSE, TRUE))
  }
})

test_that("a refresh does not wait for a pipe in place of a file (#47)", {
  skip_on_os("windows")
  skip_if(!nzchar(Sys.which("mkfifo")), "no mkfifo")
  for (what in c("record", "upper case", "bytes", "zero size")) {
    local_pslr_clean()
    lists <- save_lists(1:2)
    record <- psl_snapshot_descriptor_path(lists[1L])
    bytes <- psl_snapshot_bytes_path(lists[1L])
    if (what == "zero size") {
      descriptor <- readRDS(record)
      descriptor$size <- 0L
      saveRDS(descriptor, record)
    }
    path <- if (what %in% c("record", "upper case")) record else bytes
    unlink(path)
    if (what == "upper case") {
      path <- sub("[.]rds$", ".RDS", path)
    }
    stopifnot(system2("mkfifo", shQuote(path)) == 0L)
    # On a case-sensitive disk the upper-case name is a different file.
    if (!file.exists(record)) {
      next
    }
    # In another session, which can be stopped.
    run_other_session(fake_refresh_lines(write_test_list(), keep_url, 0))
    expect_true(all(is_saved(lists)), info = what)
  }
})

test_that("a clean-up that fails leaves the refresh a success (#47)", {
  failures <- list(
    refused = \(path) NULL,
    error = \(path) stop("no"),
    warning = \(path) warning("no")
  )
  for (what in names(failures)) {
    local_pslr_clean()
    withr::local_options(warn = 2, pslr.prune_unlink = failures[[what]])
    local_fake_transport()
    lists <- save_lists(1:12)
    result <- psl_refresh(keep_url, activate = TRUE)
    expect_true(result$activated)
    expect_identical(psl_version()$checksum, result$checksum)
    expect_true(all(is_saved(lists)))
    state <- psl_read_source_state(keep_url)$record
    expect_identical(state$last_result, "updated")
    expect_length(psl_locks_held(), 0L)
    expect_length(list.files(psl_lock_dir()), 0L)
  }
})

test_that("a clean-up gives way to a session that is publishing (#47)", {
  local_pslr_clean()
  local_fake_transport()
  lists <- save_lists(1:12)
  clean <- psl_prune_after_refresh
  # The other session takes the lock right after the refresh was saved.
  local_mocked_bindings(psl_prune_after_refresh = function(...) {
    run_other_session("invisible(pslr:::psl_lock_acquire('publish'))")
    withr::local_options(pslr.lock_sleep = \(...) waited$count <- 1L)
    clean(...)
  })
  waited <- new.env()
  result <- psl_refresh(keep_url, keep = 0)
  expect_identical(psl_cache_selection()$checksum, result$checksum)
  expect_true(all(is_saved(lists)))
  expect_length(psl_lock_tokens(psl_lock_path("publish")), 1L)
  expect_null(waited$count)
})

test_that("a clean-up that loses its lock deletes nothing more (#47)", {
  local_pslr_clean()
  local_fake_transport()
  lists <- save_lists(1:12)
  withr::local_options(pslr.prune_unlink = \(path) {
    psl_unlink(path)
    unlink(psl_lock_path("publish"), recursive = TRUE)
  })
  psl_refresh(keep_url, keep = 0)
  gone <- !file.exists(vapply(lists, psl_snapshot_bytes_path, "")) |
    !file.exists(vapply(lists, psl_snapshot_descriptor_path, ""))
  expect_identical(sum(gone), 1L)
})

test_that("two sessions that refresh keep each other's lists (#47)", {
  local_pslr_clean()
  mine <- write_test_list("net")
  theirs <- write_test_list("org")
  lists <- save_lists(1:12)
  save_source(lists[1L], keep_url)
  save_source(lists[2L], mirror_url)
  save_selection(lists[2L])
  local_fake_transport(list(list(path = mine)))
  scripted <- getOption("pslr.transport")
  # The other session refreshes another source, and cleans up, while this one
  # waits for its answer.
  withr::local_options(pslr.transport = function(request) {
    run_other_session(fake_refresh_lines(theirs, mirror_url, keep = 3))
    selected <- psl_cache_selection()$checksum
    expect_identical(selected, psl_source_checksum(theirs))
    expect_identical(
      unname(is_saved(lists)),
      rep(c(TRUE, FALSE, TRUE), c(2L, 7L, 3L))
    )
    scripted(request)
  })
  result <- psl_refresh(keep_url, force = TRUE, keep = 0)
  expect_identical(result$checksum, psl_source_checksum(mine))
  # Both lists named at the start stay, including the one replaced during
  # the download.
  expect_setequal(
    psl_snapshots_published(),
    c(lists[1:2], result$checksum, psl_source_checksum(theirs))
  )
})
