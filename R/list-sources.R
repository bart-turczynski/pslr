# Where a list comes from: building a snapshot from the bundled list, the cache
# or a file (PRD s7.4, s8.3).
#
# Every function here only reads and builds. Activating a snapshot is
# `R/matcher.R`, and choosing one for the session is `psl_use()` in
# `R/refresh.R`; `psl_engine()` and `psl_diff()` use the same builders without
# activating anything.

# ---------------------------------------------------------------------------
# Reading a source file
# ---------------------------------------------------------------------------

# Validate, parse, and index a PSL source file under the runtime normalizer.
# Enforces the size ceiling, applies the lenient runtime duplicate policy (warn
# and deduplicate exact same-section duplicates; `foo.com` with `!foo.com` is
# fatal), and requires both official sections (PRD s7.4, s8.1). Returns the rule
# table with the checksum and size of the bytes it was parsed from. The file is
# read once, so all three describe one list even when the file is replaced
# meanwhile.
psl_load_source <- function(path, what = "list") {
  size <- file.size(path)
  if (is.na(size)) {
    stop(
      sprintf("%s source file not readable: %s", what, psl_redact_path(path)),
      call. = FALSE
    )
  }
  max_bytes <- psl_max_source_bytes()
  if (size > max_bytes) {
    stop(
      sprintf(
        "%s source is %.0f bytes, over the %.0f-byte maximum.",
        what,
        size,
        max_bytes
      ),
      call. = FALSE
    )
  }
  # Counted again while reading, because a file can hold more than its size
  # says, such as one that is still being written.
  bytes <- psl_read_bytes(path, max_bytes)
  if (length(bytes) > max_bytes) {
    stop(
      sprintf("%s source is over the %.0f-byte maximum.", what, max_bytes),
      call. = FALSE
    )
  }
  rules <- apply_duplicate_policy(parse_psl_bytes(bytes), mode = "lenient")
  if (!all(c("icann", "private") %in% rules$section)) {
    stop(
      sprintf(
        paste(
          "%s needs an ICANN and a PRIVATE section (official markers), each",
          "with at least one rule."
        ),
        what
      ),
      call. = FALSE
    )
  }
  list(
    rules = rules,
    checksum = psl_bytes_checksum(bytes),
    size = length(bytes)
  )
}

# ---------------------------------------------------------------------------
# The bundled list
# ---------------------------------------------------------------------------

# The bundled rules under the runtime normalizer. Used when the shipped index
# was canonicalized under a different normalization profile or Unicode version
# (PRD s8.3). The table holds the source text of every rule, and its grammar,
# sections and markers don't depend on the normalizer, so only the names are
# normalized again, all in one call. Parsing the `.dat` file gives the same
# table in over a second, and every session would pay that.
rebuild_bundled_rules <- function(rules = pslr_bundled$rules) {
  key <- psl_normalize_host(psl_strip_marker(rules$raw, rules$kind))
  if (anyNA(key)) {
    bad <- which(is.na(key))[1L]
    psl_abort_uncanonical(rules$raw[bad], rules$line[bad])
  }
  rules$canonical_rule <- psl_add_marker(key, rules$kind)
  rules$canonical_key <- key
  rules$labels <- lengths(strsplit(key, ".", fixed = TRUE)) +
    (rules$kind == "wildcard")
  psl_check_exception_depth(rules$kind, rules$labels, rules$line)
  apply_duplicate_policy(rules, mode = "lenient")
}

# Build the bundled snapshot descriptor. Compares the shipped index's
# normalization profile and Unicode version against the runtime normalizer; on
# any mismatch it rebuilds the index in memory from the rules' source text so an
# index canonicalized under one profile is never combined with hosts
# canonicalized under another (PRD s8.3). The shipped source identity (checksum,
# commit, size) is preserved; only the normalizer identifiers reflect runtime.
# Pure: builds and returns the snapshot without touching session state.
# @noRd
bundled_snapshot <- function() {
  rt <- runtime_normalizer_meta()
  bm <- pslr_bundled$meta
  profile_match <- identical(
    bm$normalization_profile,
    rt$normalization_profile
  )
  unicode_match <- identical(bm$unicode_version, rt$unicode_version)
  mismatch <- !profile_match || !unicode_match
  rules <- if (mismatch) rebuild_bundled_rules() else pslr_bundled$rules
  meta <- psl_meta(
    source = "bundled",
    url = bm$url,
    retrieved_at = bm$retrieved_at,
    list_date = bm$list_date,
    commit = bm$commit,
    size = bm$size,
    checksum = bm$checksum
  )
  new_psl_snapshot(rules, meta, rebuilt = mismatch)
}

# ---------------------------------------------------------------------------
# The cached list
# ---------------------------------------------------------------------------

# A bare psl_refresh() asks the official address and then selects that list, so
# as a repair it would replace a list from another address without a word.
psl_own_address_hint <-
  "If your list comes from another address, give psl_refresh() that address."

# Refuse a cache that cannot be trusted, naming the specific fault and the call
# that repairs it.
psl_cache_corrupt <- function(detail, repair = "psl_refresh(force = TRUE)") {
  stop(
    sprintf("PSL cache is corrupt: %s. Run %s. ", detail, repair),
    psl_own_address_hint,
    call. = FALSE
  )
}

# The current cache selection, or NULL when there is none. A selection record
# that cannot be read is an error: an older one behind it would silently bring
# back an older list.
psl_require_cache_selection <- function() {
  selection <- psl_cache_selection()
  if (identical(selection$status, "newer")) {
    stop(psl_newer_format_message(), call. = FALSE)
  }
  if (identical(selection$status, "damaged")) {
    psl_cache_corrupt(
      "the record of the selected list is damaged",
      repair = "psl_refresh()"
    )
  }
  if (is.na(selection$checksum)) NULL else selection
}

# A cached list as a snapshot. `rules` were read from the bytes `checksum`
# names, and the recorded path is where those bytes are published. Every cached
# list is built here, so that `psl_version()` says the same about one list
# however it was activated: `retrieved_at` is always the first download of these
# bytes, because the latest one depends on whether the server answers `304`.
psl_cached_list <- function(
  rules,
  checksum,
  ...,
  size,
  first_retrieved_at,
  request_url
) {
  psl_check_empty_dots(...)
  meta <- psl_meta(
    source = "cache",
    path = psl_snapshot_bytes_path(checksum),
    retrieved_at = first_retrieved_at,
    size = size,
    checksum = checksum
  )
  new_psl_snapshot(rules, meta, request_url = request_url)
}

# A published list, read from the cache. The caller found it intact, but another
# process can prune or replace it since, so what is read here is checked here.
psl_stored_list <- function(checksum, request_url) {
  path <- psl_snapshot_bytes_path(checksum)
  descriptor <- psl_read_snapshot_descriptor(checksum)
  if (is.null(descriptor)) {
    psl_cache_corrupt("snapshot metadata is unreadable")
  }
  loaded <- psl_load_source(path, "cache")
  if (!identical(loaded$checksum, checksum)) {
    psl_cache_corrupt("checksum mismatch")
  }
  psl_cached_list(
    loaded$rules,
    checksum,
    size = descriptor$size,
    first_retrieved_at = descriptor$first_retrieved_at,
    request_url = request_url
  )
}

# Build the snapshot the current cache selection names. Returns NULL when no
# selection exists; a selection that exists but does not resolve is corruption
# and is reported with remediation rather than skipped. Pure: reads local state
# and builds the snapshot without touching session state, so `psl_diff()` can
# resolve `"cache"` without activating it.
psl_selected_cache_snapshot <- function() {
  selection <- psl_require_cache_selection()
  if (is.null(selection)) {
    return(NULL)
  }
  checksum <- selection$checksum
  integrity <- psl_snapshot_integrity(checksum, verify = TRUE)
  if (!identical(integrity, "ok")) {
    if (psl_snapshot_is_newer(checksum)) {
      stop(psl_newer_format_message(), call. = FALSE)
    }
    psl_cache_corrupt(switch(
      integrity,
      missing = "source file is missing",
      checksum_mismatch = "checksum mismatch",
      "snapshot metadata is unreadable"
    ))
  }
  psl_stored_list(checksum, selection$request_url)
}

# The snapshot `psl_use("cache")` resolves to: the one the cache selection
# names. Errors -- with remediation -- when there is no selection, saying so
# when the reason is a cache only an older pslr could read. Pure, offline, and
# shared with `psl_diff()`.
# @noRd
cache_snapshot <- function() {
  selected <- psl_selected_cache_snapshot()
  if (!is.null(selected)) {
    return(selected)
  }
  old_cache <- psl_old_cache_message()
  if (!is.null(old_cache)) {
    stop(old_cache, call. = FALSE)
  }
  stop(
    "No validated PSL cache found. Run psl_refresh(activate = TRUE) ",
    "first, or use psl_use(\"bundled\").",
    call. = FALSE
  )
}

# ---------------------------------------------------------------------------
# A list from a file
# ---------------------------------------------------------------------------

# Build the snapshot descriptor for a custom PSL source file. Validates the
# path, loads and validates the source under the runtime normalizer, and pairs
# it with the path-source metadata. Pure: builds and returns the snapshot
# without touching session state; errors on a missing/NULL path exactly as
# `psl_use("path")` does today.
# @noRd
path_snapshot <- function(path) {
  bad_path <- is.null(path) ||
    !is.character(path) ||
    length(path) != 1L ||
    is.na(path)
  if (bad_path) {
    stop(
      "`path` must be a single file path when `source = \"path\"`.",
      call. = FALSE
    )
  }
  path <- as.vector(path)
  if (!psl_file_exists(path)) {
    stop(
      sprintf("PSL source file not found: %s", psl_redact_path(path)),
      call. = FALSE
    )
  }
  loaded <- psl_load_source(path, "custom path list")
  meta <- psl_meta(
    source = "path",
    path = normalizePath(path),
    size = loaded$size,
    checksum = loaded$checksum
  )
  new_psl_snapshot(loaded$rules, meta)
}
