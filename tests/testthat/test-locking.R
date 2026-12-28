# A clock that advances by `step` seconds on every read, so a bounded wait can
# be driven to its deadline without any wall-clock time passing.
local_fake_clock <- function(step = 1, .env = parent.frame()) {
  state <- new.env(parent = emptyenv())
  state$now <- as.POSIXct("2026-01-01 00:00:00", tz = "UTC")
  withr::local_options(
    pslr.clock = function() {
      state$now <- state$now + step
      state$now
    },
    .local_envir = .env
  )
  state
}

# The name of another session's token.
fake_token <- function(id) paste0("token-", digest::digest(id, algo = "md5"))

# Record sleep requests instead of performing them.
local_recording_sleep <- function(.env = parent.frame()) {
  state <- new.env(parent = emptyenv())
  state$calls <- numeric()
  withr::local_options(
    pslr.lock_sleep = function(seconds) {
      state$calls <- c(state$calls, seconds)
      invisible(NULL)
    },
    .local_envir = .env
  )
  state
}

# Point the cache at a temporary directory and guarantee the in-process lock
# registry is empty again afterwards, whatever a test does to it.
local_lock_cache <- function(.env = parent.frame()) {
  cache <- withr::local_tempdir(.local_envir = .env)
  withr::local_options(pslr.cache_dir = cache, .local_envir = .env)
  withr::defer(psl_lock_state$held <- character(), envir = .env)
  cache
}

test_that("lock artifacts live under the cache locks directory", {
  cache <- local_lock_cache()
  url <- "https://example.test/list.dat"
  expect_identical(psl_lock_dir(), file.path(cache, "locks"))
  expect_identical(
    psl_lock_path(psl_publish_lock_name),
    file.path(cache, "locks", "publish.lock")
  )
  expect_identical(
    psl_lock_path(psl_source_lock_name(url)),
    file.path(cache, "locks", paste0(psl_source_stream_name(url), ".lock"))
  )
  # A lock name never carries URL text, so a lock listing leaks no source URL.
  expect_no_match(psl_source_lock_name(url), "example", fixed = TRUE)
})

test_that("acquiring creates the artifact and releasing removes it", {
  local_lock_cache()
  lock <- psl_lock_acquire("publish")
  expect_s3_class(lock, "psl_lock")
  expect_true(dir.exists(lock$path))
  expect_identical(psl_locks_held(), "publish")
  expect_identical(psl_lock_release(lock), "publish")
  expect_false(dir.exists(lock$path))
  expect_length(psl_locks_held(), 0L)
})

test_that("psl_with_lock releases the lock even when the body fails", {
  local_lock_cache()
  expect_error(psl_with_lock("publish", stop("body failed")), "body failed")
  expect_length(psl_locks_held(), 0L)
  expect_false(dir.exists(psl_lock_path("publish")))
})

test_that("a bounded wait gives up and reports busy without blocking", {
  local_lock_cache()
  local_fake_clock()
  sleeps <- local_recording_sleep()
  withr::local_options(
    pslr.lock_try_create = function(path) FALSE,
    pslr.lock_timeout = 5
  )
  expect_null(psl_lock_acquire("publish"))
  expect_gt(length(sleeps$calls), 0L)
  expect_length(psl_locks_held(), 0L)
})

test_that("a busy lock is a classed condition or NULL, as the caller asks", {
  local_lock_cache()
  local_fake_clock()
  local_recording_sleep()
  withr::local_options(
    pslr.lock_try_create = function(path) FALSE,
    pslr.lock_timeout = 3
  )
  busy <- tryCatch(
    psl_with_lock("publish", "never runs"),
    pslr_lock_busy = function(e) e
  )
  expect_s3_class(busy, "pslr_lock_busy")
  expect_identical(busy$lock, "publish")
  # The message says where the lock is and how long a dead one counts.
  expect_match(conditionMessage(busy), psl_lock_path("publish"), fixed = TRUE)
  expect_match(conditionMessage(busy), "15 minutes")
  expect_null(psl_with_lock("publish", "never runs", on_busy = "null"))
})

test_that("the body is skipped entirely when the lock is busy", {
  local_lock_cache()
  local_fake_clock()
  local_recording_sleep()
  withr::local_options(
    pslr.lock_try_create = function(path) FALSE,
    pslr.lock_timeout = 3
  )
  ran <- new.env(parent = emptyenv())
  ran$value <- FALSE
  psl_with_lock("publish", ran$value <- TRUE, on_busy = "null")
  expect_false(ran$value)
})

test_that("the normative order is source lock, then publish lock", {
  local_lock_cache()
  url <- "https://example.test/list.dat"
  result <- psl_with_source_lock(url, psl_with_publish_lock("committed"))
  expect_identical(result, "committed")
  expect_length(psl_locks_held(), 0L)
})

test_that("taking a source lock under the publish lock is refused", {
  local_lock_cache()
  url <- "https://example.test/list.dat"
  expect_error(
    psl_with_publish_lock(psl_with_source_lock(url, "unreachable")),
    "Lock order violation"
  )
  expect_length(psl_locks_held(), 0L)
})

test_that("re-entering a lock this process already holds is refused", {
  local_lock_cache()
  expect_error(
    psl_with_publish_lock(psl_with_publish_lock("unreachable")),
    "already held by this process"
  )
  expect_length(psl_locks_held(), 0L)
})

test_that("a publication guard names the lock it requires", {
  local_lock_cache()
  expect_error(
    psl_lock_assert_held("publish", "Publishing"),
    "Publishing requires the \"publish\" lock"
  )
  expect_null(psl_with_publish_lock(psl_lock_assert_held("publish", "X")))
})

test_that("a stale lock artifact does not by itself imply ownership", {
  local_lock_cache()
  withr::local_options(pslr.lock_stale_seconds = 60, pslr.lock_timeout = 0)
  path <- psl_lock_path("publish")
  dir.create(path, recursive = TRUE)

  # A fresh artifact is respected: the bounded wait expires busy.
  expect_null(psl_lock_acquire("publish"))

  # An artifact older than the staleness horizon is reclaimed, once.
  Sys.setFileTime(path, Sys.time() - 3600)
  lock <- psl_lock_acquire("publish")
  expect_s3_class(lock, "psl_lock")
  psl_lock_release(lock)
})

test_that("a wait ends in time when the clock stands still or goes back", {
  local_lock_cache()
  sleeps <- local_recording_sleep()
  local_fake_clock(step = -1)
  withr::local_options(pslr.lock_timeout = 5, pslr.lock_retry_interval = 1)
  dir.create(psl_lock_path("publish"), recursive = TRUE)
  local_mocked_bindings(psl_lock_age = \(path) 0)
  expect_null(psl_lock_acquire("publish"))
  expect_length(sleeps$calls, 5L)
})

test_that("the clock seam must supply a real time", {
  local_lock_cache()
  withr::local_options(pslr.clock = function() 0)
  expect_error(psl_now(), "must return a POSIXct time")
})

test_that("a cache folder that cannot be written fails without a wait", {
  # A file where a folder has to be stops every user, root included.
  local_pslr_clean()
  file <- withr::local_tempfile()
  writeLines("not a folder", file)
  locks_file <- withr::local_tempdir()
  writeLines("not a folder", file.path(locks_file, "locks"))
  for (dir in c(file, file.path(file, "cache"), locks_file)) {
    withr::local_options(
      pslr.cache_dir = dir,
      pslr.lock_sleep = \(seconds) stop("waited"),
      pslr.transport = \(...) stop("a request was made")
    )
    cnd <- expect_error(
      psl_with_publish_lock("never"),
      class = "pslr_lock_unavailable"
    )
    expect_match(conditionMessage(cnd), "cannot be written: .+")
    expect_length(psl_locks_held(), 0L)

    cnd <- expect_error(
      psl_refresh("https://example.test/list.dat"),
      class = "pslr_refresh_publication_error"
    )
    expect_match(conditionMessage(cnd), "cannot be written: .+")
    expect_identical(psl_status("cache")$state, "missing")
  }
  expect_identical(readLines(file), "not a folder")
})

test_that("a lock left behind in a folder that cannot be written is no wait", {
  local_pslr_clean()
  locked <- psl_lock_path(psl_publish_lock_name)
  dir.create(locked, recursive = TRUE)
  local_mocked_bindings(psl_lock_dir_problem = \() "reason")
  withr::local_options(pslr.lock_sleep = \(seconds) stop("waited"))
  expect_error(
    psl_with_publish_lock("never"),
    "cannot be written: reason",
    class = "pslr_lock_unavailable"
  )
})

test_that("a lock released at the wrong moment is still only busy", {
  # The create fails and the lock is gone right after, which looks like a
  # folder that cannot be written. The folder can, so the wait goes on.
  local_pslr_clean()
  seen <- new.env()
  seen$tries <- 0L
  withr::local_options(
    pslr.lock_sleep = \(seconds) NULL,
    pslr.lock_try_create = \(path) {
      seen$tries <- seen$tries + 1L
      seen$tries > 3L && dir.create(path)
    }
  )
  expect_identical(psl_with_publish_lock("done"), "done")
  expect_identical(seen$tries, 4L)
  # The check cleans up after itself.
  expect_length(list.files(psl_lock_dir(), all.files = TRUE, no.. = TRUE), 0L)
})

# Make the lock of `name` look as if its holder had been suspended for an hour.
age_lock <- function(name) {
  Sys.setFileTime(psl_lock_path(name), Sys.time() - 3600)
}

# Run `lines` in a second R process, with this pslr and this cache.
run_other_session <- function(lines) {
  path <- getNamespaceInfo("pslr", "path")
  load <- if (dir.exists(file.path(path, "Meta"))) {
    sprintf("library(pslr, lib.loc = %s)", deparse(dirname(path)))
  } else {
    sprintf("pkgload::load_all(%s, quiet = TRUE)", deparse(path))
  }
  script <- withr::local_tempfile(fileext = ".R")
  cache <- sprintf("options(pslr.cache_dir = %s)", deparse(psl_cache_dir()))
  libs <- deparse1(.libPaths())
  writeLines(c(sprintf(".libPaths(%s)", libs), cache, load, lines), script)
  out <- system2(
    file.path(R.home("bin"), "Rscript"),
    c("--vanilla", shQuote(script)),
    stdout = TRUE,
    stderr = TRUE,
    timeout = 120
  )
  if (!is.null(attr(out, "status"))) {
    stop(paste(out, collapse = "\n"))
  }
  out
}

test_that("a session that lost its lock publishes and releases nothing", {
  local_pslr_clean()
  url <- "https://example.test/list.dat"
  newer <- write_test_list("net")
  # The other session takes the lock over while this one waits for its answer,
  # publishes a newer list, and is then at work a second time.
  other <- c(
    "options(pslr.transport = function(request) {",
    sprintf("  file.copy(%s, request$destfile, TRUE)", deparse(newer)),
    "  pslr:::new_psl_transport_response(",
    "    status = 200L, headers = pslr:::psl_empty_headers(),",
    "    effective_url = request$url, body_path = request$destfile,",
    "    bytes_downloaded = as.integer(file.size(request$destfile))",
    "  )",
    "})",
    sprintf("pslr::psl_refresh(%s)", deparse(url)),
    sprintf(
      "invisible(pslr:::psl_lock_acquire(pslr:::psl_source_lock_name(%s)))",
      deparse(url)
    )
  )
  local_fake_transport(list(list(path = write_test_list())))
  scripted <- getOption("pslr.transport")
  after <- new.env()
  withr::local_options(pslr.transport = function(request) {
    age_lock(psl_source_lock_name(url))
    run_other_session(other)
    after$files <- folder_state(psl_cache_dir())
    scripted(request)
  })

  cnd <- expect_error(psl_refresh(url), class = "pslr_refresh_busy")
  expect_s3_class(cnd, "pslr_lock_busy")
  expect_match(conditionMessage(cnd), "no longer holds")
  expect_identical(psl_cache_selection()$checksum, psl_source_checksum(newer))
  # Not one file differs, so the lock of the other session is there as well.
  expect_length(psl_lock_tokens(psl_lock_path(psl_source_lock_name(url))), 1L)
  # The first row is the cache folder itself, where the download was staged.
  expect_identical(folder_state(psl_cache_dir())[-1L, ], after$files[-1L, ])
  expect_length(psl_locks_held(), 0L)
})

test_that("a lost publish lock stops the append and the deletion", {
  local_pslr_clean()
  checksum <- psl_with_publish_lock(
    psl_publish_snapshot(write_test_list())
  )$checksum
  steal <- function(stage) {
    unlink(psl_lock_path("publish"), recursive = TRUE)
    dir.create(psl_lock_path("publish"))
  }
  withr::local_options(pslr.publish_interrupt = steal)
  expect_error(
    psl_with_publish_lock(psl_publish_selection(checksum)),
    class = "pslr_lock_lost"
  )
  expect_identical(psl_cache_selection()$status, "empty")
  # The lock of the other session, here one of an older pslr, is still there.
  expect_true(dir.exists(psl_lock_path("publish")))
  age_lock("publish")

  withr::local_options(pslr.publish_interrupt = NULL)
  cnd <- expect_error(
    psl_with_publish_lock({
      steal()
      psl_prune_remove(checksum, character())
    }),
    class = "pslr_prune_partial_error"
  )
  expect_s3_class(cnd, "pslr_lock_busy")
  expect_identical(psl_as_refresh_busy(cnd), cnd)
  expect_identical(nrow(cnd$result), 0L)
  expect_identical(psl_snapshot_integrity(checksum, verify = TRUE), "ok")
})

test_that("a number that another session published is never written over", {
  # The other session publishes after the last check, right before the link.
  dir <- withr::local_tempdir()
  link <- psl_hard_link
  for (links in c(TRUE, FALSE)) {
    target <- file.path(dir, psl_generation_name(1L))
    local_mocked_bindings(psl_hard_link = function(from, to) {
      saveRDS("theirs", to)
      links && link(from, to)
    })
    expect_error(
      psl_store_append(dir, \(g) list(generation = g)),
      "Could not publish generation 1"
    )
    expect_identical(readRDS(target), "theirs")
    expect_identical(list.files(dir), basename(target))
    file.remove(target)
  }
  # A file system without hard links.
  local_mocked_bindings(psl_hard_link = \(from, to) FALSE)
  psl_store_append(dir, \(g) list(generation = g))
  expect_identical(list.files(dir), psl_generation_name(1L))
})

test_that("a lock lost right before the link is reported", {
  dir <- withr::local_tempdir()
  link <- psl_hard_link
  lock <- new.env()
  lock$lost <- FALSE
  local_mocked_bindings(psl_hard_link = function(from, to) {
    lock$lost <- TRUE
    link(from, to)
  })
  expect_error(
    psl_store_append(
      dir,
      \(g) list(generation = g),
      guard = \() if (lock$lost) stop("lock lost")
    ),
    "lock lost"
  )
  expect_identical(list.files(dir), psl_generation_name(1L))
})

test_that("only the lock whose age was read is removed", {
  local_lock_cache()
  path <- psl_lock_path("publish")
  replace_lock <- function() {
    unlink(path, recursive = TRUE)
    dir.create(path)
    file.create(file.path(path, fake_token("other")))
  }
  dir.create(path, recursive = TRUE)
  file.create(file.path(path, fake_token("gone")))
  # Another session removes the stale lock too, and is faster.
  local_mocked_bindings(psl_lock_age = function(path) {
    replace_lock()
    3600
  })
  expect_false(psl_lock_reclaim_stale(path))
  expect_identical(list.files(path), fake_token("other"))
})

test_that("the lock of an older pslr is respected, then taken over", {
  # It holds `owner.rds` and no token.
  local_lock_cache()
  withr::local_options(pslr.lock_timeout = 0)
  path <- psl_lock_path("publish")
  dir.create(path, recursive = TRUE)
  saveRDS(list(pid = 1L), file.path(path, "owner.rds"))
  expect_null(psl_lock_acquire("publish"))
  expect_identical(list.files(path), "owner.rds")
  age_lock("publish")
  lock <- psl_lock_acquire("publish")
  expect_s3_class(lock, "psl_lock")
  expect_identical(psl_lock_tokens(path), lock$token)
  psl_lock_release(lock)
  expect_false(dir.exists(path))
})

test_that("a release leaves no lock behind when another token is there", {
  local_lock_cache()
  lock <- psl_lock_acquire("publish")
  late <- file.path(lock$path, fake_token("late"))
  file.create(late)
  psl_lock_release(lock)
  expect_identical(list.files(lock$path), fake_token("late"))
  # What the late session does when it sees two tokens.
  psl_lock_delete(late)
  expect_true(psl_lock_delete_folder(lock$path))
})

test_that("two sessions in one lock folder do not both get the lock", {
  local_lock_cache()
  withr::local_options(pslr.lock_timeout = 0, pslr.lock_try_create = \(p) TRUE)
  path <- psl_lock_path("publish")
  dir.create(path, recursive = TRUE)
  file.create(file.path(path, fake_token("other")))
  expect_null(psl_lock_acquire("publish"))
  expect_identical(list.files(path), fake_token("other"))
  # The other one is an older pslr, which writes a note and no token.
  file.rename(
    file.path(path, fake_token("other")),
    file.path(path, "owner.rds")
  )
  expect_null(psl_lock_acquire("publish"))
  expect_identical(list.files(path), "owner.rds")
  # The folder is gone before the token is written.
  unlink(path, recursive = TRUE)
  expect_null(psl_lock_acquire("publish"))
  expect_length(psl_locks_held(), 0L)
})

# A folder outside the cache that nobody changed for an hour, and a link to it
# at `at`: a symbolic one, or on Windows a junction, which needs no privilege.
local_linked_folder <- function(at, env = parent.frame()) {
  folder <- withr::local_tempdir(.local_envir = env)
  dir.create(file.path(folder, "sub"))
  file.create(file.path(folder, c("thesis.txt", "owner.rds", "sub/data.csv")))
  Sys.setFileTime(folder, Sys.time() - 3600)
  dir.create(dirname(at), recursive = TRUE, showWarnings = FALSE)
  linked <- if (.Platform$OS.type == "windows") {
    Sys.junction(folder, at)
  } else {
    file.symlink(folder, at)
  }
  stopifnot(linked)
  followed <- file.exists(file.path(at, "thesis.txt"))
  if (.Platform$OS.type == "windows" && !followed) {
    # Windows can refuse this to a whole session, such as one over SSH.
    unlink(at, recursive = TRUE)
    skip("this Windows session does not follow junctions")
  }
  stopifnot(followed)
  folder
}

test_that("a lock that is a link is removed without what it points to (#30)", {
  local_pslr_clean()
  url <- "https://example.test/list.dat"
  local_fake_transport(list(list(path = write_test_list())))
  files <- c("owner.rds", "sub/data.csv", "thesis.txt")
  for (name in c(psl_publish_lock_name, psl_source_lock_name(url))) {
    for (use in list(\() psl_refresh(url, force = TRUE), psl_cache_prune)) {
      link <- psl_lock_path(name)
      folder <- local_linked_folder(link)
      use()
      expect_identical(list.files(folder, recursive = TRUE), files)
      psl_lock_remove(link, character())
      expect_false(dir.exists(link))
      expect_identical(list.files(folder, recursive = TRUE), files)
    }
  }
})

test_that("a link to nothing does not keep a lock busy (#30)", {
  skip_on_os("windows")
  local_lock_cache()
  withr::local_options(pslr.lock_timeout = 0)
  dir.create(psl_lock_dir(), recursive = TRUE)
  file.symlink("nowhere", psl_lock_path("publish"))
  lock <- psl_lock_acquire("publish")
  expect_s3_class(lock, "psl_lock")
  expect_identical(psl_lock_tokens(lock$path), lock$token)
  expect_false(psl_lock_is_link(lock$path))
  expect_false(psl_lock_is_link(psl_lock_path("absent")))
  expect_false(psl_lock_reclaim_stale(psl_lock_path("absent")))
})

test_that("a lock that takes the place of a link stays (#30)", {
  local_lock_cache()
  path <- psl_lock_path("publish")
  token <- file.path(path, fake_token("other"))
  # Another session removes the link after this one saw it, and takes the lock.
  local_mocked_bindings(psl_lock_is_link = function(path) {
    dir.create(path, showWarnings = FALSE, recursive = TRUE)
    file.create(token)
    TRUE
  })
  psl_lock_remove(path, character())
  expect_true(file.exists(token))
})

test_that("a lock dated in the future does not hold until then (#30)", {
  local_lock_cache()
  withr::local_options(pslr.lock_timeout = 0)
  path <- psl_lock_path("publish")
  dir.create(path, recursive = TRUE)
  Sys.setFileTime(path, Sys.time() + 600)
  expect_null(psl_lock_acquire("publish"))
  Sys.setFileTime(path, Sys.time() + 86400)
  lock <- psl_lock_acquire("publish")
  expect_s3_class(lock, "psl_lock")
  psl_lock_release(lock)
})

test_that("a clock ahead of the file server's takes no live lock (#43)", {
  local_lock_cache()
  withr::local_options(
    pslr.lock_timeout = 0,
    pslr.clock = \() Sys.time() + 3600
  )
  path <- psl_lock_path("publish")
  dir.create(path, recursive = TRUE)
  expect_null(psl_lock_acquire("publish"))
  expect_true(dir.exists(path))
  # Nothing is left of the folder that told the time.
  expect_identical(list.files(psl_lock_dir()), "publish.lock")
})

test_that("a lock holds a token and no note about its holder (#43)", {
  local_lock_cache()
  lock <- psl_lock_acquire("publish")
  expect_identical(list.files(lock$path), lock$token)
  psl_lock_release(lock)
})

test_that("a lock keeps what pslr did not write (#30)", {
  local_pslr_clean()
  withr::local_options(pslr.lock_timeout = 0)
  path <- psl_lock_path("publish")
  dir.create(path, recursive = TRUE)
  file.create(file.path(path, c("owner.rds", fake_token("old"))))
  folder <- local_linked_folder(file.path(path, "linked"))
  age_lock("publish")
  expect_error(
    psl_lock_acquire("publish"),
    "holds something pslr did not write: linked. Move what you want to keep",
    class = "pslr_lock_unavailable",
    fixed = TRUE
  )
  expect_error(
    psl_cache_prune(),
    "did not write",
    class = "pslr_refresh_publication_error"
  )
  url <- "https://example.test/list.dat"
  file.rename(path, psl_lock_path(psl_source_lock_name(url)))
  expect_error(
    psl_refresh(url),
    "did not write",
    class = "pslr_refresh_publication_error"
  )
  file.rename(psl_lock_path(psl_source_lock_name(url)), path)
  expect_length(list.files(folder, recursive = TRUE), 3L)
  # A release takes its own files out and leaves the rest.
  expect_false(psl_lock_remove(path, fake_token("old")))
  expect_identical(list.files(path), "linked")
  expect_length(list.files(folder, recursive = TRUE), 3L)
})

test_that("a file that only starts like a token is foreign (#30)", {
  local_lock_cache()
  withr::local_options(pslr.lock_timeout = 0)
  notes <- file.path(psl_lock_path("publish"), "token-notes.txt")
  dir.create(dirname(notes), recursive = TRUE)
  file.create(notes)
  age_lock("publish")
  expect_error(
    psl_lock_acquire("publish"),
    "did not write: token-notes.txt",
    class = "pslr_lock_unavailable"
  )
  expect_true(file.exists(notes))
})

test_that("a folder with the name of a lock's own file is foreign (#30)", {
  local_lock_cache()
  withr::local_options(pslr.lock_timeout = 0)
  path <- psl_lock_path("publish")
  for (name in c("owner.rds", fake_token("old"))) {
    dir.create(file.path(path, name), recursive = TRUE)
    file.create(file.path(path, name, "thesis.txt"))
    age_lock("publish")
    expect_error(
      psl_lock_acquire("publish"),
      paste("did not write:", name),
      class = "pslr_lock_unavailable"
    )
    expect_true(file.exists(file.path(path, name, "thesis.txt")))
    unlink(path, recursive = TRUE)
  }
})

test_that("an old lock that cannot be deleted is reported as such (#30)", {
  local_lock_cache()
  withr::local_options(pslr.lock_timeout = 0)
  path <- psl_lock_path("publish")
  dir.create(path, recursive = TRUE)
  local_mocked_bindings(psl_lock_remove = \(...) FALSE)
  expect_null(psl_lock_acquire("publish"))
  age_lock("publish")
  expect_error(
    psl_lock_acquire("publish"),
    "pslr cannot delete it",
    class = "pslr_lock_unavailable"
  )
})

test_that("a link to nothing that cannot be deleted is reported (#30)", {
  local_lock_cache()
  withr::local_options(pslr.lock_timeout = 0)
  link <- psl_lock_path("publish")
  folder <- local_linked_folder(link)
  unlink(folder, recursive = TRUE)
  # As on Windows, where R sees no link there.
  local_mocked_bindings(psl_lock_is_symlink = \(path) FALSE)
  expect_error(
    psl_lock_acquire("publish"),
    "pslr cannot delete it",
    class = "pslr_lock_unavailable"
  )
  unlink(link)
})

test_that("a lock whose taking is interrupted is not left held", {
  local_pslr_clean()
  # Stopped after the folder is signed, before the caller has the handle.
  lockBinding("proof", psl_lock_state)
  withr::defer(unlockBinding("proof", psl_lock_state))
  expect_error(psl_with_publish_lock("never"), "locked binding")
  unlockBinding("proof", psl_lock_state)
  expect_false(dir.exists(psl_lock_path(psl_publish_lock_name)))
  expect_identical(psl_with_publish_lock("again"), "again")
})
