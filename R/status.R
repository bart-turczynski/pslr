# Offline freshness status (freshness v2).
#
# `psl_status()` is the read-only half of the freshness subsystem. It reports
# the strongest claim LOCAL EVIDENCE supports about one snapshot, and it does
# so without a network request and without a write.
#
# Three rules shape everything below.
#
#   1. ELAPSED TIME IS NOT AN UPDATE. `update_available` means a successful
#      prior check found a NEWER list at the source. Age alone is only ever
#      `check_due`, which is offline advice. The print method is held to the
#      same standard: it never turns an age into "outdated".
#   2. UNPROVABLE STATE IS `unknown`, NOT AN ERROR. A corrupt selection, an
#      unreadable source stream, bytes that no longer match their checksum, an
#      ambiguous association, or a backwards clock all degrade to `unknown`
#      with remediation, so a usable active engine stays inspectable.
#   3. ONE CLOCK READ PER CALL, threaded through every comparison, and
#      injectable so the whole state machine is testable offline.

# ---------------------------------------------------------------------------
# Return schema
# ---------------------------------------------------------------------------

# The stable column contract: name, order, and storage type. `"time"` columns
# are POSIXct in UTC. Owned in one place so construction and validation of the
# one-row result can never drift apart.
psl_status_columns <- c(
  state = "character",
  snapshot = "character",
  source_kind = "character",
  request_url = "character",
  checksum = "character",
  source_checksum = "character",
  content_date = "time",
  retrieved_at = "time",
  checked_at = "time",
  next_check_at = "time",
  snapshot_age_days = "double",
  check_age_days = "double",
  check_due = "logical",
  message = "character"
)

# One column's value, coerced to its declared storage type. An absent field is
# a typed `NA`, never a dropped column.
psl_status_value <- function(value, type) {
  if (is.null(value)) {
    value <- NA
  }
  switch(
    type,
    character = as.character(value),
    double = as.numeric(value),
    logical = as.logical(value),
    time = psl_as_time(value)
  )
}

# Assemble the one-row result from a flat list of resolved fields.
new_psl_status <- function(fields) {
  cols <- Map(
    function(name, type) psl_status_value(fields[[name]], type),
    names(psl_status_columns),
    psl_status_columns
  )
  structure(
    data.frame(cols, stringsAsFactors = FALSE, row.names = NULL),
    class = c("psl_status", "data.frame")
  )
}

# ---------------------------------------------------------------------------
# Remediation messages
# ---------------------------------------------------------------------------

psl_status_corrupt_message <- function(what) {
  sprintf(
    paste0(
      "pslr could not read %s in %s, so no freshness claim can be made. ",
      "Run psl_refresh(force = TRUE) to rebuild it. %s"
    ),
    what,
    psl_cache_dir(),
    psl_own_address_hint
  )
}

# Why a stream that is neither empty nor readable is no evidence. `status` is
# its `psl_store_trust()`; `what` names the damaged record.
psl_status_distrust_message <- function(status, what) {
  if (identical(status, "newer")) {
    psl_newer_format_message()
  } else {
    psl_status_corrupt_message(what)
  }
}

psl_status_integrity_message <- function(integrity) {
  sprintf(
    paste0(
      "The selected cache snapshot cannot be trusted because %s. ",
      "Run psl_refresh(force = TRUE) to republish it. %s"
    ),
    switch(
      integrity,
      missing = "its bytes or descriptor are not published",
      checksum_mismatch = "its bytes no longer match their checksum",
      unknown_schema = "its descriptor is unreadable or unsupported",
      integrity
    ),
    psl_own_address_hint
  )
}

psl_status_ambiguous_message <- function() {
  paste(
    "More than one source records these exact bytes, so no single source",
    "claim applies. Run psl_refresh() against the source you rely on."
  )
}

psl_status_skew_message <- function(request_url) {
  sprintf(
    paste(
      "The local clock is behind the last recorded check, so the age of that",
      "check is unknown. Correct the clock, then run %s."
    ),
    psl_refresh_advice(request_url, "force = TRUE")
  )
}

psl_status_missing_message <- function() {
  paste(
    "No Public Suffix List snapshot has been cached yet.",
    "Run psl_refresh(activate = TRUE) to download one."
  )
}

# ---------------------------------------------------------------------------
# The inspected snapshot
# ---------------------------------------------------------------------------

# Everything the inspected snapshot itself contributes. `request_url` is the
# address a cached snapshot was downloaded from, when that is known. `state` is
# `NA` unless inspection already decided the answer (`missing` or `unknown`), in
# which case no source is consulted at all.
psl_status_snapshot_fields <- function(
  kind,
  checksum,
  ...,
  content_date = NA,
  retrieved_at = NA,
  request_url = NA_character_,
  state = NA_character_,
  message = NA_character_
) {
  psl_check_empty_dots(...)
  list(
    kind = kind,
    checksum = checksum,
    content_date = content_date,
    retrieved_at = retrieved_at,
    request_url = request_url,
    state = state,
    message = message
  )
}

psl_status_inspect <- function(selector) {
  switch(
    selector,
    active = psl_status_inspect_active(),
    cache = psl_status_inspect_cache(),
    bundled = psl_status_inspect_bundled()
  )
}

# The installed snapshot. Read from the shipped metadata rather than through
# `bundled_snapshot()`, so inspection never builds a rule table.
psl_status_inspect_bundled <- function() {
  meta <- pslr_bundled$meta
  psl_status_snapshot_fields(
    "bundled",
    meta$checksum,
    content_date = psl_parse_list_date(meta$list_date),
    retrieved_at = psl_parse_list_date(meta$retrieved_at)
  )
}

# The default engine's snapshot. Reading it lazily initializes the bundled
# engine in this process, which is memory only -- no file is written.
psl_status_inspect_active <- function() {
  snapshot <- psl_default_engine()$snapshot
  meta <- snapshot$meta
  if (identical(meta$source, "bundled")) {
    return(psl_status_inspect_bundled())
  }
  if (identical(meta$source, "path")) {
    return(psl_status_snapshot_fields("path", meta$checksum))
  }
  psl_status_cache_snapshot(
    meta$checksum,
    snapshot$request_url,
    fallback = meta$retrieved_at
  )
}

# Provenance of one cached snapshot, from its published descriptor. The active
# snapshot can outlive its descriptor -- another process may have pruned it --
# so the retrieval time the engine recorded is the fallback.
psl_status_cache_snapshot <- function(
  checksum,
  request_url,
  fallback = NA_character_
) {
  descriptor <- psl_read_snapshot_descriptor(checksum)
  if (is.null(descriptor)) {
    return(psl_status_snapshot_fields(
      "cache",
      checksum,
      retrieved_at = psl_parse_list_date(fallback),
      request_url = request_url
    ))
  }
  psl_status_snapshot_fields(
    "cache",
    checksum,
    content_date = psl_as_time(psl_snapshot_provenance(checksum)$content_date),
    retrieved_at = psl_as_time(descriptor$first_retrieved_at),
    request_url = request_url
  )
}

# The snapshot `psl_use("cache")` would resolve to. The selection stream is the
# requested state here, so a stream that cannot be read is `unknown` rather
# than something to route around.
psl_status_inspect_cache <- function() {
  selection <- psl_cache_selection()
  if (identical(selection$status, "empty")) {
    return(psl_status_inspect_missing())
  }
  if (!identical(selection$status, "ok")) {
    return(psl_status_snapshot_fields(
      "cache",
      NA_character_,
      state = "unknown",
      message = psl_status_distrust_message(
        selection$status,
        "the cache selection record"
      )
    ))
  }
  checksum <- selection$checksum
  integrity <- psl_snapshot_integrity(checksum, verify = TRUE)
  if (!identical(integrity, "ok")) {
    return(psl_status_snapshot_fields(
      "cache",
      checksum,
      state = "unknown",
      message = if (psl_snapshot_is_newer(checksum)) {
        psl_newer_format_message()
      } else {
        psl_status_integrity_message(integrity)
      }
    ))
  }
  psl_status_cache_snapshot(checksum, selection$request_url)
}

# No cache selection exists. A cache an older pslr left behind is no selection
# either, but it is why there is none, so the message names it.
psl_status_inspect_missing <- function() {
  old_cache <- psl_old_cache_message()
  psl_status_snapshot_fields(
    "missing",
    NA_character_,
    state = "missing",
    message = if (is.null(old_cache)) {
      psl_status_missing_message()
    } else {
      old_cache
    }
  )
}

# ---------------------------------------------------------------------------
# Source association
# ---------------------------------------------------------------------------

# The canonical refresh source for the bundled bytes -- claimed only when build
# provenance states that those bytes correspond to it.
#
# The build records two source-identity fields separately. `url` is the
# immutable raw-commit origin, which pins WHICH bytes shipped but names no
# refresh endpoint. `canonical_url` is the association this helper needs: it
# states those bytes CAME FROM the canonical source. It asserts nothing about
# byte-equality with what that endpoint serves now -- there is no validator and
# no `checked_at` for a bundled snapshot, so the strongest claim available
# stays `never_checked` and the first refresh is unconditional.
#
# A snapshot built before the field existed carries no association at all, and
# is left `untracked` rather than attributed to a source the build never named.
psl_bundled_source_url <- function() {
  if (identical(pslr_bundled$meta$canonical_url, psl_official_url)) {
    psl_official_url
  } else {
    NA_character_
  }
}

# The source half of the answer: which source the claim is made against, and
# that source's current record. `state` is `NA` unless association or the
# stream itself is unprovable.
psl_status_source_result <- function(
  request_url = NA_character_,
  ...,
  record = NULL,
  state = NA_character_,
  message = NA_character_
) {
  psl_check_empty_dots(...)
  list(
    request_url = request_url,
    record = record,
    state = state,
    message = message
  )
}

# Read one source's current state. A stream that cannot be read at its newest
# generation is `unknown`: an older record must never pass as confirmation.
psl_status_read_source <- function(request_url) {
  if (is.na(request_url)) {
    return(psl_status_source_result())
  }
  read <- psl_read_source_state(request_url)
  trust <- psl_store_trust(read)
  if (!trust %in% c("empty", "ok")) {
    return(psl_status_source_result(
      request_url,
      state = "unknown",
      message = psl_status_distrust_message(trust, "the source record")
    ))
  }
  psl_status_source_result(request_url, record = read$record)
}

psl_status_source <- function(inspected) {
  if (!is.na(inspected$state)) {
    return(psl_status_source_result())
  }
  switch(
    inspected$kind,
    bundled = psl_status_read_source(psl_bundled_source_url()),
    cache = psl_status_cache_source(inspected),
    psl_status_source_result()
  )
}

# Sources whose current record names exactly these bytes. Used only when the
# selection carries no source, so a remotely derived snapshot still resolves. A
# stream whose newest record cannot be read names nothing here.
psl_status_source_scan <- function(checksum) {
  named <- Filter(
    \(read) {
      identical(read$status, "ok") && identical(read$record$checksum, checksum)
    },
    psl_read_source_streams()
  )
  unique(vapply(named, \(read) read$record$request_url, character(1L)))
}

# Associate cached bytes with a source, in normative order: the address they
# were downloaded from, then the unique source that records these exact bytes.
# Several sources recording the same bytes is ambiguous, and ambiguity is
# `unknown`. For the active list the address is the one it was activated with:
# the cache selection can meanwhile name another source.
psl_status_cache_source <- function(inspected) {
  if (!is.na(inspected$request_url)) {
    return(psl_status_read_source(inspected$request_url))
  }
  matches <- psl_status_source_scan(inspected$checksum)
  if (length(matches) > 1L) {
    return(psl_status_source_result(
      state = "unknown",
      message = psl_status_ambiguous_message()
    ))
  }
  if (length(matches) == 1L) {
    return(psl_status_read_source(matches))
  }
  psl_status_source_result()
}

# ---------------------------------------------------------------------------
# State precedence
# ---------------------------------------------------------------------------

# The freshness claim for a snapshot that IS associated with a source. Order
# here is the normative precedence: unknown, then update_available, then
# never_checked, then check_due, then confirmed_current.
psl_status_claim <- function(inspected, source, now, interval) {
  record <- source$record
  fields <- list(request_url = source$request_url)
  if (is.null(record) || is.na(psl_as_time(record$checked_at))) {
    return(c(
      fields,
      list(
        source_checksum = record$checksum,
        checked_at = record$checked_at,
        next_check_at = record$next_check_at,
        state = "never_checked"
      )
    ))
  }
  fields$source_checksum <- record$checksum
  fields$checked_at <- psl_as_time(record$checked_at)
  fields$next_check_at <- psl_as_time(record$next_check_at)
  fields$check_age_days <- psl_elapsed_days(record$checked_at, now)
  fields$check_due <- psl_check_due(record$checked_at, now, interval)
  if (is.na(fields$check_age_days) || is.na(fields$check_due)) {
    return(c(
      fields,
      list(
        state = "unknown",
        message = psl_status_skew_message(source$request_url)
      )
    ))
  }
  if (is.na(fields$source_checksum)) {
    return(c(
      fields,
      list(
        state = "unknown",
        message = psl_status_corrupt_message("the source record")
      )
    ))
  }
  c(fields, psl_status_confirmed(inspected, fields))
}

# The states that a readable, unskewed source record can produce, with the
# message `unknown` needs.
psl_status_confirmed <- function(inspected, fields) {
  observed <- fields$source_checksum
  relation <- psl_status_compare(inspected, observed)
  if (identical(relation, "unknown")) {
    return(list(
      state = "unknown",
      message = if (psl_snapshot_is_newer(observed)) {
        psl_newer_format_message()
      } else {
        psl_status_corrupt_message("the last downloaded list")
      }
    ))
  }
  list(
    state = switch(
      relation,
      newer = "update_available",
      # The check saw a list from before this one, so it confirmed nothing.
      older = "never_checked",
      same = if (isTRUE(fields$check_due)) "check_due" else "confirmed_current"
    )
  )
}

# How the list last observed at a source relates to the inspected one: `same`,
# `newer`, `older`, or `unknown` when its stored copy cannot be trusted, since
# an update is on offer only if it can be used. Lists downloaded from one
# address are told apart by checksum alone, and what the address served last is
# the newer one.
psl_status_compare <- function(inspected, observed) {
  if (identical(observed, inspected$checksum)) {
    return("same")
  }
  if (!psl_snapshot_verified(observed)) {
    return("unknown")
  }
  if (identical(inspected$kind, "bundled")) {
    return(psl_status_compare_bundled(observed))
  }
  "newer"
}

# The bundled list comes from the upstream repository and the official address
# adds two lines to it, so their checksums never match. It is the same list when
# those lines name the same commit, or when nothing but those lines differs: the
# address names the newest commit of the whole repository, which need not be the
# one that last changed the list. Otherwise their date says whether the download
# is from before the bundled list. Without them only the checksums are left, and
# those differ.
psl_status_compare_bundled <- function(observed) {
  meta <- pslr_bundled$meta
  seen <- psl_snapshot_provenance(observed)
  named <- !is.na(seen$commit) && identical(seen$commit, meta$commit)
  if (named || psl_is_bundled_text(observed)) {
    return("same")
  }
  earlier <- psl_as_time(seen$content_date) <
    psl_parse_list_date(meta$list_date)
  if (isTRUE(earlier)) "older" else "newer"
}

# Is this snapshot the bundled list, apart from the lines the official address
# adds and the blank line they come with?
psl_is_bundled_text <- function(checksum) {
  text <- function(path) {
    lines <- psl_read_lines(path)
    added <- grepl("^// (VERSION|COMMIT): ", lines, useBytes = TRUE)
    lines[!added & nzchar(lines, keepNA = FALSE)]
  }
  tryCatch(
    identical(
      text(psl_snapshot_bytes_path(checksum)),
      text(psl_snapshots_bundled_path())
    ),
    error = \(e) FALSE,
    warning = \(w) FALSE
  )
}

# Combine the snapshot half and the source half into the resolved row fields.
psl_status_resolve <- function(inspected, source, now, interval) {
  base <- list(
    source_kind = inspected$kind,
    checksum = inspected$checksum,
    content_date = inspected$content_date,
    retrieved_at = inspected$retrieved_at,
    snapshot_age_days = psl_elapsed_days(inspected$content_date, now)
  )
  if (!is.na(inspected$state)) {
    return(c(base, list(state = inspected$state, message = inspected$message)))
  }
  if (!is.na(source$state)) {
    return(c(
      base,
      list(
        request_url = source$request_url,
        state = source$state,
        message = source$message
      )
    ))
  }
  if (is.na(source$request_url)) {
    return(c(base, list(state = "untracked")))
  }
  c(base, psl_status_claim(inspected, source, now, interval))
}

# The injectable clock argument: a single non-missing time.
psl_status_now <- function(now) {
  ok <- inherits(now, "POSIXt") && length(now) == 1L && !is.na(now)
  if (!ok) {
    stop("`now` must be a single non-missing POSIXct time.", call. = FALSE)
  }
  psl_as_time(now)
}

#' Offline freshness status of a Public Suffix List snapshot
#'
#' Reports the strongest freshness claim the locally available evidence
#' supports about one snapshot: whether it is confirmed current against its
#' source, whether a check is merely due, whether a newer snapshot has actually
#' been observed, or whether the local state cannot support any claim at all.
#'
#' The call is strictly offline and read-only. It makes no request and writes
#' nothing; unreadable local state is reported as `"unknown"` with remediation
#' rather than raised as an error, so a usable active list always stays
#' inspectable.
#'
#' @details
#' `state` is one of, in precedence order:
#'
#' \describe{
#'   \item{`missing`}{The requested cache selection does not exist. When pslr
#'     1.1.1 or earlier left a cache behind, `message` says that this version no
#'     longer reads it.}
#'   \item{`unknown`}{Required local state is corrupt, ambiguous, or affected
#'     by clock skew, or a newer pslr wrote it; `message` says what to do.}
#'   \item{`untracked`}{The snapshot has no applicable remote source, so no
#'     freshness claim can be made about it.}
#'   \item{`update_available`}{A successful earlier check found a *newer* list
#'     at the source. This is an observation, never an inference from age.}
#'   \item{`never_checked`}{The source is known but nothing has ever confirmed
#'     the snapshot against it. This includes a bundled list that is newer than
#'     the last download.}
#'   \item{`check_due`}{The snapshot was confirmed current, but the retained
#'     reminder interval (7 days by default) has since elapsed. This is offline
#'     advice, not evidence that anything upstream changed.}
#'   \item{`confirmed_current`}{The snapshot was confirmed current and the
#'     interval has not elapsed.}
#' }
#'
#' Elapsed time alone never produces `"update_available"`: an interval that has
#' passed is `"check_due"` and nothing more.
#'
#' Two lists downloaded from one address are compared by checksum. The bundled
#' list is compared with the official download by the upstream commit and date
#' that download names, because the official address adds those two lines and
#' the checksums therefore never match. So the bundled list can be
#' `"confirmed_current"` while `source_checksum` differs from `checksum`. A
#' download that differs from the bundled list in nothing but those lines is
#' the same list too. A download without these lines is compared by checksum.
#'
#' @param snapshot Which snapshot to inspect: `"active"` (the list active in
#'   this session), `"cache"` (the snapshot `psl_use("cache")` would resolve
#'   to), or `"bundled"` (the snapshot installed with the package).
#' @param ... These dots are for future extension and must be empty.
#' @param now The instant to evaluate freshness against, as a single POSIXct
#'   time. Defaults to the current time, read once per call. Mainly useful for
#'   testing.
#'
#' @return A one-row base [data.frame] of class `psl_status` with the columns,
#'   in order: `state` (character), `snapshot` (character, the requested
#'   selector), `source_kind` (character: `"bundled"`, `"cache"`, `"path"`, or
#'   `"missing"`), `request_url` (character), `checksum` (character, the
#'   inspected snapshot's identity), `source_checksum` (character, the newest
#'   checksum observed for the source), `content_date` (POSIXct upstream
#'   provenance date), `retrieved_at` (POSIXct), `checked_at` (POSIXct),
#'   `next_check_at` (POSIXct courtesy boundary), `snapshot_age_days`
#'   (double), `check_age_days` (double), `check_due` (logical), and `message`
#'   (character remediation for `"missing"` and `"unknown"`). Unavailable
#'   values are a typed `NA`; ages are `NA` when the local clock is behind a
#'   recorded time.
#' @seealso [psl_refresh()], [psl_use()], [psl_version()]
#' @examples
#' # The snapshot installed with the package:
#' psl_status("bundled")
#'
#' # The list active in this session:
#' psl_status()
#'
#' # A cache that was never populated is a status, not an error:
#' psl_status("cache")$state
#' @export
psl_status <- function(snapshot = "active", ..., now = psl_now()) {
  psl_check_empty_dots(...)
  selector <- check_choice(
    snapshot,
    c("active", "cache", "bundled"),
    "snapshot"
  )
  now <- psl_status_now(now)
  inspected <- psl_status_inspect(selector)
  source <- psl_status_source(inspected)
  interval <- psl_reminder_read()$interval
  fields <- psl_status_resolve(inspected, source, now, interval)
  new_psl_status(c(list(snapshot = selector), fields))
}

# ---------------------------------------------------------------------------
# Printing
# ---------------------------------------------------------------------------

# One headline per state. The wording is the contract: no state is ever
# described as "outdated", and only an observed newer list is ever described as
# an available update.
psl_status_headlines <- c(
  missing = "No cached snapshot.",
  unknown = "Freshness unknown.",
  untracked = "No remote source for this snapshot.",
  never_checked = "Never checked against its source.",
  check_due = "Freshness check due.",
  confirmed_current = "Confirmed current."
)

psl_status_headline <- function(x) {
  if (identical(x$state, "update_available")) {
    return(
      if (identical(x$snapshot, "active")) {
        "A newer snapshot was downloaded but is not active."
      } else {
        "A newer snapshot was downloaded for this source."
      }
    )
  }
  if (identical(x$state, "never_checked") && !is.na(x$checked_at)) {
    return("The last check found an older list.")
  }
  psl_status_headlines[[x$state]]
}

# An age in days, phrased for prose.
psl_status_days <- function(days) {
  if (is.na(days)) {
    return("an unknown time")
  }
  sprintf("%.1f days", days)
}

# The refresh to advise for a list from this source. A bare call asks the
# official address, so for any other one the address has to be given.
psl_refresh_advice <- function(request_url, args = "") {
  call <- sprintf("psl_refresh(%s)", args)
  if (identical(request_url, psl_official_url)) {
    call
  } else {
    paste(call, "with the address of its source")
  }
}

# The refresh that checks the source of an inspected list again. Before
# `next_check_at` a bare call would skip the check and change nothing. The
# moment of the inspection is the last check plus its age.
psl_check_advice <- function(status) {
  now <- status$checked_at + status$check_age_days * 86400
  open <- !psl_check_allowed(status$next_check_at, now)
  psl_refresh_advice(status$request_url, if (open) "force = TRUE" else "")
}

psl_status_detail <- function(x) {
  switch(
    x$state,
    missing = x$message,
    unknown = x$message,
    untracked = paste(
      "These bytes are not associated with a remote source, so no freshness",
      "claim can be made about them."
    ),
    update_available = paste(
      "The last successful check found a newer list at this source.",
      "Run",
      psl_refresh_advice(x$request_url, "activate = TRUE"),
      "to use it."
    ),
    never_checked = paste(
      "No successful check has confirmed these bytes against the source.",
      "Run",
      psl_check_advice(x),
      "to check."
    ),
    check_due = sprintf(
      paste(
        "The source last confirmed this list %s ago and the reminder",
        "interval has since elapsed. Run %s to check again."
      ),
      psl_status_days(x$check_age_days),
      psl_check_advice(x)
    ),
    confirmed_current = sprintf(
      "The source confirmed this list %s ago.",
      psl_status_days(x$check_age_days)
    )
  )
}

# Abbreviate a checksum identity for display: the algorithm plus the first 12
# hex characters, which is plenty to recognize a snapshot by eye. Any other
# value is shown as it is.
psl_status_short_checksum <- function(checksum) {
  if (is.na(checksum)) {
    return(NA_character_)
  }
  if (!psl_valid_sha256_ref(checksum)) {
    return(checksum)
  }
  sprintf("%s...", substr(checksum, 1L, 19L))
}

psl_status_date <- function(x) {
  if (is.na(x)) NA_character_ else format(x, "%Y-%m-%d %H:%M UTC", tz = "UTC")
}

# The labeled field block: every known value, aligned, with unknown values
# omitted rather than printed as NA.
psl_status_field_lines <- function(x) {
  values <- c(
    snapshot = if (identical(x$snapshot, x$source_kind)) {
      x$snapshot
    } else {
      sprintf("%s (%s)", x$snapshot, x$source_kind)
    },
    checksum = psl_status_short_checksum(x$checksum),
    source = x$request_url,
    "source snapshot" = if (identical(x$source_checksum, x$checksum)) {
      NA_character_
    } else {
      psl_status_short_checksum(x$source_checksum)
    },
    "content date" = psl_status_date(x$content_date),
    retrieved = psl_status_date(x$retrieved_at),
    checked = psl_status_date(x$checked_at),
    "next check" = psl_status_date(x$next_check_at)
  )
  values <- values[!is.na(values)]
  labels <- paste0(names(values), ":")
  sprintf("  %s %s", formatC(labels, width = -max(nchar(labels))), values)
}

# Is `x` still one whole status? Subsetting keeps the class, but can leave out
# columns or give a row of `NA`.
psl_status_printable <- function(x) {
  nrow(x) == 1L &&
    all(names(psl_status_columns) %in% names(x)) &&
    !is.na(x$state)
}

#' @rdname psl_status
#' @param x A `psl_status` row, as returned by [psl_status()].
#' @return `format()` returns a character vector of display lines and `print()`
#'   returns `x` invisibly.
#' @export
format.psl_status <- function(x, ...) {
  if (!psl_status_printable(x)) {
    return(format.data.frame(x, ...))
  }
  c(
    sprintf("<psl_status: %s>", x$state),
    strwrap(psl_status_headline(x), width = 76L, prefix = "  "),
    strwrap(psl_status_detail(x), width = 76L, prefix = "  "),
    psl_status_field_lines(x)
  )
}

#' @rdname psl_status
#' @export
print.psl_status <- function(x, ...) {
  if (!psl_status_printable(x)) {
    print.data.frame(x, ...)
    return(invisible(x))
  }
  cat(format(x, ...), sep = "\n")
  invisible(x)
}
