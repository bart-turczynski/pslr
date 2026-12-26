# PSL-format parser (PRD s8.1).
#
# Turns Public Suffix List source text into a validated, structured rule table.
# This layer does structural parsing, grammar validation, and per-rule
# canonicalization only. It deliberately stops short of:
#   * duplicate / conflict policy  -> handled by the caller (PSLR-waspwyud);
#   * byte-size limits, network, metadata, indexing -> data-raw / refresh.
#
# Structural markers `*` and `!` are never passed to hostname normalization;
# only the literal label portion of a rule is canonicalized, with the same
# `punycoder` contract used for host labels at query time.

# Official section-boundary markers, e.g.
#   // ===BEGIN ICANN DOMAINS===
#   // ===END PRIVATE DOMAINS===
# Internal whitespace is tolerated; the name and BEGIN/END verb are not.
psl_marker_re <- paste0(
  "^//[[:space:]]*===(BEGIN|END)[[:space:]]+",
  "(ICANN|PRIVATE)[[:space:]]+DOMAINS===[[:space:]]*$"
)
# A line that looks like a marker (so typos are rejected) but may be malformed.
psl_marker_like_re <- "^//[[:space:]]*==="

# The marker that a rule kind puts before its canonical labels. `psl_diff()`
# takes rule tables apart and puts them together with the same three.
psl_rule_markers <- c(normal = "", wildcard = "*.", exception = "!")

# Rule text without the marker of its kind, and the reverse. Vectorized; the
# text must carry the marker that `kind` names. A normal rule has none and is
# not touched, because `substring()` stops on text that is not valid UTF-8.
psl_strip_marker <- function(rule, kind) {
  marked <- kind != "normal"
  width <- nchar(psl_rule_markers[kind[marked]])
  rule[marked] <- substring(rule[marked], width + 1L)
  rule
}

psl_add_marker <- function(key, kind) {
  paste0(psl_rule_markers[kind], key)
}

# Abort with a structured, testable condition that carries the offending source
# line. Messages never echo a whole input file (PRD s9).
psl_parse_abort <- function(reason, line = NULL) {
  message <- if (is.null(line)) {
    reason
  } else {
    sprintf("PSL parse error at line %d: %s", line, reason)
  }
  stop(errorCondition(
    message,
    reason = reason,
    line = line,
    class = "pslr_parse_error"
  ))
}

# Single source of truth for the rule-table schema: an ordered, named list of
# zero-length prototype vectors. The names fix the column order; each
# prototype's type fixes the column type. Everything that materializes a rule
# table -- preallocated parser storage, the zero-row result, and the finalized
# data.frame -- derives its shape from here, so the schema is spelled out once.
psl_rule_prototypes <- function() {
  list(
    line = integer(0),
    raw = character(0),
    section = character(0),
    kind = character(0),
    canonical_rule = character(0),
    canonical_key = character(0),
    labels = integer(0)
  )
}

# Allocate typed, `n`-row storage as a named list of columns. Indexing each
# zero-length prototype by `seq_len(n)` yields an `n`-long vector of the right
# type (NA-filled for n > 0, empty for n == 0), so no per-column type spelling
# is repeated here.
new_psl_rules <- function(n = 0L) {
  lapply(psl_rule_prototypes(), \(proto) proto[seq_len(n)])
}

# Trim preallocated storage `x` to its first `n` filled rows and assemble the
# final base data.frame. Splicing the named columns as named arguments
# reproduces the historical `data.frame(line = ..., raw = ..., ...)` call
# exactly (column names, order, types, and default row names).
finalize_psl_rules <- function(x, n) {
  cols <- lapply(x, \(col) col[seq_len(n)])
  do.call(data.frame, c(cols, list(stringsAsFactors = FALSE)))
}

# Empty, correctly typed result used for zero-rule input.
psl_empty_rules <- function() {
  finalize_psl_rules(new_psl_rules(0L), 0L)
}

# Strip a leading `!` exception marker. Returns list(kind, literal); aborts if
# the rule has no labels after `!` or uses `!` anywhere but the first character.
psl_strip_exception <- function(literal, line) {
  kind <- "normal"
  if (startsWith(literal, "!")) {
    kind <- "exception"
    literal <- psl_strip_marker(literal, kind)
    if (!nzchar(literal)) {
      psl_parse_abort("exception rule has no labels after '!'", line)
    }
  }
  if (grepl("!", literal, fixed = TRUE)) {
    psl_parse_abort("'!' is only allowed as the first character", line)
  }
  list(kind = kind, literal = literal)
}

# Validate and apply a leftmost `*` wildcard. Given the split labels and the
# current rule kind, returns the updated list(kind, literal); aborts with `line`
# context on any wildcard grammar error. A rule with no `*` is returned as-is.
psl_apply_wildcard <- function(labels, kind, line) {
  has_star <- grepl("*", labels, fixed = TRUE)
  if (!any(has_star)) {
    return(list(kind = kind, literal = paste(labels, collapse = ".")))
  }
  star_positions <- which(has_star)
  if (any(labels[star_positions] != "*")) {
    psl_parse_abort("'*' must be a complete label, not part of one", line)
  }
  if (length(star_positions) != 1L || star_positions[1] != 1L) {
    psl_parse_abort("'*' is only allowed as the leftmost label", line)
  }
  if (kind == "exception") {
    psl_parse_abort("a rule cannot be both an exception and a wildcard", line)
  }
  parent <- labels[-1L]
  if (length(parent) == 0L) {
    psl_parse_abort("wildcard rule must have a literal label after '*'", line)
  }
  list(kind = "wildcard", literal = paste(parent, collapse = "."))
}

# Parse one rule's content (already trimmed to the token before first
# whitespace) into its kind and the literal label string to canonicalize.
# Returns list(kind, literal). Aborts with `line` context on any grammar error.
psl_parse_rule_content <- function(content, line) {
  ex <- psl_strip_exception(content, line)
  literal <- ex$literal

  # `strsplit` drops a trailing empty field, so check the dot structure
  # directly to catch leading, trailing, and consecutive dots.
  empty_label <- startsWith(literal, ".") ||
    endsWith(literal, ".") ||
    grepl("..", literal, fixed = TRUE)
  if (empty_label) {
    psl_parse_abort("rule contains an empty label", line)
  }
  labels <- strsplit(literal, ".", fixed = TRUE)[[1]]

  psl_apply_wildcard(labels, ex$kind, line)
}

psl_validate_source_lines <- function(lines) {
  if (length(lines) == 0L) {
    return(invisible(NULL))
  }
  if (!is.character(lines) || anyNA(lines)) {
    psl_parse_abort("PSL source lines must be a character vector without NA")
  }
  if (!all(validUTF8(lines))) {
    bad <- which(!validUTF8(lines))[1]
    psl_parse_abort("source is not valid UTF-8", bad)
  }
  invisible(NULL)
}

psl_read_marker <- function(line, number) {
  if (!grepl(psl_marker_like_re, line)) {
    return(NULL)
  }
  m <- regmatches(line, regexec(psl_marker_re, line))[[1]]
  if (length(m) == 0L) {
    psl_parse_abort("malformed section marker", number)
  }
  list(verb = m[2], name = psl_ascii_lower(m[3]))
}

psl_update_section <- function(marker, section, section_opens, number) {
  name <- marker$name
  if (identical(marker$verb, "BEGIN")) {
    if (!is.na(section)) {
      psl_parse_abort(
        sprintf("nested section: '%s' begins inside '%s'", name, section),
        number
      )
    }
    section_opens[[name]] <- section_opens[[name]] + 1L
    if (section_opens[[name]] > 1L) {
      psl_parse_abort(
        sprintf("section '%s' appears more than once", name),
        number
      )
    }
    return(list(section = name, section_opens = section_opens))
  }

  if (is.na(section)) {
    psl_parse_abort(
      sprintf("'%s' section ends without a matching BEGIN", name),
      number
    )
  }
  if (section != name) {
    psl_parse_abort(
      sprintf(
        "section end '%s' does not match open section '%s'",
        name,
        section
      ),
      number
    )
  }
  list(section = NA_character_, section_opens = section_opens)
}

# The rule content of one line, or `character()` when it holds none. A line
# starting with `//` is a comment. Any other line is read only up to its first
# whitespace (PRD s8.1), so a blank or indented one yields nothing.
psl_rule_token <- function(line) {
  if (startsWith(line, "//")) {
    return(character())
  }
  regmatches(line, regexpr("^[^[:space:]]+", line))
}

psl_abort_uncanonical <- function(token, number) {
  psl_parse_abort(
    sprintf("rule '%s' could not be canonicalized", trunc_for_msg(token)),
    number
  )
}

# The public suffix an exception names is the rule without its first label, and
# for a rule of one label that would be nothing. Vectorized over rules.
psl_check_exception_depth <- function(kind, depth, number) {
  short <- which(kind == "exception" & depth < 2L)
  if (length(short)) {
    psl_parse_abort(
      "an exception rule needs at least two labels",
      number[short[1L]]
    )
  }
}

psl_build_rule_record <- function(token, section, number) {
  parsed <- psl_parse_rule_content(token, number)
  normalized <- psl_normalize_host(parsed$literal)
  if (is.na(normalized)) {
    psl_abort_uncanonical(token, number)
  }

  depth <- length(strsplit(normalized, ".", fixed = TRUE)[[1]]) +
    (parsed$kind == "wildcard")
  psl_check_exception_depth(parsed$kind, depth, number)

  list(
    line = number,
    raw = token,
    section = section,
    kind = parsed$kind,
    canonical_rule = psl_add_marker(normalized, parsed$kind),
    canonical_key = normalized,
    labels = depth
  )
}

#' Parse Public Suffix List source lines into a validated rule table
#'
#' Internal. Consumes a character vector of source lines (one PSL `.dat` line
#' per element) and returns a structured, canonicalized rule table. Performs
#' structural parsing, grammar validation, and per-rule canonicalization via the
#' `punycoder` contract. Duplicate and conflict policy is the caller's
#' responsibility.
#'
#' @param lines Character vector of source lines, already split on newlines.
#' @return A base data.frame with columns `line`, `raw`, `section`, `kind`,
#'   `canonical_rule`, `canonical_key`, and `labels`, one row per accepted rule,
#'   in source order.
#' @noRd
parse_psl_lines <- function(lines) {
  if (length(lines) == 0L) {
    return(psl_empty_rules())
  }
  # The `raw` column is echoed straight from these lines, so resolve their
  # encoding up front rather than trusting every caller to. Unmarked non-ASCII
  # strings are otherwise reinterpreted against the running locale, making the
  # parsed table -- and the .rda built from it -- locale-dependent. This uses
  # the same declare-then-transcode rule as caller-supplied hosts; a plain
  # `enc2utf8()` would corrupt unmarked UTF-8 under a non-UTF-8 locale, since
  # it would treat those bytes as native.
  lines <- psl_declare_utf8(lines)
  psl_validate_source_lines(lines)

  # Leave out comments and lines without a token at once. The loop below costs
  # much more for each line.
  marker_like <- grepl(psl_marker_like_re, lines)
  token_like <- !startsWith(lines, "//") & grepl("^[^[:space:]]", lines)
  read <- which(marker_like | token_like)

  # Preallocate one slot per line to read -- an upper bound on accepted rules --
  # and fill by a running index, so the columns never grow with `c()`. Trimmed
  # to the real count by `finalize_psl_rules()` after the scan.
  out <- new_psl_rules(length(read))
  columns <- names(out)
  count <- 0L

  section <- NA_character_
  # The official format carries exactly one complete ICANN section and one
  # complete PRIVATE section; a repeated section is a structural error (PRD
  # s8.1). Count how often each is opened so a second BEGIN aborts.
  section_opens <- c(icann = 0L, private = 0L)

  for (i in read) {
    line <- lines[i]

    marker <- psl_read_marker(line, i)
    if (!is.null(marker)) {
      state <- psl_update_section(marker, section, section_opens, i)
      section <- state$section
      section_opens <- state$section_opens
      next
    }

    token <- psl_rule_token(line)
    if (length(token) == 0L) {
      next
    }

    if (is.na(section)) {
      psl_parse_abort("rule appears outside any ICANN or PRIVATE section", i)
    }

    record <- psl_build_rule_record(token, section, i)
    count <- count + 1L
    # Written inline, not through a helper. Passing `out` across a function
    # boundary makes its columns referenced twice, so the first write in each
    # call duplicates every column instead of mutating in place -- turning the
    # preallocation above into an O(n^2) copy per rule. Kept local, the writes
    # are in place. Measured on the bundled list (10,323 rules), output
    # identical: read_psl_file() 11.97 s -> 1.69 s.
    for (col in columns) {
      out[[col]][count] <- record[[col]]
    }
  }

  if (!is.na(section)) {
    psl_parse_abort(
      sprintf("section '%s' is never closed", section),
      length(lines)
    )
  }

  finalize_psl_rules(out, count)
}

#' Read and parse a Public Suffix List `.dat` file
#'
#' Internal. Thin reader that loads a UTF-8 PSL source file and delegates to
#' `parse_psl_bytes()`. Performs no byte-size limiting and no network access;
#' those belong to `psl_load_source()` and the refresh path.
#'
#' @param path A single readable file path.
#' @return The rule table from `parse_psl_lines()`.
#' @noRd
read_psl_file <- function(path) {
  if (!is.character(path) || length(path) != 1L || is.na(path)) {
    psl_parse_abort("`path` must be a single file path")
  }
  if (!psl_file_exists(path)) {
    psl_parse_abort(sprintf(
      "PSL source file not found: %s",
      psl_redact_path(path)
    ))
  }
  parse_psl_bytes(psl_read_bytes(path, limit = Inf))
}

psl_max_lines <- 100000L

# Parse the bytes of a list file.
parse_psl_bytes <- function(bytes) {
  if (psl_is_compressed(bytes)) {
    psl_parse_abort("source is a compressed file: decompress it first")
  }
  # Either character ends a line. The official list has 17,000 lines; many more
  # would take longer to parse than a lock lasts.
  ends <- vapply(c("\n", "\r"), \(x) sum(bytes == charToRaw(x)), integer(1L))
  if (max(ends) > psl_max_lines) {
    psl_parse_abort(sprintf(
      "source has more than %s lines",
      format(psl_max_lines, big.mark = ",")
    ))
  }
  # readLines() drops the rest of a line after a NUL byte without a word, which
  # would make another rule of it.
  nul <- which(bytes == as.raw(0L))
  if (length(nul)) {
    before <- sum(bytes[seq_len(nul[1L])] == charToRaw("\n"))
    psl_parse_abort("source holds a NUL byte", before + 1L)
  }
  parse_psl_lines(psl_byte_lines(bytes))
}

# The bytes of a file as they are, up to a little more than `limit` of them, so
# that the caller can tell a file that is over it. Reading stops there whatever
# the file says about its size. "rb" because file() decompresses in mode "r".
psl_read_bytes <- function(path, limit = psl_max_source_bytes()) {
  con <- file(path, open = "rb")
  on.exit(close(con))
  chunks <- list(raw())
  size <- 0
  repeat {
    chunk <- readBin(con, "raw", n = 65536L)
    chunks[[length(chunks) + 1L]] <- chunk
    size <- size + length(chunk)
    if (!length(chunk) || size > limit) {
      return(unlist(chunks))
    }
  }
}

# Do these bytes start like one of the formats a list may be packed in? In
# order: gzip, bzip2, xz, zstd. None of them starts a valid list, so this only
# makes the error a useful one.
psl_is_compressed <- function(bytes) {
  starts <- list(
    as.raw(c(0x1f, 0x8b)),
    charToRaw("BZh"),
    as.raw(c(0xfd, 0x37, 0x7a, 0x58, 0x5a)),
    as.raw(c(0x28, 0xb5, 0x2f, 0xfd))
  )
  any(vapply(starts, \(x) identical(bytes[seq_along(x)], x), logical(1L)))
}

# The lines in the bytes of a list file, at most `n` of them, without a byte
# order mark.
#
# `encoding = "UTF-8"` on readLines() DECLARES the bytes are UTF-8 and marks
# the result accordingly; it does not transcode. A `file(encoding = "UTF-8")`
# connection would instead convert into the native encoding, which is lossy
# under a non-UTF-8 locale: under LC_ALL=C it aborts the read at the first
# non-ASCII byte, silently truncating the list. The PSL is defined as UTF-8,
# so declaring it is both correct and locale-independent.
psl_byte_lines <- function(bytes, n = -1L) {
  if (identical(bytes[1:3], as.raw(c(0xef, 0xbb, 0xbf)))) {
    bytes <- bytes[-(1:3)]
  }
  con <- rawConnection(bytes)
  on.exit(close(con))
  readLines(con, n = n, warn = FALSE, encoding = "UTF-8")
}

# The lines of a list file, at most `n` of them.
psl_read_lines <- function(path, n = -1L) {
  psl_byte_lines(psl_read_bytes(path), n = n)
}

# ---------------------------------------------------------------------------
# The upstream version lines
# ---------------------------------------------------------------------------

# The official download starts with two comment lines the upstream repository
# does not carry:
#
#   // VERSION: 2026-12-23_14-22-00_UTC
#   // COMMIT: fb7b2f6c14cfb03225337305b59adbc9a0fadc1e
#
# They say which upstream list the bytes are, which their checksum cannot.
psl_version_line_re <- paste0(
  "^// VERSION: ",
  "([0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2})_UTC[ \t]*$"
)
psl_commit_line_re <- "^// COMMIT: ([0-9a-f]{40})[ \t]*$"

# How many lines from the top may hold them. They are lines 8 and 9 today.
psl_list_header_lines <- 50L

# The one value `re` captures from `lines`, or `NA` when no line matches or
# more than one does: two versions say nothing about which list this is.
psl_list_line_value <- function(lines, re) {
  hit <- grep(re, lines, value = TRUE, useBytes = TRUE)
  if (length(hit) == 1L) sub(re, "\\1", hit, useBytes = TRUE) else NA_character_
}

# The upstream date and commit a downloaded list names in the comment block
# above its first section, as descriptor fields. A missing or malformed line is
# `NA`, never an error: a list without these lines is as valid as one with them.
psl_read_list_header <- function(path) {
  lines <- psl_read_lines(path, n = psl_list_header_lines)
  body <- grep("^//[[:space:]]*===|^[^/[:space:]]", lines, useBytes = TRUE)
  if (length(body)) {
    lines <- lines[seq_len(body[[1L]] - 1L)]
  }
  version <- psl_list_line_value(lines, psl_version_line_re)
  date <- psl_format_time(
    as.POSIXct(version, format = "%Y-%m-%d_%H-%M-%S", tz = "UTC")
  )
  list(
    content_date = if (psl_valid_rfc3339(date)) date else NA_character_,
    commit = psl_list_line_value(lines, psl_commit_line_re)
  )
}
