# Duplicate and conflict policy by trust boundary (PRD s8.1).
#
# Consumes the validated rule table from `parse_psl_lines()` and enforces the
# duplicate / conflict rules, which differ by trust boundary:
#
#   * a name listed both as a rule and as its own exception (`foo.com` and
#     `!foo.com`) within one section is a conflict, fatal in every mode;
#   * a wildcard conflicts with neither: `*.foo.com` is about the names below
#     `foo.com`, so it may stand beside `foo.com` or `!foo.com`;
#   * exact same-section duplicates are fatal in the maintainer build pipeline
#     ("strict") so upstream anomalies are reviewed before release, but warn
#     once and deduplicate (retaining the first source occurrence) at runtime
#     ("lenient") so a benign upstream duplication cannot block a refresh;
#   * the same rule may appear once in each section, because section membership
#     is part of a rule's identity.

#' Apply the duplicate / conflict policy to a parsed rule table
#'
#' Internal. Detects a normal and an exception rule for one name in one section
#' (fatal in all modes) and exact same-section duplicates (fatal under
#' `"strict"`, warn-and-deduplicate under `"lenient"`). A wildcard rule may
#' share its section with either kind for the name after its `*.`, and
#' cross-section duplicates are always permitted.
#'
#' @param rules A rule table as returned by `parse_psl_lines()`.
#' @param mode `"strict"` for the maintainer build pipeline; `"lenient"` for
#'   runtime refresh and custom-path loads.
#' @param unit What `rules$line` counts, for messages: lines of a file, or rows
#'   of a table.
#' @return The rule table with exact same-section duplicates removed under
#'   `"lenient"`, unchanged otherwise, with reset row names.
#' @noRd
apply_duplicate_policy <- function(
  rules,
  mode = c("strict", "lenient"),
  unit = "line"
) {
  mode <- match.arg(mode)
  if (nrow(rules) == 0L) {
    return(rules)
  }

  # "canonical labels" for the conflict check is the marker-stripped literal;
  # an exact duplicate is byte-identical canonical rule text. A space never
  # appears in a canonical key or rule, so it is a safe group-key separator.
  conflict_group <- paste0(rules$section, " ", rules$canonical_key)
  exact_group <- paste0(rules$section, " ", rules$canonical_rule)

  psl_check_conflicts(rules, conflict_group, unit)

  dup <- duplicated(exact_group)
  if (any(dup)) {
    if (mode == "strict") {
      psl_report_strict_duplicates(rules, exact_group, dup)
    }
    psl_warn_dropped_duplicates(rules, dup, unit)
    rules <- rules[!dup, , drop = FALSE]
    rownames(rules) <- NULL
  }
  rules
}

# Abort if any (section, canonical_key) group holds both a normal and an
# exception rule: one says the name is a public suffix, the other that it isn't.
# Wildcards are left out, of the check and of the message.
psl_check_conflicts <- function(rules, conflict_group, unit) {
  normal <- conflict_group[rules$kind == "normal"]
  exception <- conflict_group[rules$kind == "exception"]
  conflicted <- rules$kind != "wildcard" &
    conflict_group %in% intersect(normal, exception)
  if (!any(conflicted)) {
    return(invisible())
  }
  group <- conflict_group[conflicted][1]
  idx <- which(conflicted & conflict_group == group)
  psl_parse_abort(
    sprintf(
      "conflicting rule kinds for '%s' in the %s section (%ss %s): %s",
      trunc_for_msg(rules$canonical_key[idx[1]]),
      rules$section[idx[1]],
      unit,
      psl_first_few(rules$line[idx]),
      paste(unique(rules$kind[idx]), collapse = " vs ")
    ),
    rules$line[idx[1]]
  )
}

# The first five of `x` as text, and how many more there are.
psl_first_few <- function(x) {
  more <- length(x) - 5L
  shown <- toString(x[seq_len(min(5L, length(x)))])
  if (more > 0L) sprintf("%s and %d more", shown, more) else shown
}

# Strict mode: any exact same-section duplicate is a hard error.
psl_report_strict_duplicates <- function(rules, exact_group, dup) {
  first_dup <- which(dup)[1]
  first_seen <- which(exact_group == exact_group[first_dup])[1]
  psl_parse_abort(
    sprintf(
      "duplicate rule '%s' in the %s section (first seen at line %d); %d total",
      trunc_for_msg(rules$canonical_rule[first_dup]),
      rules$section[first_dup],
      rules$line[first_seen],
      sum(dup)
    ),
    rules$line[first_dup]
  )
}

# Lenient mode: emit a single summarizing warning before dropping duplicates.
psl_warn_dropped_duplicates <- function(rules, dup, unit) {
  first_dup <- which(dup)[1]
  warning(
    sprintf(
      paste0(
        "dropped %d duplicate rule(s), retaining the first occurrence of ",
        "each; first duplicate: '%s' in the %s section at %s %d"
      ),
      sum(dup),
      trunc_for_msg(rules$canonical_rule[first_dup]),
      rules$section[first_dup],
      unit,
      rules$line[first_dup]
    ),
    call. = FALSE
  )
}
