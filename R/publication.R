# Referentially safe publication (freshness v2).
#
# Publication is ordered so that a reader can never observe a reference to
# bytes that are not there. Within one commit the order is always:
#
#   1. snapshot bytes    (`snapshots/sha256-<hex>.dat`, immutable);
#   2. snapshot descriptor (`snapshots/sha256-<hex>.rds`, immutable);
#   3. source-state generation, which may reference that checksum;
#   4. cache-selection generation, which names the snapshot `psl_use("cache")`
#      resolves to.
#
# Steps 1 and 2 create content only; steps 3 and 4 create references. An
# interrupt therefore leaves at worst unreferenced snapshot bytes -- reclaimed
# later by pruning -- and `.part` files, which the next refresh or prune
# deletes, but never a dangling reference. Source state and
# selection are deliberately not one transaction: an interrupt between them can
# expose newer source knowledge alongside the older safe selection, which a
# later refresh repairs.
#
# Every function here runs under the publish lock, and the composite refresh
# publication also requires the caller's source lock, so the normative lock
# order is checked rather than assumed. Nothing here makes a network request;
# the bytes arrive already downloaded and validated.

# ---------------------------------------------------------------------------
# Snapshot paths
# ---------------------------------------------------------------------------

# Directory holding immutable snapshot bytes and their descriptors.
psl_snapshot_dir <- function() file.path(psl_cache_dir(), "snapshots")

# File-name stem for one snapshot: the checksum identity with its `:` replaced
# by `-`, which keeps the name portable across file systems.
psl_snapshot_slug <- function(checksum) {
  sub(":", "-", psl_checksum_id(checksum), fixed = TRUE)
}

psl_snapshot_bytes_path <- function(checksum) {
  file.path(psl_snapshot_dir(), paste0(psl_snapshot_slug(checksum), ".dat"))
}

psl_snapshot_descriptor_path <- function(checksum) {
  file.path(psl_snapshot_dir(), paste0(psl_snapshot_slug(checksum), ".rds"))
}

# Classify one snapshot descriptor: `status` is `missing`, `ok`, `newer` for a
# format only a newer pslr reads, or `damaged` for anything else, a descriptor
# of other bytes included. `record` is NULL unless it is `ok`.
psl_classify_snapshot_descriptor <- function(checksum) {
  identity <- psl_checksum_id(checksum)
  path <- psl_snapshot_descriptor_path(identity)
  if (!file.exists(path)) {
    return(list(status = "missing", record = NULL))
  }
  entry <- psl_store_classify(path, NA_integer_, function(x) {
    validate_psl_snapshot_descriptor(x)
    if (!identical(x$checksum, identity)) {
      stop("A snapshot descriptor names other bytes.", call. = FALSE)
    }
  })
  status <- if (entry$valid) {
    "ok"
  } else if (identical(entry$reason, "unsupported_schema")) {
    "newer"
  } else {
    "damaged"
  }
  list(status = status, record = entry$record)
}

# Read one snapshot descriptor, or NULL when it is absent or not a descriptor
# this release understands.
psl_read_snapshot_descriptor <- function(checksum) {
  psl_classify_snapshot_descriptor(checksum)$record
}

# Did a newer pslr describe this snapshot, in a format this one cannot read?
psl_snapshot_is_newer <- function(checksum) {
  identical(psl_classify_snapshot_descriptor(checksum)$status, "newer")
}

# Which upstream list a published snapshot is: its `content_date` and `commit`,
# each `NA` when unknown. The descriptor records both. One published by pslr
# 1.2.x records neither, and a readable descriptor is never rewritten, so they
# are read from the stored list -- once its bytes are proven to be the bytes
# that were published, or, with `verify = FALSE`, are at least as many.
psl_snapshot_provenance <- function(checksum, verify = TRUE) {
  unknown <- list(content_date = NA_character_, commit = NA_character_)
  descriptor <- psl_read_snapshot_descriptor(checksum)
  if (is.null(descriptor)) {
    return(unknown)
  }
  recorded <- descriptor[names(unknown)]
  if (!all(is.na(recorded))) {
    return(recorded)
  }
  bytes <- psl_snapshot_bytes_path(checksum)
  trusted <- if (verify) {
    psl_verify_checksum(bytes, checksum)
  } else {
    psl_snapshot_size_matches(bytes, descriptor)
  }
  if (!trusted) {
    return(unknown)
  }
  tryCatch(
    psl_read_list_header(bytes),
    error = \(e) unknown,
    warning = \(w) unknown
  )
}

# Are the stored bytes as many as their descriptor says?
psl_snapshot_size_matches <- function(bytes, descriptor) {
  isTRUE(file.size(bytes) == descriptor$size)
}

# Classify a published snapshot without reparsing the list: `ok`, `missing`
# (bytes or descriptor absent), `checksum_mismatch` (bytes present but not the
# bytes the name claims), or `unknown_schema` (a descriptor this release cannot
# validate, or one that states another size than its verified bytes have).
# `verify = FALSE` skips the rehash, which is the cheap check a publication
# guard needs.
psl_snapshot_integrity <- function(checksum, verify = FALSE) {
  identity <- psl_checksum_id(checksum)
  bytes <- psl_snapshot_bytes_path(identity)
  descriptor <- psl_snapshot_descriptor_path(identity)
  if (!file.exists(bytes) || !file.exists(descriptor)) {
    return("missing")
  }
  record <- psl_read_snapshot_descriptor(identity)
  if (is.null(record)) {
    return("unknown_schema")
  }
  if (!verify) {
    return("ok")
  }
  if (!psl_verify_checksum(bytes, identity)) {
    return("checksum_mismatch")
  }
  if (psl_snapshot_size_matches(bytes, record)) "ok" else "unknown_schema"
}

# ---------------------------------------------------------------------------
# Guards and seams
# ---------------------------------------------------------------------------

# Deterministic interruption seam. Tests install a hook that aborts at a named
# stage -- "bytes", "descriptor", "source_state", "selection" -- so the
# post-interrupt state can be asserted without racing a real process.
psl_publish_checkpoint <- function(stage) {
  hook <- getOption("pslr.publish_interrupt", NULL)
  if (is.function(hook)) {
    hook(stage)
  }
  invisible(stage)
}

# Refuse to publish a reference to bytes that are not resolvable. This is the
# single enforcement point for the "no dangling reference" invariant, so every
# reference-writing helper below routes through it.
psl_require_publishable <- function(checksum, what) {
  psl_refuse_newer_snapshot(checksum)
  integrity <- psl_snapshot_integrity(checksum)
  if (identical(integrity, "ok")) {
    return(invisible(psl_checksum_id(checksum)))
  }
  stop(errorCondition(
    sprintf(
      "Refusing to publish %s referencing snapshot %s: %s.",
      what,
      psl_checksum_id(checksum),
      switch(
        integrity,
        missing = "its bytes or descriptor are not published",
        unknown_schema = "its descriptor is unreadable or unsupported",
        integrity
      )
    ),
    checksum = psl_checksum_id(checksum),
    integrity = integrity,
    class = "pslr_publication_error"
  ))
}

# Number of generations each stream retains after a publication. Compaction
# runs under the publish lock, where it is safe, and always keeps at least one
# valid predecessor.
psl_stream_keep <- function() getOption("pslr.stream_keep", 8L)

# What to say about a cache a newer pslr wrote.
psl_newer_format_message <- function() {
  sprintf(
    paste0(
      "A newer pslr wrote the cache in %s, in a format this version cannot ",
      "read. Update pslr to use that cache."
    ),
    psl_cache_dir()
  )
}

# Refuse to write over a newer format. Appending an old-format record on top of
# a newer one, or compacting it away, would undo what the newer pslr stored, so
# one such generation anywhere in a stream is enough (decisions.md D23).
psl_refuse_newer_format <- function(...) {
  for (read in list(...)) {
    if (length(psl_store_newer_generations(read))) {
      stop(psl_refresh_schema_error(psl_newer_format_message()))
    }
  }
  invisible(NULL)
}

# The same for a snapshot whose descriptor is in a newer format. An unknown
# checksum (`NA`, or NULL for no record) names no snapshot.
psl_refuse_newer_snapshot <- function(checksum) {
  if (psl_valid_sha256_ref(checksum) && psl_snapshot_is_newer(checksum)) {
    stop(psl_refresh_schema_error(psl_newer_format_message()))
  }
  invisible(NULL)
}

# The same for everything a refresh of this source is known to write to before
# it has downloaded anything: both streams, and the snapshot this source named
# last, which is what a repair download would replace.
psl_refuse_newer_cache <- function(request_url) {
  source <- psl_read_source_state(request_url)
  psl_refuse_newer_format(psl_read_selection(), source)
  psl_refuse_newer_snapshot(source$record$checksum)
}

# Append one generation and compact the stream behind it.
psl_publish_append <- function(dir, build, validate) {
  psl_refuse_newer_format(psl_store_read(dir, validate))
  path <- psl_store_append(dir, build, validate, guard = psl_lock_assert_owned)
  psl_store_compact(dir, keep = psl_stream_keep(), validate = validate)
  path
}

# ---------------------------------------------------------------------------
# Snapshot bytes and descriptor
# ---------------------------------------------------------------------------

# Move a staged file into the snapshot directory under a temporary name. A
# same-file-system rename is the fast path; a staged file on another file
# system (a plain `tempdir()` download) is copied instead.
psl_stage_into_snapshots <- function(from) {
  psl_dir_create_problem(psl_snapshot_dir())
  staged <- tempfile("tmp-", tmpdir = psl_snapshot_dir(), fileext = ".part")
  if (file.rename(from, staged)) {
    return(staged)
  }
  if (!file.copy(from, staged, overwrite = FALSE)) {
    stop(
      sprintf("Could not stage snapshot bytes from %s", from),
      call. = FALSE
    )
  }
  psl_unlink(from)
  staged
}

# Publish snapshot bytes, content-addressed and immutable.
#
# Bytes already published under the same checksum are authoritative: the staged
# copy is discarded rather than replacing them, so a published `.dat` is never
# rewritten and no reader ever sees it half-replaced. Returns the checksum
# identity of the published bytes.
psl_publish_snapshot_bytes <- function(path, checksum = NULL) {
  psl_lock_assert_held(psl_publish_lock_name, "Publishing snapshot bytes")
  if (!file.exists(path)) {
    stop(sprintf("Snapshot bytes not found: %s", path), call. = FALSE)
  }
  identity <- if (is.null(checksum)) {
    psl_source_checksum(path)
  } else {
    psl_checksum_id(checksum)
  }
  if (!psl_verify_checksum(path, identity)) {
    stop(errorCondition(
      sprintf("Staged bytes do not match %s.", identity),
      checksum = identity,
      class = "pslr_publication_error"
    ))
  }
  psl_refuse_newer_snapshot(identity)
  target <- psl_snapshot_bytes_path(identity)
  # Bytes already published under this identity are authoritative -- but only
  # while they still ARE those bytes. A file that fails its own checksum is
  # local corruption, not a published snapshot, and is exactly what a repair
  # download exists to replace; keeping it would leave the cache permanently
  # unusable after one bad sector.
  if (file.exists(target)) {
    if (psl_verify_checksum(target, identity)) {
      psl_unlink(path)
      return(identity)
    }
    psl_lock_assert_owned()
    psl_unlink(target)
    if (file.exists(target)) {
      stop(
        sprintf("Could not replace the damaged list at %s", target),
        call. = FALSE
      )
    }
  }
  staged <- psl_stage_into_snapshots(path)
  on.exit(psl_unlink(staged), add = TRUE)
  # Re-check under the lock: another holder may have published these exact
  # bytes while we staged them, and published bytes are never overwritten.
  if (!file.exists(target) && !file.rename(staged, target)) {
    stop(
      sprintf("Could not publish snapshot bytes to %s", target),
      call. = FALSE
    )
  }
  identity
}

# Publish the descriptor for already-published bytes.
#
# A descriptor that is already present and valid is kept, for two different
# reasons. Identity and byte provenance -- checksum, size, content date, commit,
# origin URL -- do not change, so rewriting them would be a no-op. The
# normalization fields (`parser`, `normalization_profile`, `unicode_version`,
# `validation_schema`) do change between sessions, and are deliberately NOT
# refreshed: they record the profile these bytes were first published under.
# `psl_snapshots()` surfaces that as `first_normalization_profile`; the profile
# a query actually runs under is reported by `psl_version()`, which reads the
# runtime normalizer. A damaged descriptor is replaced: these bytes were just
# downloaded and verified, so it can be written again. One in a newer format
# never is (decisions.md D23). Returns the descriptor record.
psl_publish_snapshot_descriptor <- function(
  checksum,
  ...,
  content_date = NA,
  commit = NA_character_,
  origin_url = NA_character_,
  first_retrieved_at = psl_now()
) {
  psl_check_empty_dots(...)
  psl_lock_assert_held(
    psl_publish_lock_name,
    "Publishing a snapshot descriptor"
  )
  identity <- psl_checksum_id(checksum)
  bytes <- psl_snapshot_bytes_path(identity)
  if (!file.exists(bytes)) {
    stop(errorCondition(
      sprintf(
        "Refusing to describe snapshot %s: its bytes are not published.",
        identity
      ),
      checksum = identity,
      integrity = "missing",
      class = "pslr_publication_error"
    ))
  }
  psl_refuse_newer_snapshot(identity)
  existing <- psl_read_snapshot_descriptor(identity)
  if (!is.null(existing) && psl_snapshot_size_matches(bytes, existing)) {
    return(existing)
  }
  record <- new_psl_snapshot_descriptor(
    checksum = identity,
    size = as.integer(file.size(bytes)),
    storage = "cache",
    path = basename(bytes),
    content_date = content_date,
    commit = commit,
    origin_url = origin_url,
    first_retrieved_at = psl_as_rfc3339(first_retrieved_at)
  )
  target <- psl_snapshot_descriptor_path(identity)
  tmp <- tempfile("tmp-", tmpdir = psl_snapshot_dir(), fileext = ".part")
  on.exit(psl_unlink(tmp), add = TRUE)
  psl_write_record(record, tmp)
  # What is still at `target` is damaged, or it would have been returned above.
  # The rename replaces it in one step.
  psl_lock_assert_owned()
  if (!file.rename(tmp, target)) {
    stop(
      sprintf("Could not publish snapshot descriptor to %s", target),
      call. = FALSE
    )
  }
  record
}

# Publish bytes and descriptor together: the whole content half of a commit,
# before any reference to it exists. Returns the descriptor record.
psl_publish_snapshot <- function(
  path,
  ...,
  checksum = NULL,
  content_date = NA,
  commit = NA_character_,
  origin_url = NA_character_,
  first_retrieved_at = psl_now()
) {
  psl_check_empty_dots(...)
  psl_publish_checkpoint("bytes")
  identity <- psl_publish_snapshot_bytes(path, checksum)
  psl_publish_checkpoint("descriptor")
  psl_publish_snapshot_descriptor(
    identity,
    content_date = content_date,
    commit = commit,
    origin_url = origin_url,
    first_retrieved_at = first_retrieved_at
  )
}

# ---------------------------------------------------------------------------
# References
# ---------------------------------------------------------------------------

# Append one source-state generation. `...` is forwarded to the constructor, so
# a misspelled field is rejected there rather than silently dropped. A non-`NA`
# `checksum` must already resolve to a published snapshot, unless the current
# record names it too: a failed attempt to repair that snapshot is recorded
# without a claim about it that was not already there.
psl_publish_source_state <- function(request_url, ...) {
  psl_lock_assert_held(psl_publish_lock_name, "Publishing source state")
  fields <- list(...)
  checksum <- fields$checksum
  held <- psl_read_source_state(request_url)$record$checksum
  named <- is.character(checksum) && length(checksum) == 1L && !is.na(checksum)
  if (named && !identical(checksum, held)) {
    psl_require_publishable(checksum, "source state")
  }
  psl_publish_checkpoint("source_state")
  psl_publish_append(
    psl_source_stream_dir(request_url),
    \(g) {
      do.call(
        new_psl_source_state,
        c(list(request_url = request_url, generation = g), fields)
      )
    },
    validate_psl_source_state
  )
}

# Append one cache-selection generation naming the snapshot `psl_use("cache")`
# resolves to. The referenced snapshot must already be published.
psl_publish_selection <- function(
  checksum,
  ...,
  request_url = NA_character_,
  selected_at = psl_now()
) {
  psl_check_empty_dots(...)
  psl_lock_assert_held(psl_publish_lock_name, "Publishing a cache selection")
  identity <- psl_require_publishable(checksum, "a cache selection")
  psl_publish_checkpoint("selection")
  psl_publish_append(
    psl_selection_stream_dir(),
    \(g) {
      new_psl_selection(
        identity,
        generation = g,
        request_url = request_url,
        selected_at = selected_at
      )
    },
    validate_psl_selection
  )
}

# The selection stream, as a store read result. Its `record` can be an older
# selection, so a caller that acts on it asks `psl_cache_selection()` instead.
psl_read_selection <- function() {
  psl_store_read(psl_selection_stream_dir(), validate_psl_selection)
}

# Which cached list is selected, and whether the record that says so can be
# trusted: `status` is `empty`, `ok`, `newer` or `damaged`, as
# `psl_store_trust()` defines them. Only `ok` names a list; an older selection
# behind a record that cannot be read is no answer. Every caller gets the
# answer here and decides only what to do about it. `checksum` still needs
# `psl_snapshot_integrity()`, because pruning and manual cache tampering both
# happen outside pslr's control.
psl_cache_selection <- function() {
  read <- psl_read_selection()
  status <- psl_store_trust(read)
  selected <- identical(status, "ok")
  list(
    status = status,
    checksum = if (selected) read$record$checksum else NA_character_,
    request_url = if (selected) read$record$request_url else NA_character_
  )
}

psl_read_source_state <- function(request_url) {
  psl_read_source_stream(psl_source_stream_dir(request_url))
}

# One source stream, by its folder. The folder is named after the source, so a
# record of another source in it is damage, not knowledge about this one.
psl_read_source_stream <- function(dir) {
  psl_store_read(dir, function(x) {
    validate_psl_source_state(x)
    if (!identical(psl_source_stream_name(x$request_url), basename(dir))) {
      stop("A source record is stored under another source.", call. = FALSE)
    }
  })
}

# Every source stream in the cache, each as its store read result: the record it
# holds, and the `status` that says whether that record is the newest one. A
# `sources` folder that cannot be listed reads as one corrupt stream.
#
# This finds and opens the streams, nothing more. What a stream whose newest
# record is damaged means is up to the caller, and the answers differ on
# purpose: `psl_status()` ignores it, because an older record confirms nothing;
# `psl_snapshots()` counts it, but not as current; and pruning then deletes
# nothing at all.
psl_read_source_streams <- function() {
  root <- psl_sources_dir()
  if (psl_dir_unreadable(root)) {
    return(list(psl_store_read(root)))
  }
  if (!dir.exists(root)) {
    return(list())
  }
  # A file where a stream's folder belongs is a damaged stream, no stray file.
  entries <- list.files(root, full.names = TRUE)
  streams <- dir.exists(entries) |
    grepl("^sha256-[0-9a-f]{64}$", basename(entries))
  lapply(entries[streams], psl_read_source_stream)
}

# ---------------------------------------------------------------------------
# Composite commit
# ---------------------------------------------------------------------------

# Publish one refreshed source in the referentially safe order.
#
# The caller holds the source lock across its network work and calls this for
# the short publication phase, which takes the publish lock -- source lock,
# then publish lock, the normative order. `path` names freshly downloaded and
# already validated bytes; pass `path = NULL` with a `checksum` to commit a
# `304` against a snapshot that is already published.
#
# `state` and `descriptor` are lists of constructor fields. `select = FALSE`
# commits source knowledge without repointing `psl_use("cache")`, which is what
# a refresh of a non-selected source does.
psl_publish_refresh <- function(
  request_url,
  ...,
  path = NULL,
  checksum = NULL,
  descriptor = list(),
  state = list(),
  select = TRUE
) {
  psl_check_empty_dots(...)
  psl_lock_assert_held(
    psl_source_lock_name(request_url),
    "Publishing a refresh"
  )
  psl_with_publish_lock({
    # Before anything is written: the last append of a commit would be refused
    # too late to leave the cache as it was.
    psl_refuse_newer_cache(request_url)
    identity <- if (is.null(path)) {
      psl_require_publishable(checksum, "a refresh")
    } else {
      do.call(
        psl_publish_snapshot,
        c(list(path = path, checksum = checksum), descriptor)
      )$checksum
    }
    source_path <- do.call(
      psl_publish_source_state,
      c(
        list(request_url = request_url),
        utils::modifyList(state, list(checksum = identity))
      )
    )
    selection_path <- if (select) {
      psl_publish_selection(identity, request_url = request_url)
    } else {
      NA_character_
    }
    # Last, so that the bytes of this refresh are no longer among them.
    psl_part_clean()
    list(
      checksum = identity,
      source_state = source_path,
      selection = selection_path
    )
  })
}
