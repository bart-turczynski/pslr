# Referentially safe pruning (freshness v2).
#
# `psl_cache_prune()` is the package's one explicit destructive storage
# operation: it reclaims snapshot bytes that nothing points at any more. It is
# offline, takes only the publish lock, and is built around a single rule --
# NOTHING IS DELETED THAT CANNOT BE PROVEN UNREFERENCED. A refresh also deletes
# old lists, by the same rule and a stricter one of its own: see "After a
# refresh" below.
#
# A prune also removes what pslr 1.1.1 and earlier left in the cache directory, a
# format this version does not read. Those files are recognized by exact name
# only, and go only once the cache holds a selection that verifies, so a user
# is never left with neither cache.
#
# Four things are protected, and every one of them is a reference someone can
# still follow after the call returns:
#
#   1. the selected cache snapshot, which is what `psl_use("cache")` resolves;
#   2. every snapshot named by any source stream, across ALL sources rather
#      than only the canonical one, because a custom source's knowledge is a
#      persistent reference exactly like the official source's is;
#   3. the snapshot active in the calling R process, so pruning never breaks
#      the matcher of the session that asked for it; and
#   4. the `keep` most recently first-retrieved otherwise-unreferenced
#      snapshots, which is the deliberate slice of history a user keeps for
#      later comparison.
#
# Retention is ordered by the descriptor's `first_retrieved_at`, NOT by
# filesystem mtime. This is a deliberate correction of v1 behavior: mtime is
# mutable, and a backup restore, a file copy, or a `touch` rewrites it, so
# ordering by it can silently delete the newest history and keep the oldest.
# The descriptor records when these bytes were first received and is published
# once and never rewritten, so it is the only immutable fact about retrieval
# order.
#
# Provability is stronger than "read the current record". A stream whose newest
# generation is unreadable (`recovered` or `corrupt`) may reference any
# snapshot at all, and pruning cannot see which. Such a stream therefore makes
# EVERY published snapshot protected for this call, rather than being treated
# as though its readable older generation were the whole truth. That is also
# why pruning never tries to repair a stream: `psl_store_compact()` refuses to
# delete a corrupt newer generation on purpose, and working around it here
# would turn a reported fault into a silent one.
#
# What pruning deliberately does NOT do: it never touches reminder preferences
# (they live in the config directory, not the cache) and never changes which
# list is active.

# ---------------------------------------------------------------------------
# Arguments and result shape
# ---------------------------------------------------------------------------

# Validate the retention count: a single non-negative whole number. `Inf` counts
# as one, and the value is never made an integer, so any size of it works.
psl_validate_keep <- function(keep) {
  # Gate on scalar-numeric-non-missing first (short-circuit), then check the
  # value constraints vectorized so the guard is not one long `||` chain.
  ok <- is.numeric(keep) &&
    length(keep) == 1L &&
    !is.na(keep) &&
    isTRUE(keep >= 0 & keep == trunc(keep))
  if (!ok) {
    stop("`keep` must be a single non-negative whole number.", call. = FALSE)
  }
  invisible(NULL)
}

# The stable column contract of the result: one row per removed snapshot, with
# both halves of the pair named and the space it freed. A path is `NA` when
# that half was already absent, which is how an orphaned half reads. A file an
# older pslr left is a row of its own: its path is `bytes_path`, and it has no
# checksum.
psl_prune_row <- function(
  checksum,
  bytes_path = NA_character_,
  descriptor_path = NA_character_,
  bytes_reclaimed = 0
) {
  list(
    checksum = checksum,
    bytes_path = bytes_path,
    descriptor_path = descriptor_path,
    bytes_reclaimed = as.numeric(bytes_reclaimed)
  )
}

# Assemble the result frame from per-row field lists. Built column by column so
# an empty prune still returns the documented columns with the right types.
psl_prune_result <- function(rows) {
  field <- function(name, template) {
    vapply(rows, \(row) row[[name]], template)
  }
  data.frame(
    checksum = field("checksum", NA_character_),
    bytes_path = field("bytes_path", NA_character_),
    descriptor_path = field("descriptor_path", NA_character_),
    bytes_reclaimed = field("bytes_reclaimed", NA_real_),
    stringsAsFactors = FALSE,
    row.names = NULL
  )
}

# A prune that removed some but not all of what it selected. Rooted in the
# existing refresh-error family -- publication is the family that owns writes
# to the shared store -- and carries the result frame of what DID go away, so a
# caller can see exactly how far the operation got. `lost` says that it stopped
# because another session took over the lock, which is a busy error as well.
psl_prune_partial_error <- function(removed, failed, lost = FALSE) {
  condition <- psl_refresh_error(
    sprintf(
      "Pruned %d item(s), but %d could not be removed: %s. %s",
      nrow(removed),
      length(failed),
      toString(failed),
      if (lost) {
        "Another session took over the cache meanwhile. Try again."
      } else {
        paste(
          "The cache is still consistent; every remaining file is either",
          "referenced or a leftover you can remove by hand."
        )
      }
    ),
    c(
      "pslr_prune_partial_error",
      "pslr_refresh_publication_error",
      if (lost) c("pslr_refresh_busy", "pslr_lock_busy", "pslr_busy_error")
    )
  )
  condition$result <- removed
  condition$failed <- failed
  condition
}

# ---------------------------------------------------------------------------
# The protected set
# ---------------------------------------------------------------------------

# What one source stream contributes: the checksum it currently names, and how
# far that answer can be trusted.
psl_prune_source_reference <- function(read) {
  checksum <- read$record$checksum
  list(
    checksum = if (is.null(checksum)) NA_character_ else checksum,
    status = psl_store_trust(read)
  )
}

# Persistent references across the whole store: the selection plus every
# source. They are all there is only when no stream holds a record in a newer
# format anywhere (`newer`), and each can be read at its newest generation;
# otherwise `damage` says which one cannot and how to repair it.
psl_prune_references <- function() {
  sources <- psl_read_source_streams()
  refs <- c(
    list(psl_cache_selection()),
    lapply(sources, psl_prune_source_reference)
  )
  reads <- c(list(psl_read_selection()), sources)
  newer <- unlist(lapply(reads, psl_store_newer_generations))
  checksums <- vapply(refs, \(r) r$checksum, character(1L))
  trust <- vapply(refs, \(r) r$status, character(1L))
  damaged <- which(!trust %in% c("empty", "ok"))
  list(
    checksums = unique(checksums[!is.na(checksums)]),
    newer = length(newer) > 0L,
    damage = if (length(damaged)) {
      psl_prune_damage_message(damaged[1L] - 1L, sources)
    }
  )
}

# What is damaged, and the call that repairs it. `at` is the number of the
# source stream, or 0 for the selection. An address that may hold a login is
# not shown, nor is one known when no record of the stream can be read; then
# only the folder is left to name.
psl_prune_damage_message <- function(at, sources) {
  if (at == 0L) {
    return(paste(
      "The record of the selected list is damaged. To repair it, run",
      "psl_refresh()."
    ))
  }
  url <- psl_redact_url(sources[[at]]$record$request_url)
  if (is.na(url)) {
    return(sprintf(
      paste(
        "A record in %s is damaged. To repair it, run psl_refresh() with each",
        "address you use, or delete the folder of the source you no longer use."
      ),
      psl_sources_dir()
    ))
  }
  sprintf(
    paste(
      "The record of the source %s is damaged. To repair it, run",
      "psl_refresh() with that address."
    ),
    url
  )
}

# The snapshot this process is matching against, or nothing when the active
# list is not a cached snapshot. Reading it lazily initializes the bundled
# engine, which is memory only.
psl_prune_active_checksum <- function() {
  checksum <- psl_snapshots_active_checksum()
  if (is.na(checksum)) character() else checksum
}

# ---------------------------------------------------------------------------
# Selecting what to collect
# ---------------------------------------------------------------------------

# When these bytes were first received, in seconds, or `NA` when no readable
# descriptor records it, or when the bytes themselves are gone.
psl_prune_first_retrieved <- function(checksum) {
  if (!file.exists(psl_snapshot_bytes_path(checksum))) {
    return(NA_real_)
  }
  descriptor <- psl_read_snapshot_descriptor(checksum)
  as.numeric(psl_as_time(descriptor$first_retrieved_at))
}

# Unreferenced snapshots that are not covered by `keep`, newest retrieval kept
# first. A snapshot without one of its halves has no retrieval time to defend it
# and sorts last, so an orphaned half is collected before real history;
# checksum breaks ties, which makes the order deterministic.
psl_prune_collectable <- function(candidates, keep) {
  if (!length(candidates)) {
    return(character())
  }
  retrieved <- vapply(candidates, psl_prune_first_retrieved, numeric(1L))
  ordered <- candidates[order(-retrieved, candidates, na.last = TRUE)]
  if (length(ordered) <= keep) {
    return(character())
  }
  ordered[seq.int(keep + 1L, length(ordered))]
}

# ---------------------------------------------------------------------------
# What an older pslr left behind
# ---------------------------------------------------------------------------

# The only names pslr 1.1.1 and earlier published in the cache directory: the
# commit marker and content-addressed lists, under a SHA-256 or an MD5 digest.
psl_old_cache_regex <- "^(current[.]rds|psl-([0-9a-f]{32}|[0-9a-f]{64})[.]dat)$"

# Paths of those files, the marker first: without it an older pslr sees no
# cache, rather than one whose list is missing. These are the user's files, so
# the match is exact, looks only directly in the cache directory, and takes
# regular files alone -- never a folder, and never a link.
psl_prune_leftovers <- function() {
  paths <- file.path(
    psl_cache_dir(),
    list.files(psl_cache_dir(), pattern = psl_old_cache_regex)
  )
  paths[!psl_is_link(paths) & utils::file_test("-f", paths)]
}

# The files a killed refresh left: a body it was downloading, or a file it had
# not renamed yet. No live one is that old, because the lock its writer holds
# stops counting at the same age.
psl_part_leftovers <- function() {
  dirs <- c(
    psl_snapshot_dir(),
    psl_selection_stream_dir(),
    list.files(psl_sources_dir(), "^sha256-[0-9a-f]{64}$", full.names = TRUE)
  )
  dirs <- dirs[dir.exists(dirs) & !psl_is_link(dirs)]
  paths <- c(
    list.files(
      psl_cache_dir(),
      "^pslr-body-[0-9a-f]+[.]part$",
      full.names = TRUE
    ),
    list.files(dirs, "^tmp-[0-9a-f]+[.]part$", full.names = TRUE)
  )
  paths <- paths[!psl_is_link(paths) & utils::file_test("-f", paths)]
  paths[vapply(paths, psl_lock_is_stale, logical(1L))]
}

# Delete them, in passing: they were never part of the cache, so neither a
# refresh nor a prune reports them.
psl_part_clean <- function() psl_unlink(psl_part_leftovers())

# The leftovers still in use: the file the active list was read from, which
# `psl_use("path")` accepts, and those a published snapshot is stored in through
# a symbolic link. pslr never makes such a link, but a user who does would lose
# the list.
psl_prune_in_use <- function(leftovers, published) {
  used <- c(
    vapply(published, psl_snapshot_bytes_path, character(1L)),
    vapply(published, psl_snapshot_descriptor_path, character(1L)),
    active_meta()$path
  )
  normalizePath(leftovers, mustWork = FALSE) %in%
    normalizePath(used[!is.na(used)], mustWork = FALSE)
}

# Is there a current selection whose snapshot verifies? Only then is what an
# older pslr left behind certainly not the user's only cache.
psl_prune_selection_verifies <- function() {
  # No checksum verifies when no selection can be trusted.
  psl_snapshot_verified(psl_cache_selection()$checksum)
}

# ---------------------------------------------------------------------------
# Deletion
# ---------------------------------------------------------------------------

# Deterministic deletion seam. Tests install a hook that refuses to remove a
# named file, so the partial-deletion error can be asserted without depending
# on file-system permissions. Nothing is deleted once another session has taken
# over the publish lock, because it may have published a reference to the file.
psl_prune_unlink <- function(path) {
  if (!psl_lock_is_owned(psl_publish_lock_name)) {
    return(invisible(FALSE))
  }
  hook <- getOption("pslr.prune_unlink", NULL)
  if (is.function(hook)) {
    hook(path)
  } else {
    psl_unlink(path)
  }
  invisible(!file.exists(path))
}

# Remove one snapshot as a pair. The descriptor goes first, so the half-deleted
# state a failure can leave is bytes without an identity rather than an
# identity promising bytes. Returns the row describing what went away, plus
# whether the whole pair is now gone.
psl_prune_remove_one <- function(checksum) {
  paths <- c(
    descriptor_path = psl_snapshot_descriptor_path(checksum),
    bytes_path = psl_snapshot_bytes_path(checksum)
  )
  present <- paths[file.exists(paths)]
  sizes <- vapply(present, \(p) as.numeric(file.size(p)), numeric(1L))
  gone <- vapply(present, psl_prune_unlink, logical(1L))
  removed <- names(present)[gone]
  row <- psl_prune_row(
    checksum,
    bytes_path = if ("bytes_path" %in% removed) {
      paths[["bytes_path"]]
    } else {
      NA_character_
    },
    descriptor_path = if ("descriptor_path" %in% removed) {
      paths[["descriptor_path"]]
    } else {
      NA_character_
    },
    bytes_reclaimed = sum(sizes[gone])
  )
  list(row = row, complete = all(gone), removed = any(gone))
}

# Remove one file an older pslr left.
psl_prune_remove_leftover <- function(path) {
  size <- as.numeric(file.size(path))
  gone <- psl_prune_unlink(path)
  list(
    row = psl_prune_row(
      NA_character_,
      bytes_path = path,
      bytes_reclaimed = size
    ),
    complete = gone,
    removed = gone
  )
}

# Remove every selected snapshot and leftover, then report. A failure does not
# abort the sweep: the remaining candidates are just as unreferenced, and
# stopping early would leave more debris behind than finishing does.
psl_prune_remove <- function(collectable, leftovers) {
  outcomes <- c(
    lapply(collectable, psl_prune_remove_one),
    lapply(leftovers, psl_prune_remove_leftover)
  )
  kept <- outcomes[vapply(outcomes, \(o) o$removed, logical(1L))]
  removed <- psl_prune_result(lapply(kept, \(o) o$row))
  incomplete <- !vapply(outcomes, \(o) o$complete, logical(1L))
  failed <- c(collectable, leftovers)[incomplete]
  if (length(failed)) {
    lost <- !psl_lock_is_owned(psl_publish_lock_name)
    stop(psl_prune_partial_error(removed, failed, lost))
  }
  removed
}

# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

# What the records say about the lists in the cache: which are `published`, which
# of them a record names, whether a newer pslr wrote anything here, and the
# `problem` that forbids to delete any list, or NULL.
psl_prune_survey <- function() {
  published <- psl_snapshots_published()
  references <- psl_prune_references()
  newer <- references$newer ||
    any(vapply(published, psl_snapshot_is_newer, logical(1L)))
  list(
    published = published,
    referenced = references$checksums,
    newer = newer,
    problem = if (newer) psl_newer_format_message() else references$damage
  )
}

# The published lists that nothing refers to: no record, nor this session.
psl_prune_unreferenced <- function(survey) {
  setdiff(survey$published, c(survey$referenced, psl_prune_active_checksum()))
}

# The whole decision, under the publish lock: read every reference, protect
# what they name, and collect the rest. When one stream cannot be read, or a
# newer pslr wrote anything here, nothing at all goes, leftovers included, and a
# warning says why. A cache with no snapshot has no selection that verifies, so
# there is nothing to collect in it either.
psl_prune_locked <- function(keep) {
  survey <- psl_prune_survey()
  if (!survey$newer) {
    psl_part_clean()
  }
  problem <- survey$problem
  if (!is.null(problem)) {
    warning("No list was deleted from the cache. ", problem, call. = FALSE)
  }
  if (!is.null(problem) || !length(survey$published)) {
    return(psl_prune_result(list()))
  }
  leftovers <- psl_prune_leftovers()
  if (length(leftovers) && !psl_prune_selection_verifies()) {
    leftovers <- character()
  }
  leftovers <- leftovers[!psl_prune_in_use(leftovers, survey$published)]
  psl_lock_assert_owned()
  psl_prune_remove(
    psl_prune_collectable(psl_prune_unreferenced(survey), keep),
    leftovers
  )
}

# ---------------------------------------------------------------------------
# After a refresh
# ---------------------------------------------------------------------------
#
# A successful refresh deletes old lists too, so that the cache does not grow
# without end. Nobody asked for that deletion by name, so it leaves alone what
# a prune would collect whenever there is a doubt:
#
#   * a damaged record, before the refresh or after it, means that nothing goes:
#     neither the references nor the age of a list are certain. The refresh
#     repairs what it can, so this has to be asked before as well. A damaged
#     record that a newer, readable one has replaced says nothing about today
#     and doesn't count, as in a prune;
#   * so does a link anywhere in the cache folder, or a folder that might
#     hide one;
#   * a list goes only when it is whole, its age is known and its bytes are the
#     published ones, so half a list, or a file pslr did not write, stays; and
#   * what a record or this session used at the start or just before the
#     commit stays, even if the refresh replaced it.
#
# It never waits for another session, and never says anything: the refresh is
# done by then, and the next one tries again.

# Look for links one level at a time, without following them. list.files()
# silently skips folders it cannot read, so check permission at every level.
psl_prune_can_inspect <- function() {
  dirs <- psl_cache_dir()
  while (length(dirs)) {
    if (any(file.access(dirs, 5L) != 0L)) {
      return(FALSE)
    }
    paths <- list.files(dirs, all.files = TRUE, full.names = TRUE, no.. = TRUE)
    if (any(psl_is_link(paths))) {
      return(FALSE)
    }
    dirs <- paths[dir.exists(paths)]
  }
  TRUE
}

# A missing half stays. A record must describe this cache file, which can
# never be empty. If the bytes have changed, leave them alone as well.
psl_prune_descriptor_damaged <- function(checksum) {
  descriptor <- psl_classify_snapshot_descriptor(checksum)
  if (!identical(descriptor$status, "ok")) {
    return(!identical(descriptor$status, "missing"))
  }
  record <- descriptor$record
  bytes <- psl_snapshot_bytes_path(checksum)
  size <- file.size(bytes)
  !identical(record$storage, "cache") ||
    !identical(record$path, basename(bytes)) ||
    record$size == 0L ||
    isTRUE(size == 0) ||
    (isTRUE(size != record$size) && psl_verify_checksum(bytes, checksum))
}

# Check each descriptor once for both damage and newer formats.
psl_prune_certain_survey <- function() {
  if (!psl_prune_can_inspect()) {
    return(NULL)
  }
  refs <- psl_prune_references()
  if (refs$newer || !is.null(refs$damage)) {
    return(NULL)
  }
  published <- psl_snapshots_published()
  if (!any(vapply(published, psl_prune_descriptor_damaged, logical(1L)))) {
    list(published = published, referenced = refs$checksums)
  }
}

# A busy cache or any problem during cleanup leaves the refresh alone.
psl_prune_try <- function(expr) {
  tryCatch(
    {
      # A suspended refresh may already have lost its source lock.
      psl_lock_assert_owned()
      psl_with_publish_lock(expr, timeout = 0, on_busy = "null")
    },
    warning = \(w) NULL,
    error = \(e) NULL
  )
}

# Take a consistent reading at the start and again just before publication.
# NULL at either point rules out deletion, even if the commit repairs a record.
psl_prune_before_refresh <- function(keep, spared = character()) {
  if (is.infinite(keep) || is.null(spared)) {
    return(NULL)
  }
  psl_prune_try({
    survey <- psl_prune_certain_survey()
    psl_lock_assert_owned()
    if (!is.null(survey)) {
      c(spared, survey$referenced, psl_prune_active_checksum())
    }
  })
}

# Are both halves there, do the bytes match, and is it known how old the list
# is? A descriptor may leave that open.
psl_prune_is_certain <- function(checksum) {
  descriptor <- psl_read_snapshot_descriptor(checksum)
  bytes <- psl_snapshot_bytes_path(checksum)
  !is.null(descriptor) &&
    !is.na(descriptor$first_retrieved_at) &&
    psl_snapshot_size_matches(bytes, descriptor) &&
    psl_verify_checksum(bytes, checksum)
}

# The lists to delete after a refresh: all but the `keep` newest ones that
# nothing refers to, without those in `spared`.
psl_prune_outdated <- function(keep, spared) {
  survey <- psl_prune_certain_survey()
  if (is.null(survey)) {
    return(character())
  }
  unreferenced <- psl_prune_unreferenced(survey)
  if (length(unreferenced) <= keep) {
    return(character())
  }
  certain <- vapply(unreferenced, psl_prune_is_certain, logical(1L))
  setdiff(psl_prune_collectable(unreferenced[certain], keep), spared)
}

# Delete them. `before` is what `psl_prune_before_refresh()` said, and `current`
# the list of this refresh. Whatever goes wrong here, the refresh succeeded.
psl_prune_after_refresh <- function(keep, before, current) {
  if (is.null(before)) {
    return(invisible(NULL))
  }
  psl_prune_try({
    outdated <- psl_prune_outdated(keep, c(before, current))
    psl_lock_assert_owned()
    psl_prune_remove(outdated, character())
  })
  invisible(NULL)
}

#' Prune unreferenced local Public Suffix List snapshots
#'
#' Reclaims cached snapshots that nothing points at any more. The call is
#' explicit, strictly offline, and destructive by design: it deletes snapshot
#' files, and the files pslr 1.1.1 or earlier left in the cache folder. It
#' never changes which list is active, and every reference that could still be
#' followed survives it.
#'
#' You rarely need it: a successful [psl_refresh()] deletes old snapshots by
#' itself and keeps the 10 newest unreferenced ones. Call `psl_cache_prune()` to
#' keep fewer, to see what is deleted, or when a refresh leaves old snapshots
#' because something in the cache is damaged.
#'
#' @details
#' A snapshot is protected, and therefore never removed, when it is any of:
#'
#' * the selected cache snapshot, the one [psl_use()] resolves with
#'   `source = "cache"`;
#' * named by any source's stored state, across every source this cache knows,
#'   not only the official endpoint;
#' * active in the calling R session; or
#' * among the `keep` most recently first-retrieved snapshots that none of the
#'   above already protects.
#'
#' Retention is ordered by when a snapshot's bytes were *first retrieved*, as
#' recorded in its descriptor when it was published, rather than by file
#' modification time. A copy, a restore from backup, or any tool that rewrites
#' timestamps changes mtime but not the fact of when the bytes were received,
#' so first retrieval is the only stable order for history.
#'
#' Pruning runs under the cache's publication lock and removes a snapshot's two
#' files, `.dat` and `.rds`, together, or the one that is left when the other is
#' gone, so it can never leave a reference pointing at bytes that are gone.
#' Snapshot state pslr cannot fully read is treated as a reference it cannot
#' see: if any source or selection stream is damaged, or a newer pslr wrote
#' anything in the cache in a format this version cannot read, no snapshot is
#' deleted, and a warning says what to repair.
#' Files that an interrupted refresh left behind are deleted once they are 15
#' minutes old, by a prune and by the next refresh. They are not in the result.
#' Pruning never reads or writes the reminder preference, which is configuration
#' and lives outside the cache.
#'
#' pslr 1.1.1 and earlier stored the cache in a format this version no longer
#' reads: `current.rds`, and lists named `psl-<hex>.dat`, where `<hex>` is a
#' checksum. A prune deletes these files, whatever `keep` says, but only when
#' the selected cache snapshot exists and matches its checksum. Until then, run
#' [psl_refresh()] first. Only regular files with exactly these names, directly
#' in the cache folder, are deleted; symbolic links and folders are left
#' alone.
#'
#' One honest limitation: pruning cannot discover engines held by *other* R
#' processes, which already hold their parsed rules in memory. It therefore
#' guarantees persistent referential integrity -- no stored reference is ever
#' left dangling -- and not continued on-disk availability for another
#' process's detached engine descriptor.
#'
#' @param keep Number of unreferenced snapshots to retain *in addition to*
#'   every referenced one, as a single non-negative whole number. The default
#'   `1` keeps one snapshot of history beyond what is still referenced; `0`
#'   keeps only referenced snapshots; `Inf` keeps every snapshot, so that the
#'   call removes only the files pslr 1.1.1 or earlier left.
#'
#' @return Invisibly, a [data.frame] with one row per removed snapshot and the
#'   columns `checksum` (character, the `"sha256:<hex>"` identity),
#'   `bytes_path` and `descriptor_path` (character paths removed, `NA` when
#'   that half was already absent), and `bytes_reclaimed` (numeric). Each file
#'   left by pslr 1.1.1 or earlier is a row of its own, after the snapshots,
#'   with its path in `bytes_path` and `NA` as `checksum` and
#'   `descriptor_path`. The frame has zero rows when nothing was pruned,
#'   including when there is no cache at all. A prune that removes only part of
#'   what it selected signals an error
#'   of class `pslr_prune_partial_error` whose `result` field is this same
#'   frame, describing what was removed before the failure. When another process
#'   is changing the cache, or took over while this one was suspended, the error
#'   is a `pslr_refresh_busy`; try again.
#' @seealso [psl_snapshots()], which lists what a prune would consider;
#'   [psl_refresh()], which publishes the snapshots this reclaims, and deletes
#'   the oldest by itself; [psl_use()].
#' @examples
#' # Deleting cached snapshots is never a side effect of running an example:
#' \dontrun{
#' psl_cache_prune() # keep referenced snapshots plus one more
#' psl_cache_prune(keep = 0) # keep only referenced snapshots
#' }
#' @export
psl_cache_prune <- function(keep = 1L) {
  psl_validate_keep(keep)
  if (!dir.exists(psl_cache_dir())) {
    return(invisible(psl_prune_result(list())))
  }
  removed <- psl_refresh_with_busy(
    psl_with_publish_lock(psl_prune_locked(keep))
  )
  invisible(removed)
}
