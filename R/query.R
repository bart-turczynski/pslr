# Public query API (PRD s6, s7).
#
# Thin, vectorized wrappers over the canonicalization layer (R/canonicalize.R)
# and the cached core matcher (R/matcher.R). Each function owns argument
# matching and the user-facing `section` / `output` / `unknown` / `invalid` /
# `wildcard_parent` policies; the heavy lifting of normalization, matching, and
# caching lives below. `unknown` and `output` are applied here, after the cache,
# so they never affect the cache key (PRD s8.2).

# Validate a scalar option argument against its choices, returning the choice.
# That is the plain string, whatever names or class the argument has, because
# callers compare it with `identical()`.
# The value must be a single non-NA string drawn from `choices`; anything else
# (non-scalar, non-character, NA, or an unknown value) aborts -- these are
# programming errors that `invalid` never suppresses (PRD s5.2). Each option
# carries a scalar formal default that is a member of `choices`, so an omitted
# argument arrives as its default and passes unchanged; an explicit value equal
# to the default takes the same path, while an explicit non-scalar (e.g.
# `invalid = c("na", "error")`) still aborts on the length-1 check.
check_choice <- function(value, choices, arg) {
  scalar_string <- length(value) == 1L && is.character(value) && !is.na(value)
  if (!scalar_string || !value %in% choices) {
    stop(
      sprintf(
        "`%s` must be one of: %s.",
        arg,
        paste0("\"", choices, "\"", collapse = ", ")
      ),
      call. = FALSE
    )
  }
  choices[match(value, choices)]
}

# Validate the four option arguments every query function shares (`section`,
# `unknown`, `invalid`, `wildcard_parent`) and return them as a list; `output`
# is validated by the callers that accept it.
resolve_common_opts <- function(section, unknown, invalid, wildcard_parent) {
  list(
    section = check_choice(section, c("all", "icann", "private"), "section"),
    unknown = check_choice(unknown, c("default", "na"), "unknown"),
    invalid = check_choice(invalid, c("na", "error"), "invalid"),
    wildcard_parent = check_choice(
      wildcard_parent,
      c("literal", "implied"),
      "wildcard_parent"
    )
  )
}

# Append the terminal root dot where the input carried one and the value is not
# NA. Used for hostname-shaped outputs only (PRD s5.3, s6.3).
restore_root_dot <- function(x, had_dot) {
  m <- had_dot & !is.na(x)
  x[m] <- paste0(x[m], ".")
  x
}

# Decode canonical ASCII A-labels to Unicode across one or more parallel
# columns, leaving NA untouched (PRD s6.3). The distinct decode-eligible values
# are pooled across every column and crossed into punycoder::puny_decode()
# exactly once, then mapped back to each position -- so N identical outputs (and
# A-labels shared by overlapping columns like suffix/registrable/host) are
# decoded only once. Equal input strings decode identically, so deduplication is
# byte-identical to decoding each position independently. Per-element semantics
# are preserved exactly: NA in -> NA out (never decoded); "" in -> "" out (the
# nzchar guard is load-bearing -- puny_decode("") returns NA, which would turn a
# documented empty subdomain into NA); any other value -> its
# puny_decode(strict = FALSE) result. Returns the decoded columns as a list, in
# the argument order.
decode_ascii_pool <- function(...) {
  cols <- list(...)
  eligible <- lapply(cols, \(x) !is.na(x) & nzchar(x))
  pool <- unique(unlist(
    Map(\(x, ok) x[ok], cols, eligible),
    use.names = FALSE
  ))
  if (length(pool)) {
    decoded <- punycoder::puny_decode(pool, strict = FALSE)
    cols <- Map(
      function(x, ok) {
        x[ok] <- decoded[match(x[ok], pool)]
        x
      },
      cols,
      eligible
    )
  }
  cols
}

# Single-column convenience wrapper over decode_ascii_pool() for the
# length-preserving accessors (`public_suffix()` / `registrable_domain()`).
decode_ascii <- function(x) {
  decode_ascii_pool(x)[[1L]]
}

# Re-attach the names of `domain` to a length-preserving result (PRD s7.1).
name_like <- function(out, domain) {
  names(out) <- names(domain)
  out
}

# Refuse an `engine` argument that is not one, for every function that has it.
psl_check_engine <- function(engine) {
  if (!inherits(engine, "psl_engine")) {
    stop(
      "`engine` must be a `psl_engine` object, e.g. from `psl_engine()`.",
      call. = FALSE
    )
  }
  invisible(NULL)
}

# Build the shared per-element result columns used by every public function.
# Returns a plain LIST of parallel column vectors (not a data.frame): canonical
# ASCII (no terminal dot) match fields plus the input status, canonical host,
# the `had_dot` flag, and the byte offsets `ps_start` / `rd_start`
# (used by `suffix_extract()` to slice out the registrant label and subdomain
# without a per-row `strsplit`). Returning a bare list avoids the ~0.1-0.2 ms
# `data.frame()` construction on every call: the length-preserving accessors
# (`public_suffix()` / `registrable_domain()` / `is_public_suffix()`) read the
# one or two columns they need directly, and only `suffix_extract()` /
# `public_suffix_rule()` pay for a `data.frame()` -- once, at the end. The
# `unknown = "na"` policy is applied here by erasing the implicit-default rule's
# derived fields; `output` and terminal-dot restoration are left to the callers.
# The `engine` is threaded in explicitly by the callers (each resolves the
# default engine once) rather than fetched from the global state here.
psl_query_cols <- function(
  engine,
  domain,
  section,
  unknown,
  invalid,
  wildcard_parent,
  fields = psl_result_char_cols
) {
  psl_check_engine(engine)
  # Stops for an engine from another process, which could otherwise still
  # answer from the results it had stored.
  psl_match(engine$matcher, character(), 0L, FALSE)
  canon <- psl_canonicalize(domain, invalid)
  n <- length(canon$input)
  valid <- canon$status == "ok"

  # The eight match columns start NA (via the RESULT schema) so invalid inputs
  # stay NA; valid cores are resolved once and copied in column by column. Only
  # the string columns named in `fields` are derived (kind/rule_section and the
  # offsets are always present); the copy loop and the `unknown = "na"` drop
  # below are shape-preserving, so NA-ing an unrequested column is inert.
  m <- psl_match_alloc(n)
  if (any(valid)) {
    res <- psl_resolve_cores(
      engine,
      canon$core[valid],
      section,
      fields,
      wildcard_parent
    )
    for (col in psl_result_cols) {
      m[[col]][valid] <- res[[col]]
    }
  }

  # `unknown = "na"` erases the implicit-default rule's derived fields.
  if (identical(unknown, "na")) {
    drop <- !is.na(m$kind) & m$kind == "default"
    for (col in psl_result_char_cols) {
      m[[col]][drop] <- NA_character_
    }
    m$ps_depth[drop] <- NA_integer_
  }

  list(
    # Has no names, so that a named `domain` cannot become data.frame row names
    # when a caller wraps these columns in a data.frame (PRD s7.2).
    input = canon$input,
    status = canon$status,
    had_dot = canon$had_dot,
    host_ascii = canon$host,
    core = canon$core,
    ps_depth = m$ps_depth,
    ps_start = m$ps_start,
    rd_start = m$rd_start,
    public_suffix = m$public_suffix,
    registrable_domain = m$registrable_domain,
    rule = m$rule,
    kind = m$kind,
    rule_section = m$rule_section
  )
}

# Shared body of the length-preserving single-string accessors
# `public_suffix()` and `registrable_domain()`: they differ only in which
# result column they read (`field`) and, via the same name, which `fields`
# projection they request. Validates the common opts and `output`, queries the
# given `engine`, derives just `field`, restores the terminal root dot, decodes
# A-labels to Unicode on demand, and re-attaches the names of `domain`.
psl_query_vector <- function(
  domain,
  field,
  section,
  output,
  unknown,
  invalid,
  engine,
  wildcard_parent
) {
  opts <- resolve_common_opts(section, unknown, invalid, wildcard_parent)
  output <- check_choice(output, c("ascii", "unicode"), "output")

  cols <- psl_query_cols(
    engine,
    domain,
    opts$section,
    opts$unknown,
    opts$invalid,
    opts$wildcard_parent,
    fields = field
  )
  out <- restore_root_dot(cols[[field]], cols$had_dot)
  if (identical(output, "unicode")) {
    out <- decode_ascii(out)
  }
  name_like(out, domain)
}

#' Public suffix of a host
#'
#' Returns the public suffix (effective top-level domain, eTLD) of each host
#' under the selected Public Suffix List policy, following the official
#' prevailing-rule algorithm.
#'
#' @param domain Character vector of DNS hostnames (not URLs). Each element may
#'   be a mixed-case ASCII, Unicode, or A-label hostname, a single label, or a
#'   hostname with exactly one terminal root dot. See **Input contract**.
#' @param section Which rule sections are eligible: `"all"` (default; ICANN and
#'   PRIVATE), `"icann"`, or `"private"`. Section filtering happens before
#'   prevailing-rule selection, so `"private"` does not silently add ICANN
#'   rules; a host matching no rule in the section falls through to the implicit
#'   default rule unless `unknown = "na"`.
#' @param output `"ascii"` (default) returns lowercase A-labels; `"unicode"`
#'   decodes them after matching. A terminal root dot is preserved either way.
#' @param unknown `"default"` (default) applies the spec's implicit `*` rule, so
#'   an unlisted single label is its own public suffix; `"na"` returns `NA` when
#'   no explicit rule in the selected section matches.
#' @param invalid `"na"` (default) returns `NA` for each invalid element without
#'   a warning; `"error"` aborts on the first invalid element, reporting its
#'   1-based index.
#' @param engine The `psl_engine` to query against; defaults to the
#'   session-global engine selected by `psl_use()`, so most callers never set
#'   it. Pass an engine from `psl_engine()` to resolve hosts against a specific
#'   snapshot in isolation.
#' @param wildcard_parent Whether a wildcard rule such as `*.kobe.jp` makes
#'   `kobe.jp` itself a public suffix: `"literal"` (default) says no, unless
#'   another rule does; `"implied"` says yes. See **The parent of a wildcard**.
#'
#' @section Input contract:
#' `NA` is treated as missing (returns `NA`), not invalid. Invalid elements
#' include empty or whitespace-only strings, leading or consecutive dots, URL
#' syntax, IPv6 addresses, canonical dotted-decimal IPv4 literals (also in
#' full-width digits), and labels that fail hostname/IDNA validation. Hyphens
#' anywhere in a label and underscores are accepted, as DNS and the WHATWG URL
#' Standard do, so an answer does not mean that the name can be registered.
#' Other numeric names are handled as names, also `1.2.3` and `0x7f.1`, which
#' web browsers read as IPv4 addresses. If your hosts come from URLs, parse the
#' URLs first, for example with the rurl package.
#' Wrong argument types and non-scalar or unknown option values always abort
#' regardless of `invalid`.
#'
#' @section The parent of a wildcard:
#' The rule `*.kobe.jp` makes the names directly under `kobe.jp` public
#' suffixes, except `city.kobe.jp`, for which the list has the exception rule
#' `!city.kobe.jp`. Two readings exist for `kobe.jp` itself, the wildcard's
#' parent, and only for that name:
#'
#' - `wildcard_parent = "literal"` follows the published text of the algorithm:
#'   the rule says nothing about `kobe.jp`, so its public suffix is `jp`.
#' - `wildcard_parent = "implied"` makes `kobe.jp` a public suffix, as libpsl
#'   and web browsers do. A rule that already covers the whole host, and an
#'   exception rule, still come first.
#'
#' **Cookies.** A cookie belongs to a name, and every host at or below that name
#' shares it, like a noticeboard. `shop.example.com` can use its own board or
#' the `example.com` board above it; `example.com` can't read the board below. A
#' cookie set without naming a domain is private to the exact host. The Public
#' Suffix List says which names must not have a shared board, because the hosts
#' below them are strangers. When the list says `*.something.com`, may
#' `something.com` have a shared board? `"literal"` says yes, `"implied"` says
#' no. Use `"implied"` for cookies.
#'
#' **Grouping and ownership.** `"literal"` is not recommended for grouping hosts
#' by registrable domain: `kobe.jp` becomes a group that no name under it
#' belongs to. If you want to know who is behind a name whose wildcard is a
#' PRIVATE rule, use `section = "icann"`:
#' `registrable_domain("compute.amazonaws.com", section = "icann")` is
#' `"amazonaws.com"`. That is a clue to the owner, not proof.
#'
#' Set the argument if your result depends on the reading. This finds the hosts
#' whose public suffix does; give both calls the other options that you use:
#'
#' ```r
#' literal <- public_suffix(hosts, wildcard_parent = "literal")
#' implied <- public_suffix(hosts, wildcard_parent = "implied")
#' hosts[which(is.na(literal) != is.na(implied) | literal != implied)]
#' ```
#'
#' @return A character vector with `length(domain)`, preserving the names of
#'   `domain`. Other attributes are dropped.
#' @seealso [registrable_domain()], [is_public_suffix()], [suffix_extract()],
#'   [public_suffix_rule()]
#' @examples
#' public_suffix("www.example.com")
#' public_suffix("example.co.uk")
#' public_suffix("example.com.")
#' public_suffix("madeuptld", unknown = "na")
#' public_suffix("kobe.jp")
#' public_suffix("kobe.jp", wildcard_parent = "implied")
#' @export
public_suffix <- function(
  domain,
  section = "all",
  output = "ascii",
  unknown = "default",
  invalid = "na",
  engine = psl_default_engine(),
  wildcard_parent = "literal"
) {
  psl_query_vector(
    domain,
    "public_suffix",
    section,
    output,
    unknown,
    invalid,
    engine,
    wildcard_parent
  )
}

#' Registrable domain of a host
#'
#' Returns the registrable domain (eTLD+1) of each host: its public suffix plus
#' one host label to the left. It is `NA` when no such label exists (the host is
#' itself a public suffix) or when the public suffix is `NA`.
#'
#' @inheritParams public_suffix
#' @inheritSection public_suffix Input contract
#' @inheritSection public_suffix The parent of a wildcard
#' @return A character vector with `length(domain)`, preserving the names of
#'   `domain`. Other attributes are dropped.
#' @seealso [public_suffix()], [is_public_suffix()], [suffix_extract()]
#' @examples
#' registrable_domain("www.example.co.uk")
#' registrable_domain("com")
#' registrable_domain("foo.madeuptld", unknown = "na")
#' @export
registrable_domain <- function(
  domain,
  section = "all",
  output = "ascii",
  unknown = "default",
  invalid = "na",
  engine = psl_default_engine(),
  wildcard_parent = "literal"
) {
  psl_query_vector(
    domain,
    "registrable_domain",
    section,
    output,
    unknown,
    invalid,
    engine,
    wildcard_parent
  )
}

#' Is a host itself a public suffix?
#'
#' `TRUE` exactly when the valid canonical host equals its own public suffix
#' under the selected policy. Returns `NA` whenever [public_suffix()] would
#' return `NA` (missing or invalid input, or an unresolved host under
#' `unknown = "na"`). Under the default `unknown = "default"`, an unlisted
#' single label such as `"madeuptld"` is `TRUE` via the implicit `*` rule; ask
#' `unknown = "na"` to test explicit membership instead.
#'
#' @inheritParams public_suffix
#' @inheritSection public_suffix Input contract
#' @inheritSection public_suffix The parent of a wildcard
#' @return A logical vector with `length(domain)`, preserving the names of
#'   `domain`.
#' @seealso [public_suffix()]
#' @examples
#' is_public_suffix("com")
#' is_public_suffix("example.com")
#' is_public_suffix("madeuptld")
#' is_public_suffix("madeuptld", unknown = "na")
#' @export
is_public_suffix <- function(
  domain,
  section = "all",
  unknown = "default",
  invalid = "na",
  engine = psl_default_engine(),
  wildcard_parent = "literal"
) {
  opts <- resolve_common_opts(section, unknown, invalid, wildcard_parent)

  cols <- psl_query_cols(
    engine,
    domain,
    opts$section,
    opts$unknown,
    opts$invalid,
    opts$wildcard_parent,
    fields = "public_suffix"
  )
  out <- rep(NA, length(domain))
  resolved <- !is.na(cols$public_suffix)
  out[resolved] <- cols$ps_start[resolved] == 1L
  name_like(out, domain)
}

# Slice the registrant label and subdomain straight out of the canonical core
# using the byte offsets from the matcher, replacing a per-row `strsplit`. In a
# core `subdomain.domain.suffix`, `rd_start` points at the registrable domain
# (`domain.suffix`) and `ps_start` at the suffix, so the registrant label spans
# `[rd_start, ps_start - 2]` (dropping the dot at `ps_start - 1`) and the
# subdomain is `[1, rd_start - 2]`. A registrable domain starting at position 1
# has no subdomain (`""`), matching the old `cut > 1` rule. Returns a two-column
# list (`domain`, `subdomain`), both NA where there is no registrable domain.
psl_slice_registrant <- function(cols) {
  n <- length(cols$input)
  domain_label <- rep(NA_character_, n)
  subdomain <- rep(NA_character_, n)
  has_rd <- !is.na(cols$registrable_domain)
  if (any(has_rd)) {
    core_rd <- cols$core[has_rd]
    rd0 <- cols$rd_start[has_rd]
    ps0 <- cols$ps_start[has_rd]
    domain_label[has_rd] <- substr(core_rd, rd0, ps0 - 2L)
    subdomain[has_rd] <- ifelse(rd0 > 1L, substr(core_rd, 1L, rd0 - 2L), "")
  }
  list(domain = domain_label, subdomain = subdomain)
}

#' Split hosts into subdomain, registrant label, and public suffix
#'
#' @inheritParams public_suffix
#' @inheritSection public_suffix Input contract
#' @inheritSection public_suffix The parent of a wildcard
#' @return A base [data.frame] with one row per input and columns, in order:
#'   `input` (original, unchanged), `host` (canonical host in `output` form),
#'   `subdomain` (labels left of the registrable domain; `""` when none),
#'   `domain` (the single registrant label left of the suffix), `suffix` (the
#'   public suffix), and `registrable_domain` (eTLD+1). `domain`, `subdomain`,
#'   and `registrable_domain` are `NA` when the host is itself a public suffix.
#'   If public-suffix resolution is `NA`, every derived column except `input`
#'   and a successfully normalized `host` is `NA`. Zero-length input returns a
#'   zero-row frame; all-invalid input keeps one row per input. Root dots are
#'   preserved on `host`, `suffix`, and `registrable_domain` only.
#' @seealso [public_suffix()], [public_suffix_rule()]
#' @examples
#' suffix_extract("www.example.co.uk")
#' suffix_extract(c("example.com", "com", NA))
#' @export
suffix_extract <- function(
  domain,
  section = "all",
  output = "ascii",
  unknown = "default",
  invalid = "na",
  engine = psl_default_engine(),
  wildcard_parent = "literal"
) {
  opts <- resolve_common_opts(section, unknown, invalid, wildcard_parent)
  output <- check_choice(output, c("ascii", "unicode"), "output")

  cols <- psl_query_cols(
    engine,
    domain,
    opts$section,
    opts$unknown,
    opts$invalid,
    opts$wildcard_parent,
    fields = c("public_suffix", "registrable_domain")
  )
  host <- cols$host_ascii
  suffix <- restore_root_dot(cols$public_suffix, cols$had_dot)
  registrable <- restore_root_dot(cols$registrable_domain, cols$had_dot)
  parts <- psl_slice_registrant(cols)
  domain_label <- parts$domain
  subdomain <- parts$subdomain

  if (identical(output, "unicode")) {
    # One pooled puny_decode() crossing for all five columns: suffix,
    # registrable, and host share A-labels heavily, so decode distinct values
    # just once.
    decoded <- decode_ascii_pool(
      host,
      suffix,
      registrable,
      domain_label,
      subdomain
    )
    host <- decoded[[1L]]
    suffix <- decoded[[2L]]
    registrable <- decoded[[3L]]
    domain_label <- decoded[[4L]]
    subdomain <- decoded[[5L]]
  }

  data.frame(
    input = cols$input,
    host = host,
    subdomain = subdomain,
    domain = domain_label,
    suffix = suffix,
    registrable_domain = registrable,
    stringsAsFactors = FALSE
  )
}

#' Inspect the prevailing PSL rule for each host
#'
#' @inheritParams public_suffix
#' @inheritSection public_suffix Input contract
#' @inheritSection public_suffix The parent of a wildcard
#' @return A base [data.frame] with one row per input and columns, in order:
#'   `input` (original), `host_ascii` (canonical A-label host), `rule` (the
#'   canonical rule including `*.` or `!`, `"*"` for the implicit default),
#'   `kind` (`"normal"`, `"wildcard"`, `"exception"`, or `"default"`),
#'   `rule_section` (`"icann"`, `"private"`, or `NA` for the default/no result),
#'   and `public_suffix_ascii` (the derived A-label public suffix). Under
#'   `wildcard_parent = "implied"` the rule for `kobe.jp` is `*.kobe.jp`, the
#'   one in the list, with `kind` `"wildcard"`. Invalid rows
#'   are `NA` in every derived column. A valid host left unresolved by
#'   `unknown = "na"` keeps `host_ascii` while the rule and suffix columns are
#'   `NA`. An exception `rule` retains its `!` for auditability. Zero-length
#'   input returns a zero-row frame; all-invalid input keeps one row per input.
#' @seealso [public_suffix()], [suffix_extract()]
#' @examples
#' public_suffix_rule("www.example.co.uk")
#' public_suffix_rule("madeuptld")
#' @export
public_suffix_rule <- function(
  domain,
  section = "all",
  unknown = "default",
  invalid = "na",
  engine = psl_default_engine(),
  wildcard_parent = "literal"
) {
  opts <- resolve_common_opts(section, unknown, invalid, wildcard_parent)

  cols <- psl_query_cols(
    engine,
    domain,
    opts$section,
    opts$unknown,
    opts$invalid,
    opts$wildcard_parent,
    fields = c("public_suffix", "registrable_domain", "rule")
  )
  data.frame(
    input = cols$input,
    host_ascii = cols$host_ascii,
    rule = cols$rule,
    kind = cols$kind,
    rule_section = cols$rule_section,
    public_suffix_ascii = restore_root_dot(cols$public_suffix, cols$had_dot),
    stringsAsFactors = FALSE
  )
}
