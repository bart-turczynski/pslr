# Test helpers for refresh / activation (PRD s7.4, s11.3; freshness v2).

# Path to the bundled PSL source snapshot used as an offline download fixture.
bundled_dat_path <- function() {
  system.file("extdata", "public_suffix_list.dat", package = "pslr")
}

# A complete but minimal PSL, written to a temporary file. `extra` adds ICANN
# rules, which is how a test produces upstream bytes that differ from the
# bundled fixture without touching the network. `header` adds lines above the
# first section, where the official download names its version and commit.
write_test_list <- function(
  extra = character(),
  path = NULL,
  header = character()
) {
  if (is.null(path)) {
    path <- tempfile("pslr-list-", fileext = ".dat")
  }
  writeLines(
    c(
      header,
      "// ===BEGIN ICANN DOMAINS===",
      "com",
      "co.uk",
      extra,
      "// ===END ICANN DOMAINS===",
      "// ===BEGIN PRIVATE DOMAINS===",
      "example.com",
      "// ===END PRIVATE DOMAINS==="
    ),
    path
  )
  path
}

# The two lines the official download adds to the upstream list.
upstream_header <- function(version = NULL, commit = NULL) {
  c(
    "// This Source Code Form is subject to the terms of the MPL.",
    "",
    if (!is.null(version)) paste0("// VERSION: ", version),
    if (!is.null(commit)) paste0("// COMMIT: ", commit)
  )
}

# One field of a transport step, with its default.
step_field <- function(step, name, default) {
  value <- step[[name]]
  if (is.null(value)) default else value
}

# Put the body of one scripted response at `destfile`, and say whether there is
# one. A `304` never has one, as with the real transport.
stage_step_body <- function(step, status, destfile) {
  if (identical(status, 304L)) {
    return(FALSE)
  }
  if ("body" %in% names(step)) {
    if (!is.null(step$body)) {
      writeLines(step$body, destfile)
    }
    return(!is.null(step$body))
  }
  if (!identical(status, 200L)) {
    return(FALSE)
  }
  src <- step_field(step, "path", bundled_dat_path())
  if (!file.copy(src, destfile, overwrite = TRUE)) {
    stop("fake transport could not stage its fixture", call. = FALSE)
  }
  TRUE
}

# Install a scripted offline transport for the calling test.
#
# Each element of `steps` answers one request in order. Anything past the end
# gets `then`, which is the last step unless a test says otherwise, and an empty
# script answers every request with HTTP 200 carrying the bundled list. A step
# is a list with any of `status`, `headers`, and one of `path` (a local file
# whose bytes become the body of a `200`) or `body` (the lines of the body,
# whatever the status; `NULL` for a `200` without one).
#
# Returns the recording environment, so a test can assert the exact number of
# requests -- zero for a courtesy skip, one for a conditional check, two for a
# `304` repair -- and inspect the headers that were actually sent.
local_fake_transport <- function(
  steps = list(),
  ...,
  then = if (length(steps)) steps[[length(steps)]] else list(),
  .env = parent.frame()
) {
  psl_check_empty_dots(...)
  force(then)
  state <- new.env(parent = emptyenv())
  state$requests <- list()
  transport <- function(request) {
    n <- length(state$requests) + 1L
    state$requests[[n]] <- request
    step <- if (n <= length(steps)) steps[[n]] else then
    status <- as.integer(step_field(step, "status", 200L))
    has_body <- stage_step_body(step, status, request$destfile)
    new_psl_transport_response(
      status = status,
      headers = step_field(step, "headers", psl_empty_headers()),
      effective_url = request$url,
      body_path = if (has_body) request$destfile else NA_character_,
      bytes_downloaded = if (has_body) {
        as.integer(file.size(request$destfile))
      } else {
        0L
      }
    )
  }
  withr::local_options(pslr.transport = transport, .local_envir = .env)
  state
}

request_count <- function(state) length(state$requests)

# Headers actually sent with request `n`, as a named character vector.
request_headers <- function(state, n = 1L) state$requests[[n]]$headers

# One header of request `n`, or `NA` when it was not sent.
request_header <- function(state, n, field) {
  psl_response_header(state$requests[[n]], field)
}

# Where one test may stage a response body.
local_destfile <- function(.env = parent.frame()) {
  file.path(withr::local_tempdir(.local_envir = .env), "body.part")
}

# Leave a cache as pslr 1.1.1 and earlier wrote it: a content-addressed
# `psl-<hex>.dat` plus the `current.rds` commit marker naming it. Returns both
# paths. The marker holds bytes no reader accepts, so a test fails if pslr
# ever opens it.
seed_old_cache <- function(dir, src = bundled_dat_path()) {
  dat <- file.path(
    dir,
    sub("^sha256:(.*)$", "psl-\\1.dat", psl_source_checksum(src))
  )
  file.copy(src, dat, overwrite = TRUE)
  marker <- file.path(dir, "current.rds")
  writeLines("never opened", marker)
  c(marker = marker, dat = dat)
}

# Every path under `dir`, folders and hidden files included, with its type,
# size, modification time and content. Two equal results mean nothing in the
# folder changed.
folder_state <- function(dir) {
  paths <- sort(
    list.files(dir, recursive = TRUE, all.files = TRUE, include.dirs = TRUE),
    method = "radix"
  )
  # The folder itself, whose time shows a file that came and went.
  paths <- c(".", paths)
  info <- file.info(file.path(dir, paths), extra_cols = FALSE)
  md5 <- rep(NA_character_, length(paths))
  md5[!info$isdir] <- tools::md5sum(file.path(dir, paths[!info$isdir]))
  data.frame(
    path = paths,
    isdir = info$isdir,
    size = ifelse(info$isdir, NA, info$size),
    mtime = as.numeric(info$mtime),
    md5 = md5,
    stringsAsFactors = FALSE
  )
}

# Isolate session state for one test: private cache and config directories, no
# leaked transport, no lock the previous test forgot to release, and a reset
# active list before and after the test body.
local_pslr_clean <- function(env = parent.frame()) {
  dir <- withr::local_tempdir(.local_envir = env)
  withr::local_options(
    pslr.cache_dir = dir,
    pslr.config_dir = file.path(dir, "config"),
    pslr.transport = NULL,
    pslr.max_bytes = NULL,
    pslr.clock = NULL,
    .local_envir = env
  )
  psl_lock_state$held <- character()
  reset_active_for_test()
  withr::defer(
    {
      psl_lock_state$held <- character()
      reset_active_for_test()
    },
    envir = env
  )
  dir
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

reset_active_for_test <- function() {
  # Nulling the state discards the engine and its cache; the next query lazily
  # rebuilds a fresh engine carrying a fresh empty cache.
  the_matcher$state <- NULL
  invisible(NULL)
}
