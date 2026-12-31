# Append-only generation store (freshness v2).
#
# Three record streams -- source state, cache selection, and reminder
# preferences -- are persisted the same way: as a directory of immutable,
# zero-padded generation files (`00000001.rds`, `00000002.rds`, ...). A write
# creates a temporary file in the destination directory, writes and closes it,
# then links it to a generation name that does not yet exist. Published
# generation files are never overwritten, because replacing an existing file is
# not uniformly atomic across platforms. A reader ignores temporary files,
# validates every candidate, and takes the greatest structurally valid
# generation; an interrupted write therefore leaves either the prior generation
# or a complete new one visible, never a half-written record.
#
# This file is persistence only. It knows nothing about HTTP and takes no
# locks: locking layers on top of these helpers, which is why every entry point
# is a plain function over an explicit directory.

# ---------------------------------------------------------------------------
# Directory seams
# ---------------------------------------------------------------------------

# User config directory, the counterpart of `psl_cache_dir()`. Reminder
# preferences are configuration rather than a reproducible cache, so they live
# outside the cache tree and survive a cache wipe. `tools::R_user_dir()` is an
# R-approved location, and tests point `pslr.config_dir` at a temporary
# directory to stay hermetic.
psl_config_dir <- function() {
  getOption("pslr.config_dir", tools::R_user_dir("pslr", "config"))
}

# Directory holding one stream directory per source.
psl_sources_dir <- function() file.path(psl_cache_dir(), "sources")

# Stream directory for one source's append-only state. The directory name is a
# digest of the normalized request URL, so a directory listing never leaks a
# private source URL.
psl_source_stream_dir <- function(normalized_url) {
  file.path(psl_sources_dir(), psl_source_stream_name(normalized_url))
}

# Stream directory naming which snapshot `psl_use("cache")` resolves to.
psl_selection_stream_dir <- function() {
  file.path(psl_cache_dir(), "selections")
}

# Stream directory for the attach-reminder preference.
psl_reminder_stream_dir <- function() {
  file.path(psl_config_dir(), "reminder")
}

# Delete `path` and nothing else. `unlink()` expands wildcards by default, so in
# a cache folder named `a[1]` it would delete files in a sibling folder `a1`.
# Every deletion in the cache but that of a lock goes through here. Returns what
# `unlink()` does.
psl_unlink <- function(path, recursive = FALSE) {
  # Without wildcards `unlink()` leaves a leading `~` alone as well.
  unlink(path.expand(path), recursive = recursive, expand = FALSE)
}

# Is each path a link: a symbolic one, or a junction on Windows? pslr makes
# none, so what a link points to was never written by pslr. Two ways, because
# `Sys.readlink()` sees no link on Windows. It is "" for what is no link, and
# `NA` when it cannot tell or the path does not exist.
psl_is_link <- function(paths) {
  link <- Sys.readlink(paths)
  own <- file.path(normalizePath(dirname(paths), "/", FALSE), basename(paths))
  is.na(link) |
    nzchar(link) |
    normalizePath(paths, "/", mustWork = FALSE) != own
}

# ---------------------------------------------------------------------------
# Generation names
# ---------------------------------------------------------------------------

# Published generation files are exactly eight digits plus `.rds`. Fixed width
# keeps lexical and numeric order identical, and anything else in the directory
# -- temporary files, locks, editor debris -- is ignored by readers.
psl_generation_regex <- "^[0-9]{8}\\.rds$"
psl_generation_max <- 99999999L

# File name for one generation number.
psl_generation_name <- function(generation) {
  if (!psl_is_whole_number(generation) || generation < 1L) {
    stop("`generation` must be a single positive whole number.", call. = FALSE)
  }
  if (generation > psl_generation_max) {
    stop(
      sprintf(
        "Generation %.0f exceeds the %d-generation stream limit.",
        generation,
        psl_generation_max
      ),
      call. = FALSE
    )
  }
  sprintf("%08d.rds", as.integer(generation))
}

# Is something at `dir` that cannot be listed: a folder without permission, or
# another file in its place? `list.files()` reports both as an empty folder, and
# "nothing here" must never stand for "cannot tell".
psl_dir_unreadable <- function(dir) {
  file.exists(dir) && (!dir.exists(dir) || file.access(dir, 5L) != 0L)
}

# Generation numbers of the published files in `dir`, ascending. Temporary and
# unrelated files are dropped here, so no other helper has to know about them.
# Generations start at one, so `00000000.rds` is such a file.
psl_generation_numbers <- function(dir) {
  if (!dir.exists(dir)) {
    return(integer())
  }
  files <- list.files(dir, pattern = psl_generation_regex)
  numbers <- as.integer(sub("\\.rds$", "", files))
  sort(numbers[numbers >= 1L])
}

# ---------------------------------------------------------------------------
# Reading
# ---------------------------------------------------------------------------

psl_check_is_record <- function(record) {
  if (!is.list(record)) {
    stop("A record must be a named list.", call. = FALSE)
  }
}

# A record copied over another generation is an old answer under a new number.
# A file that is no generation is read with `generation = NA`.
psl_check_record_place <- function(record, generation) {
  stamped <- record[["generation"]]
  misplaced <- !is.na(generation) &&
    !is.null(stamped) &&
    !identical(stamped, generation)
  if (misplaced) {
    stop("A record must be stored under its own generation.", call. = FALSE)
  }
}

# Classify one published generation file. `validate` is a strict validator from
# the schema layer (or NULL to accept any list). The failure reason is coarse
# and deliberate: `unreadable` means the bytes are not a readable RDS object,
# `unsupported_schema` means a record in a newer format, written by a newer
# pslr, and `invalid` means a structurally broken record.
psl_store_classify <- function(path, generation, validate) {
  entry <- list(
    generation = generation,
    path = path,
    valid = FALSE,
    reason = NA_character_,
    message = NA_character_,
    record = NULL
  )
  # An empty file cannot hold a record. Classify it without opening it: a
  # named pipe also reports zero bytes and opening it could wait for a writer.
  if (isTRUE(file.size(path) == 0)) {
    entry$reason <- "unreadable"
    entry$message <- "The record is empty."
    return(entry)
  }
  # Wrapped, so that a stored condition object is not taken for a failed read.
  read <- tryCatch(
    list(value = readRDS(path)),
    error = \(e) list(failure = conditionMessage(e)),
    warning = \(w) list(failure = conditionMessage(w))
  )
  if (!is.null(read$failure)) {
    entry$reason <- "unreadable"
    entry$message <- read$failure
    return(entry)
  }
  record <- read$value
  problem <- tryCatch(
    {
      if (is.null(validate)) {
        psl_check_is_record(record)
      } else {
        validate(record)
      }
      psl_check_record_place(record, generation)
      NULL
    },
    error = identity
  )
  if (!is.null(problem)) {
    entry$reason <- if (inherits(problem, "pslr_newer_schema")) {
      "unsupported_schema"
    } else {
      "invalid"
    }
    entry$message <- conditionMessage(problem)
    return(entry)
  }
  entry$valid <- TRUE
  entry$record <- record
  entry
}

# Classify every published generation in `dir`, ascending.
psl_store_entries <- function(dir, validate = NULL) {
  numbers <- psl_generation_numbers(dir)
  lapply(numbers, function(generation) {
    psl_store_classify(
      file.path(dir, psl_generation_name(generation)),
      generation,
      validate
    )
  })
}

# Read the current record of a stream.
#
# Returns a result list rather than the bare record, because "no record yet",
# "a clean record", and "a clean record hiding behind a corrupt newer one" mean
# different things to a freshness claim and must stay distinguishable:
#
#   * `status = "empty"`     -- no published generation.
#   * `status = "ok"`        -- the greatest published generation is valid.
#   * `status = "recovered"` -- the greatest published generation is not valid;
#                               `record` is the greatest valid older one, and
#                               callers must not present it as confirmed
#                               current.
#   * `status = "corrupt"`   -- generations exist but none of them is valid, or
#                               the folder cannot be listed.
#
# `faults` describes every rejected generation, and `gaps` lists generation
# numbers missing from the retained range (compaction trims a stream from the
# bottom, so a gap is only a fault between the lowest and highest file present).
psl_store_read <- function(dir, validate = NULL) {
  entries <- psl_store_entries(dir, validate)
  numbers <- vapply(entries, \(e) e$generation, integer(1L))
  ok <- vapply(entries, \(e) e$valid, logical(1L))
  gaps <- if (length(numbers)) {
    setdiff(seq(min(numbers), max(numbers)), numbers)
  } else {
    integer()
  }
  faults <- lapply(entries[!ok], \(e) e[c("generation", "reason", "message")])
  status <- if (!length(entries)) {
    if (psl_dir_unreadable(dir)) "corrupt" else "empty"
  } else if (!any(ok)) {
    "corrupt"
  } else if (isTRUE(ok[[length(ok)]])) {
    "ok"
  } else {
    "recovered"
  }
  current <- if (any(ok)) entries[[max(which(ok))]] else NULL
  list(
    status = status,
    record = current$record,
    generation = if (is.null(current)) NA_integer_ else current$generation,
    faults = faults,
    gaps = as.integer(gaps)
  )
}

# The generations of a stream read that a newer pslr wrote.
psl_store_newer_generations <- function(read) {
  newer <- vapply(
    read$faults,
    \(f) identical(f$reason, "unsupported_schema"),
    logical(1L)
  )
  vapply(read$faults[newer], \(f) f$generation, integer(1L))
}

# Whether the record a stream read returned can be trusted to be the current
# one: `ok` and `empty` as read, `newer` when a newer pslr has written since,
# and `damaged` when anything else hides the newest generation. In the last two
# cases the returned record, if any, is an older one.
psl_store_trust <- function(read) {
  if (read$status %in% c("empty", "ok")) {
    return(read$status)
  }
  newer <- psl_store_newer_generations(read)
  hidden <- is.na(read$generation) | newer > read$generation
  if (length(newer) && any(hidden)) "newer" else "damaged"
}

# ---------------------------------------------------------------------------
# Writing
# ---------------------------------------------------------------------------

# Write one record to a new file and prove that it can be read back. On a full
# disk the last bytes can fail to arrive when the file is closed, which R does
# not report, and a cut-off record must never take a published name.
psl_write_record <- function(record, path) {
  con <- file(path, open = "wb")
  tryCatch(saveRDS(record, con), finally = close(con))
  complete <- tryCatch(
    {
      readRDS(path)
      TRUE
    },
    error = \(e) FALSE
  )
  if (!complete) {
    stop(
      sprintf("Could not write a complete record to %s.", dirname(path)),
      call. = FALSE
    )
  }
  invisible(path)
}

# Append one generation to a stream.
#
# `build` receives the generation number the record will be published under, so
# a record's `generation` field can never disagree with its file name. The
# record is written to a temporary file in the destination directory, closed,
# and only then linked to a generation name that does not yet exist -- an
# existing published generation is never replaced. `guard` is called right
# before that and stops when the caller may no longer write. Returns the
# published path invisibly.
psl_store_append <- function(dir, build, validate = NULL, guard = \() NULL) {
  if (!is.function(build)) {
    stop("`build` must be a function of the generation number.", call. = FALSE)
  }
  psl_dir_create_problem(dir)
  if (!dir.exists(dir)) {
    stop(sprintf("Could not create stream directory: %s", dir), call. = FALSE)
  }
  numbers <- psl_generation_numbers(dir)
  generation <- if (length(numbers)) max(numbers) + 1L else 1L
  record <- build(generation)
  if (!is.null(validate)) {
    validate(record)
  }
  stamped <- record$generation
  if (!is.null(stamped) && !identical(stamped, generation)) {
    stop(
      sprintf(
        "Record generation %s does not match published generation %d.",
        format(stamped),
        generation
      ),
      call. = FALSE
    )
  }
  target <- file.path(dir, psl_generation_name(generation))
  if (file.exists(target)) {
    stop(
      sprintf("Generation %d is already published in %s.", generation, dir),
      call. = FALSE
    )
  }
  tmp <- tempfile(pattern = "tmp-", tmpdir = dir, fileext = ".part")
  on.exit(psl_unlink(tmp), add = TRUE)
  psl_write_record(record, tmp)
  if (!psl_store_claim(tmp, target, guard)) {
    stop(
      sprintf("Could not publish generation %d in %s.", generation, dir),
      call. = FALSE
    )
  }
  invisible(target)
}

# Give a written record its published name, unless that name is taken.
#
# A hard link fails when the name exists, where a rename would replace the file.
# So when a session loses its lock between `guard()` and the link, and another
# one publishes in the meantime, that one has taken the number and the link
# fails. Its number is only free again once it is far below the newest one, and
# a record there is history that nobody reads as current (#23). The `guard()`
# after the link reports that, and a prune in the meantime. The record stays,
# because a later one may already build on it.
#
# Some file systems have no hard links. There the rename is what is left, and a
# session suspended right before it can replace the other one's record.
psl_store_claim <- function(tmp, target, guard) {
  guard()
  if (psl_hard_link(tmp, target)) {
    guard()
    return(TRUE)
  }
  guard()
  !file.exists(target) && file.rename(tmp, target)
}

psl_hard_link <- function(from, to) suppressWarnings(file.link(from, to))

# ---------------------------------------------------------------------------
# Compaction
# ---------------------------------------------------------------------------

# Trim a stream's history from the bottom.
#
# `keep` is the number of valid generations retained and is at least two: the
# latest valid generation plus at least one older valid generation, so a crash
# during a later append still leaves a readable predecessor. Only files strictly
# below the lowest retained generation are removed, which means compaction can
# never delete the only valid generation and can never delete a corrupt newer
# generation either -- erasing that would silently turn a `recovered` read into
# an `ok` one and hide the fault. Temporary files are left alone; they belong to
# a possibly live writer. Returns the removed paths invisibly.
psl_store_compact <- function(dir, keep = 2L, validate = NULL) {
  if (!psl_is_whole_number(keep) || keep < 2L) {
    stop("`keep` must be a single whole number of at least two.", call. = FALSE)
  }
  entries <- psl_store_entries(dir, validate)
  valid <- vapply(entries, \(e) e$valid, logical(1L))
  if (sum(valid) <= keep) {
    return(invisible(character()))
  }
  valid_numbers <- vapply(entries[valid], \(e) e$generation, integer(1L))
  floor_generation <- utils::tail(valid_numbers, as.integer(keep))[[1L]]
  numbers <- vapply(entries, \(e) e$generation, integer(1L))
  paths <- vapply(entries[numbers < floor_generation], \(e) e$path, "")
  # Deleting returns one status for a whole vector of paths, so delete one file
  # at a time and report only what actually went away.
  failures <- vapply(paths, psl_unlink, integer(1L))
  invisible(unname(paths[failures == 0L]))
}
