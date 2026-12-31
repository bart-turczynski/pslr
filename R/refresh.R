# Refresh and list activation (PRD s7.4, s8.3, s9).
#
# `psl_use()` switches the active list between the bundled snapshot, the user
# cache, and a custom path; `psl_refresh()` performs the only network access in
# the package -- an explicit, validated, https-only download published into the
# user cache under an atomic commit protocol. Both validate fully before they
# change any session state, and a failure leaves the previous cache and active
# matcher usable.

# Documented maximum source size accepted before parsing (PRD s7.4). The real
# list is well under 1 MB; the ceiling guards against a pathological or wrong
# download without rejecting plausible upstream growth. Exposed as an option so
# tests can drive the size guard without a multi-megabyte fixture.
psl_max_source_bytes <- function() {
  getOption("pslr.max_bytes", 16777216L) # 16 MiB
}

# User cache directory. `tools::R_user_dir()` is an R-approved location, so
# writing here is allowed under `R CMD check --as-cran` (PRD s11.3). Tests point
# `pslr.cache_dir` at a temporary directory to stay hermetic.
psl_cache_dir <- function() {
  getOption("pslr.cache_dir", tools::R_user_dir("pslr", "cache"))
}

# The commit marker pslr 1.1.1 and earlier wrote. This version neither reads nor
# writes that cache format (decisions.md D22): the marker's presence only tells
# a user what happened to their old cache, and pruning removes it.
psl_old_cache_marker <- function() file.path(psl_cache_dir(), "current.rds")

# What to say when there is no cache selection but an older pslr left a cache
# here, or `NULL` when it did not. Only the marker's existence is checked: it is
# never opened, so whatever state it is in cannot matter.
psl_old_cache_message <- function() {
  if (!file.exists(psl_old_cache_marker())) {
    return(NULL)
  }
  sprintf(
    paste0(
      "An older pslr left a cache in %s that this version no longer reads. ",
      "Run psl_refresh() to download a current list."
    ),
    psl_cache_dir()
  )
}

# Source checksum with an algorithm prefix (PRD s7.4). SHA-256 is the only
# algorithm pslr records or verifies.
psl_source_checksum <- function(path) {
  paste0("sha256:", psl_sha256_file(path))
}

# The same for bytes already read.
psl_bytes_checksum <- function(bytes) {
  paste0("sha256:", digest::digest(bytes, algo = "sha256", serialize = FALSE))
}

# Do these bytes match a checksum? Bytes that cannot be read do not. `expected`
# is an identity the caller already validated, so a value that is not one is a
# caller bug, and errors rather than reading as a mismatch.
psl_verify_checksum <- function(path, expected) {
  identity <- psl_checksum_id(expected)
  found <- tryCatch(
    psl_source_checksum(path),
    error = \(e) NULL,
    warning = \(w) NULL
  )
  identical(found, identity)
}

# ---------------------------------------------------------------------------
# Conditional refresh (freshness v2)
# ---------------------------------------------------------------------------
#
# `psl_refresh()` is the composition point of the v2 freshness subsystem, and
# the order of its steps is the contract:
#
#   1. note what cleanup must spare, then hold the per-source lock through
#      the commit, including the network time, so that an older concurrent
#      response cannot overwrite newer state;
#   2. read the current source state;
#   3. run the transition machine, which decides the outcome and validates any
#      response body before it is referenced;
#   4. build the complete candidate engine when `activate = TRUE`, BEFORE the
#      persistence commit;
#   5. commit under the publish lock (source lock, then publish lock, always);
#   6. activate with one non-failing assignment;
#   7. delete old lists that nothing refers to, which can neither fail nor
#      delay the refresh (`psl_prune_after_refresh()`);
#   8. return one `psl_refresh_result`, invisibly.
#
# A failure records only a coarse attempt -- no freshness timestamp, checksum,
# or selection moves -- and re-signals the classed error, so no failure ever
# returns a success-shaped answer.

# The canonical endpoint. v2 keeps it a documented literal default owned by an
# internal constant rather than a public accessor.
psl_official_url <- "https://publicsuffix.org/list/public_suffix_list.dat"

# The current source-state record, or NULL when this source has never been
# refreshed (or its whole stream is unreadable, which is the same thing for a
# freshness claim: nothing local can be trusted to confirm anything). An older
# record behind damage still names bytes and a validator worth sending, but its
# courtesy window says nothing: skipping on it would select its older list.
psl_current_source_state <- function(request_url) {
  read <- psl_read_source_state(request_url)
  state <- read$record
  if (!is.null(state) && !identical(psl_store_trust(read), "ok")) {
    state$next_check_at <- NA_character_
  }
  state
}

# Where a response body is staged: inside the cache directory, so publication
# can move it into `snapshots/` with a same-file-system rename. The caller owns
# the path and unlinks it on every exit; a body becomes a snapshot only after
# full validation.
psl_refresh_destfile <- function() {
  psl_dir_create_problem(psl_cache_dir())
  tempfile("pslr-body-", tmpdir = psl_cache_dir(), fileext = ".part")
}

# Record one failed attempt against a source: `last_attempt_at` and the coarse
# `last_result` category advance, and every freshness field is carried forward
# byte for byte. Best effort by construction -- if the publish lock is busy or
# the append itself fails, the original refresh error is still what the caller
# sees, because a diagnostic write must never mask the fault it describes. A
# cache a newer pslr wrote is not written to at all, diagnostics included.
psl_record_failed_attempt <- function(request_url, state, cnd, now) {
  if (inherits(cnd, "pslr_refresh_schema_error")) {
    return(invisible(NULL))
  }
  tryCatch(
    psl_with_publish_lock(
      do.call(
        psl_publish_source_state,
        c(
          list(request_url = request_url),
          psl_refresh_failure_state(state, cnd, now)
        )
      ),
      on_busy = "null"
    ),
    error = \(e) NULL
  )
  invisible(NULL)
}

# Build the COMPLETE candidate engine for a plan, before anything is committed.
# Everything that can fail -- reading, parsing, validating, and compiling the
# matcher -- happens here, so the post-commit activation is a single assignment
# that cannot fail. Accepting a download already parsed it. A skip or a `304`
# parsed nothing yet, so the stored list is read.
psl_refresh_engine <- function(plan) {
  new_psl_engine(
    if (is.null(plan$rules)) {
      psl_stored_list(plan$checksum, plan$request_url)
    } else {
      psl_cached_list(
        plan$rules,
        plan$checksum,
        size = as.integer(file.size(plan$path)),
        first_retrieved_at = plan$descriptor$first_retrieved_at,
        request_url = plan$request_url
      )
    }
  )
}

# The same, with a list that cannot be read or parsed as a classed error. Fresh
# bytes were parsed when they were accepted, so this is a cached list that an
# older pslr accepted and this one does not. The parser's own message can quote
# the list, so it stays out, as it does for a response body.
psl_refresh_engine_classed <- function(plan) {
  psl_warn_after(tryCatch(
    psl_refresh_engine(plan),
    error = function(cnd) {
      stop(psl_refresh_validation_error(
        paste(
          "Refresh failed: this pslr cannot use the cached list of this",
          "source. If the cache selects that list, psl_use(\"cache\") says why."
        ),
        request_url = plan$request_url
      ))
    }
  ))
}

# Commit one plan. A skip observed nothing, so it appends no source-state
# generation -- but it still appends a cache selection, because every
# successful outcome makes the refreshed source the cache choice.
psl_commit_plan <- function(request_url, plan) {
  if (!plan$publish_state) {
    if (plan$select) {
      psl_with_publish_lock(
        psl_publish_selection(plan$checksum, request_url = request_url)
      )
    }
    return(invisible(plan$checksum))
  }
  psl_publish_refresh(
    request_url,
    # Whether these bytes are published already is looked at under the publish
    # lock. Until then, a prune in another session can remove them.
    path = if (is.na(plan$path)) NULL else plan$path,
    checksum = plan$checksum,
    descriptor = plan$descriptor,
    state = plan$state,
    select = plan$select
  )
  invisible(plan$checksum)
}

# Commit one plan, reporting any failure to save as the classed error
# `psl_refresh()` promises. Both conditions that already say what happened pass
# through. The conversion has to be out here, after the publish lock is
# released: the attempt is recorded when the new error is signaled, and that
# takes the same lock.
psl_commit_plan_classed <- function(request_url, plan) {
  tryCatch(
    psl_commit_plan(request_url, plan),
    error = function(cnd) {
      if (inherits(cnd, c("pslr_refresh_error", "pslr_lock_busy"))) {
        stop(cnd)
      }
      stop(psl_refresh_publication_error(sprintf(
        "Refresh failed: the list could not be saved. %s",
        conditionMessage(cnd)
      )))
    }
  )
}

# Turn a committed plan into the single public success value. `snapshot` is the
# descriptor of the list as published.
psl_refresh_result_of <- function(plan, activated, snapshot) {
  new_psl_refresh_result(
    outcome = plan$outcome,
    request_url = plan$request_url,
    checksum = plan$checksum,
    effective_url = plan$effective_url,
    http_status = plan$http_status,
    checked_at = plan$checked_at,
    previous_checksum = plan$previous_checksum,
    activated = activated,
    validator = plan$validator,
    bytes_downloaded = plan$bytes_downloaded,
    snapshot = snapshot
  )
}

# One refresh, from the transition decision through commit and activation. The
# caller holds the source lock around this for its whole duration.
psl_refresh_commit <- function(
  request_url,
  state,
  ...,
  now,
  force,
  activate,
  keep,
  before
) {
  psl_check_empty_dots(...)
  destfile <- psl_refresh_destfile()
  on.exit(psl_unlink(destfile), add = TRUE)
  plan <- psl_refresh_transition(
    request_url,
    destfile,
    state = state,
    now = now,
    force = force
  )
  engine <- if (activate) psl_refresh_engine_classed(plan) else NULL
  # The commit can repair damage that appeared during the download.
  before <- psl_prune_before_refresh(keep, before)
  psl_commit_plan_classed(request_url, plan)
  published <- psl_read_snapshot_descriptor(plan$checksum)
  if (!is.null(engine)) {
    # The commit keeps the descriptor of a list that was downloaded before, by
    # this or another process, so only now is the first download known.
    if (!is.null(published)) {
      engine$snapshot$meta$retrieved_at <- published$first_retrieved_at
    }
    psl_activate_engine(engine)
  }
  # After the activation, which decides what this session uses.
  psl_prune_after_refresh(keep, before, plan$checksum)
  psl_refresh_result_of(plan, activate, published)
}

# Everything that happens while the source lock is held.
psl_refresh_locked <- function(
  request_url,
  ...,
  now,
  force,
  activate,
  keep,
  before
) {
  psl_check_empty_dots(...)
  psl_refuse_newer_cache(request_url)
  state <- psl_current_source_state(request_url)
  # Asked together with reading `state`. Over a damaged stream `state` is an
  # older record at best, and recording a failure would carry it forward and
  # make it the current one.
  damaged <- identical(
    psl_store_trust(psl_read_source_state(request_url)),
    "damaged"
  )
  withCallingHandlers(
    psl_refresh_commit(
      request_url,
      state,
      now = now,
      force = force,
      activate = activate,
      keep = keep,
      before = before
    ),
    pslr_refresh_error = function(cnd) {
      if (!damaged) {
        psl_record_failed_attempt(request_url, state, cnd, now)
      }
    }
  )
}

# Dots guard for the public refresh entry point. The shared
# `psl_check_empty_dots()` answers a stale positional call with "unnamed", which
# tells the caller nothing -- and the caller most likely to land here is an
# existing one, because the previously released signature was
# `(url, force, activate)` and their positional flag has just stopped working.
# So name both flags and show the fix; a misspelled named argument still reports
# the name that was not recognized.
psl_check_refresh_dots <- function(...) {
  if (!...length()) {
    return(invisible(NULL))
  }
  # The name of an unnamed argument is NA on R 4.1.0, and "" or no name later.
  named <- ...names()
  unknown <- named[!is.na(named) & nzchar(named)]
  detail <- if (length(unknown)) {
    sprintf("`psl_refresh()` got unknown argument(s): %s.", toString(unknown))
  } else {
    "`psl_refresh()` takes only `url` positionally."
  }
  stop(
    detail,
    " Name `activate` and `force`, as in psl_refresh(url, activate = TRUE)",
    " or psl_refresh(url, force = TRUE).",
    call. = FALSE
  )
}

#' Refresh the cached Public Suffix List from upstream
#'
#' Revalidates the Public Suffix List against its source and publishes any
#' changed bytes into the user cache. It then deletes old lists from that
#' cache; see `keep`. This is the only function in the package that accesses the
#' network, and only when you call it explicitly. It needs the \pkg{curl}
#' package, which pslr does not install: `install.packages("curl")`.
#'
#' @param url Absolute `https` URL of the list source. Defaults to the official
#'   list. URLs with another scheme, embedded credentials, a query string, or a
#'   fragment are rejected, and a redirect that leaves `https` or the original
#'   origin is refused.
#' @param ... These dots are for future extensions and must be empty. They also
#'   make `activate`, `force` and `keep` named-only. The two flags are easy to
#'   confuse -- both logical, both about doing more than a bare check -- so
#'   `psl_refresh(url, TRUE)` is unreadable whichever order it means. Naming
#'   them makes every call self-documenting, and the old positional form is now
#'   a clear error instead of a silent change of meaning.
#' @param activate When `TRUE`, the snapshot the source now points at becomes
#'   the active list for the session, exactly as [psl_use()] would activate it
#'   -- after *every* successful outcome, including a skip and a `304`. When
#'   `FALSE` (default), the cache is updated but the active list is unchanged.
#' @param force When `FALSE` (default), a check whose courtesy window has not
#'   elapsed makes no request at all, respecting upstream download guidance.
#'   `TRUE` bypasses that local window only; the request it then makes still
#'   carries a validator when one is available.
#' @param keep How many older lists to keep after a successful refresh, as a
#'   single non-negative whole number. The default keeps the 10 most recently
#'   downloaded lists that nothing refers to. Use `Inf` to keep every list.
#'   A list downloaded more than once counts from its first download.
#'
#' @details
#' A refresh has exactly four successful outcomes:
#'
#' \describe{
#'   \item{`skipped_recently`}{No request: the last successful check is still
#'     inside its courtesy window (at least 24 hours).}
#'   \item{`not_modified`}{One conditional request answered `304`; the local
#'     bytes were verified and remain current.}
#'   \item{`downloaded_unchanged`}{One `200` whose validated bytes hash to the
#'     snapshot already held, so no new snapshot is created.}
#'   \item{`updated`}{One `200` whose validated bytes are a new snapshot.}
#' }
#'
#' Downloaded bytes are fully validated -- size ceiling, UTF-8, official section
#' markers, rule grammar, and canonicalization of every rule -- before anything
#' references them, and exact same-section duplicates warn once and are
#' deduplicated. Publication is append-only: snapshot bytes and their descriptor
#' are written before any reference to them, so an interrupted refresh never
#' exposes a dangling reference. Refreshes of one source are serialized across
#' processes: a second one waits up to 10 seconds for the first, then goes on.
#' If the first is still running, it makes no request and signals a
#' `pslr_refresh_busy` error. So does a refresh that was suspended for so long,
#' more than 15 minutes, that another process has taken over; it saves nothing
#' more. A failed refresh records only a coarse attempt and
#' leaves the selected snapshot and the active matcher untouched.
#' A refused address is a `pslr_refresh_url_policy_error`, and a list that
#' cannot be saved a `pslr_refresh_publication_error`.
#'
#' Every successful outcome, including a skip, can delete old lists. The list
#' of this refresh always stays. So does every list selected, active in this
#' session or named by a source at the start, just before publication or at
#' cleanup. Another R session can keep using rules it already has in memory.
#'
#' Cleanup skips deletion if the cache is busy, a folder cannot be listed or
#' there is a symbolic link below the cache folder. A newer record format or
#' a damaged current record also stops deletion, even if this refresh repairs
#' the record. A valid newer record can replace a damaged one. Only complete
#' lists with a known age and matching checksum can be deleted.
#'
#' Cleanup problems leave the refresh successful and produce no message.
#' [psl_cache_prune()] warns when a damaged record of a source or the selected
#' list prevents it from deleting lists.
#'
#' If a newer version of pslr has written the records of this source or of the
#' selected list in a format this version cannot read, no request is made,
#' nothing in the cache changes, and the error (class
#' `pslr_refresh_schema_error`) says to update pslr.
#'
#' @return Invisibly, a `psl_refresh_result` with stable fields `outcome`,
#'   `request_url`, `effective_url`, `http_status`, `checked_at`,
#'   `previous_checksum`, `checksum`, `activated`, `validator`,
#'   `bytes_downloaded`, and `snapshot`. Operational failures signal a classed
#'   error rooted at `pslr_refresh_error` instead.
#' @seealso [psl_use()], [psl_version()], [psl_cache_prune()]
#' @examples
#' if (interactive()) {
#'   psl_refresh()
#'   psl_refresh(force = TRUE, activate = TRUE)
#'   psl_refresh(keep = Inf) # delete no older list
#' }
#' @export
psl_refresh <- function(
  url = "https://publicsuffix.org/list/public_suffix_list.dat",
  ...,
  activate = FALSE,
  force = FALSE,
  keep = 10L
) {
  psl_check_refresh_dots(...)
  psl_check_flag(activate, "activate")
  psl_check_flag(force, "force")
  psl_validate_keep(keep)
  request_url <- psl_normalize_source_url(url)
  # Checked again under the source lock. Here it comes before the lock, which
  # is a folder in the cache, so that not even that changes.
  psl_refuse_newer_cache(request_url)
  # Another refresh may replace a selection while we wait for the source
  # lock or download the list. Take this reading now, outside the lazy call.
  before <- psl_prune_before_refresh(keep)
  # One clock read per public call; every persisted timestamp derives from it.
  now <- psl_now()
  result <- psl_refresh_with_busy(psl_with_source_lock(
    request_url,
    psl_refresh_locked(
      request_url,
      now = now,
      force = force,
      activate = activate,
      keep = keep,
      before = before
    )
  ))
  invisible(result)
}

psl_activate_cache <- function() {
  psl_activate_snapshot(cache_snapshot())
  invisible(psl_version())
}

psl_activate_path <- function(path) {
  psl_activate_snapshot(path_snapshot(path))
  invisible(psl_version())
}

#' Choose the active Public Suffix List for this session
#'
#' Switches the list backing every query in the current R session. The change is
#' session-only and is validated before any session state changes; a failure
#' leaves the previously active list usable. A successful switch invalidates the
#' match-result cache.
#'
#' @param source Where to load the list from: `"bundled"` (the pinned package
#'   snapshot), `"cache"` (the latest successfully validated snapshot from
#'   [psl_refresh()]), or `"path"` (a custom file).
#' @param path For `source = "path"`, a single readable PSL-format UTF-8 file
#'   containing one complete ICANN section and one complete PRIVATE section,
#'   using official markers. Must be `NULL` for any other source.
#'
#' @details
#' A custom path is held to the same runtime duplicate policy as
#' [psl_refresh()]: exact same-section duplicates warn once and are
#' deduplicated, while a name and its own exception (`example.com` and
#' `!example.com`) in one section are fatal. A wildcard may stand beside either
#' of them: `*.example.com` is about the names below `example.com`.
#' Where two exception rules match a host, the longer one prevails.
#'
#' Cache and custom-path sources are read in source form and indexed under the
#' runtime normalizer; they never reuse the bundled generated index.
#'
#' `"cache"` is an error when there is no cached list, when its files or the
#' record of the selected list are damaged, or when only pslr 1.1.1 or earlier,
#' or a newer pslr, wrote the cache. The message says what to run.
#'
#' @return Invisibly, the [psl_version()] row for the newly active list.
#' @seealso [psl_refresh()], [psl_version()], [psl_rules()]
#' @examples
#' psl_use("bundled")
#' if (interactive()) {
#'   psl_use("cache")
#'   psl_use("path", path = "my_list.dat")
#' }
#' @export
psl_use <- function(source = "bundled", path = NULL) {
  source <- check_choice(source, c("bundled", "cache", "path"), "source")
  if (!identical(source, "path") && !is.null(path)) {
    stop("`path` is only used when `source = \"path\"`.", call. = FALSE)
  }

  if (identical(source, "bundled")) {
    activate_bundled()
    return(invisible(psl_version()))
  }

  if (identical(source, "cache")) {
    return(psl_activate_cache())
  }

  # The remaining source is "path".
  psl_activate_path(path)
}
