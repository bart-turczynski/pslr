# Injectable HTTP transport (freshness v2).
#
# Conditional refresh needs more than "a file appeared on disk": it has to read
# the status code to tell a `304` from a `200`, read `ETag` / `Last-Modified` /
# `Cache-Control` off the response, and know the effective URL a redirect chain
# landed on. The v1 downloader seam returned only a path, so none of that could
# be threaded through it. This file replaces it with a request/response
# contract:
#
#     transport(request) -> psl_transport_response
#
# `psl_curl_transport()` is the production adapter; `curl` stays in `Suggests`
# and is reached through `requireNamespace()`. Tests inject their own function
# through the `pslr.transport` option and never touch the network.
#
# A transport follows no redirect: a `3xx` comes back as an ordinary response
# carrying its `location` header, and the caller decides whether that hop is
# allowed. The redirect policy itself -- HTTPS only, same-origin, at most five
# hops, validator scoping -- belongs to the URL layer, not here.

# ---------------------------------------------------------------------------
# Seams
# ---------------------------------------------------------------------------

# Stable user agent identifying the client to the upstream endpoint, as the
# official download guidance asks.
psl_user_agent <- function() {
  sprintf("pslr/%s", as.character(utils::packageVersion("pslr")))
}

# Seconds allowed for the connect phase and for the whole transfer. Separate
# because a reachable-but-slow server and an unreachable one deserve different
# ceilings; both are options so a test can drive them without waiting.
psl_connect_timeout <- function() getOption("pslr.connect_timeout", 10)

psl_total_timeout <- function() getOption("pslr.timeout", 60)

# The transport in force. Tests replace it wholesale; production gets `curl`.
psl_transport <- function() {
  transport <- getOption("pslr.transport", psl_curl_transport)
  if (!is.function(transport)) {
    stop("`pslr.transport` must be a function of one request.", call. = FALSE)
  }
  transport
}

# ---------------------------------------------------------------------------
# Headers
# ---------------------------------------------------------------------------

# Fields that hold an entity tag: the response's ETag and the request's
# If-None-Match. RFC 9110 lets an entity tag carry obs-text (bytes 0x80-0xFF),
# so these keep their exact bytes.
psl_entity_tag_fields <- c("etag", "if-none-match")

# Fields that hold an HTTP-date, which is ASCII by definition.
psl_date_validator_fields <- c("last-modified", "if-modified-since")

# Validator fields a response sends once. Repeated, neither value can be told
# from the other, so the field is unusable.
psl_singleton_validator_fields <- c("etag", "last-modified")

psl_empty_headers <- function() {
  out <- character()
  names(out) <- character()
  out
}

# Normalize headers to a named character vector with lowercase field names.
# Accepts the named list `curl::parse_headers_list()` returns as well as a
# plain named character vector, so a test double can hand over either; a list
# is flattened into one value per element first, so both shapes read the same.
# Repeated fields collapse into one comma-separated value, which is how HTTP
# defines a repeated field anyway. A repeated ETag or Last-Modified is the
# exception: it names one value, so it is dropped as unusable (PSLR-tiugfvxh).
#
# A name or value that is not valid UTF-8 is reduced to ASCII first, so server
# bytes reach no string function that would fail on them. An entity tag is
# the exception: pslr stores it and sends it back byte for byte
# (R/validator-policy.R), and an escaped one would never match on the server,
# so it is marked as "bytes" -- no paste, regex or curl call then re-encodes
# or chokes on it. A Last-Modified that is not ASCII is no HTTP-date, and is
# dropped as unusable (PSLR-mlnfdltl, PSLR-tiugfvxh). So is a Location that is
# not valid UTF-8, with every other one beside it: escaped, it would name
# another address (#27).
psl_normalize_headers <- function(headers) {
  if (is.null(headers) || !length(headers)) {
    return(psl_empty_headers())
  }
  if (is.list(headers)) {
    values <- as.character(unlist(headers, use.names = FALSE))
    names(values) <- rep(names(headers), lengths(headers))
    headers <- values
  }
  if (!is.character(headers) || is.null(names(headers))) {
    stop("Headers must be a named character vector.", call. = FALSE)
  }
  fields <- psl_ascii_lower(
    psl_trim_space(psl_escape_invalid_utf8(names(headers)))
  )
  values <- psl_trim_bytes(unname(headers))
  singleton <- fields %in% psl_singleton_validator_fields
  repeated <- singleton & fields %in% fields[duplicated(fields)]
  location <- fields == "location"
  garbled <- (fields %in% psl_date_validator_fields & !psl_is_ascii(values)) |
    (location & !all(validUTF8(values[location])))
  keep <- !repeated & !garbled
  fields <- fields[keep]
  values <- values[keep]
  if (!length(fields)) {
    return(psl_empty_headers())
  }
  tag <- fields %in% psl_entity_tag_fields
  Encoding(values[tag]) <- "bytes"
  values[!tag] <- psl_escape_invalid_utf8(values[!tag])
  unique_fields <- unique(fields)
  out <- vapply(
    unique_fields,
    \(field) toString(values[fields == field]),
    character(1)
  )
  names(out) <- unique_fields
  out
}

# `x` without leading or trailing whitespace, matched byte by byte so a value
# that is not valid UTF-8 keeps every other byte as it was. A byte-wise
# substitution drops the encoding mark, so it is put back: a UTF-8 Location
# must stay UTF-8 in a session that is not.
psl_trim_bytes <- function(x) {
  out <- gsub("^[ \t\r\n]+|[ \t\r\n]+$", "", x, useBytes = TRUE)
  Encoding(out) <- Encoding(x)
  out
}

# trimws(x), in time in line with the length of the text. The lookbehind lets
# the second pattern start only at the first character of a run, which is where
# the leftmost match of trimws()'s own pattern starts, so the results are equal,
# errors on unreadable text included. psl_trim_bytes() is for the bytes a server
# sent, before they are known to be text.
psl_trim_space <- function(x) {
  x <- sub("^[ \t\r\n]+", "", x, perl = TRUE)
  sub("(?<![ \t\r\n])[ \t\r\n]+$", "", x, perl = TRUE)
}

# Does each element of `x` hold only ASCII bytes?
psl_is_ascii <- function(x) {
  ascii <- vapply(x, \(v) all(charToRaw(v) < as.raw(0x80)), logical(1))
  unname(ascii)
}

# One header value, or `NA` when the field is absent.
psl_response_header <- function(response, name) {
  headers <- response$headers
  name <- psl_ascii_lower(name)
  if (!length(headers) || !name %in% names(headers)) {
    return(NA_character_)
  }
  unname(headers[[name]])
}

# A field name must be an HTTP token and a value must contain no CR, LF, NUL,
# or other ASCII control character: a header pslr *sends* is assembled from
# stored state, and an unchecked control character there is request splitting.
# Values are also capped, matching the validator size rule. The control check
# is the validator rule itself (psl_has_control_bytes()), so a value that is
# not valid UTF-8 -- an obs-text entity tag -- is read byte by byte, and one
# that is valid UTF-8 is also refused a C1 control (PSLR-tiugfvxh).
psl_check_request_headers <- function(headers) {
  if (!length(headers)) {
    return(invisible(NULL))
  }
  if (!is.character(headers) || is.null(names(headers))) {
    stop("`headers` must be a named character vector.", call. = FALSE)
  }
  if (anyNA(headers) || anyNA(names(headers))) {
    stop("`headers` must not contain missing values.", call. = FALSE)
  }
  if (!all(grepl("^[A-Za-z0-9!#$%&'*+.^_`|~-]+$", names(headers)))) {
    stop("`headers` names must be HTTP tokens.", call. = FALSE)
  }
  if (any(vapply(headers, psl_has_control_bytes, logical(1)))) {
    stop("`headers` values must not contain control characters.", call. = FALSE)
  }
  if (any(nchar(headers, type = "bytes") > 8192L)) {
    stop("`headers` values must be at most 8192 bytes.", call. = FALSE)
  }
  invisible(NULL)
}

# ---------------------------------------------------------------------------
# Request
# ---------------------------------------------------------------------------

psl_check_positive_number <- function(value, what) {
  ok <- is.numeric(value) &&
    length(value) == 1L &&
    !is.na(value) &&
    is.finite(value) &&
    value > 0
  if (!ok) {
    stop(sprintf("`%s` must be a single positive number.", what), call. = FALSE)
  }
  invisible(NULL)
}

psl_check_flag <- function(value, what) {
  if (!is.logical(value) || length(value) != 1L || is.na(value)) {
    stop(sprintf("`%s` must be a single TRUE or FALSE.", what), call. = FALSE)
  }
  invisible(NULL)
}

psl_check_string <- function(value, what) {
  ok <- is.character(value) &&
    length(value) == 1L &&
    !is.na(value) &&
    nzchar(value)
  if (!ok) {
    stop(
      sprintf("`%s` must be a single non-empty string.", what),
      call. = FALSE
    )
  }
  invisible(NULL)
}

# Construct one validated transport request. `destfile` is where a response
# body is staged; the caller owns that path and its cleanup, because a body
# only becomes a snapshot after full validation.
new_psl_transport_request <- function(
  url,
  destfile,
  ...,
  headers = psl_empty_headers(),
  connect_timeout = psl_connect_timeout(),
  timeout = psl_total_timeout(),
  max_bytes = psl_max_source_bytes()
) {
  psl_check_empty_dots(...)
  request <- list(
    url = url,
    destfile = destfile,
    headers = psl_normalize_headers(headers),
    connect_timeout = connect_timeout,
    timeout = timeout,
    max_bytes = max_bytes
  )
  validate_psl_transport_request(structure(
    request,
    class = "psl_transport_request"
  ))
}

validate_psl_transport_request <- function(x) {
  if (!inherits(x, "psl_transport_request")) {
    stop("`request` must be a psl_transport_request.", call. = FALSE)
  }
  psl_check_string(x$url, "url")
  psl_check_string(x$destfile, "destfile")
  psl_check_request_headers(x$headers)
  psl_check_positive_number(x$connect_timeout, "connect_timeout")
  psl_check_positive_number(x$timeout, "timeout")
  psl_check_positive_number(x$max_bytes, "max_bytes")
  x
}

# ---------------------------------------------------------------------------
# Response
# ---------------------------------------------------------------------------

# Construct one validated transport response. `body_path` is `NA` whenever
# there is no body to read -- a `304` carries none by definition -- so a caller
# never has to distinguish "empty file" from "no body".
new_psl_transport_response <- function(
  status,
  ...,
  headers = psl_empty_headers(),
  effective_url = NA_character_,
  body_path = NA_character_,
  bytes_downloaded = 0L
) {
  psl_check_empty_dots(...)
  response <- list(
    status = psl_as_count(status),
    headers = psl_normalize_headers(headers),
    effective_url = effective_url,
    body_path = body_path,
    bytes_downloaded = psl_as_count(bytes_downloaded)
  )
  validate_psl_transport_response(structure(
    response,
    class = "psl_transport_response"
  ))
}

psl_check_optional_string <- function(value, what) {
  ok <- is.character(value) && length(value) == 1L
  if (!ok) {
    stop(
      sprintf("`%s` must be a single string or NA.", what),
      call. = FALSE
    )
  }
  invisible(NULL)
}

# Any three digits. A status from 600 on is invalid and counts as a failure of
# the server (RFC 9110, 15), which is for `psl_response_class()` to say.
psl_check_response_status <- function(status) {
  ok <- is.integer(status) &&
    length(status) == 1L &&
    !is.na(status) &&
    status >= 100L &&
    status <= 999L
  if (!ok) {
    stop("`status` must be a single HTTP status code.", call. = FALSE)
  }
  invisible(NULL)
}

validate_psl_transport_response <- function(x) {
  if (!inherits(x, "psl_transport_response")) {
    stop("A transport must return a psl_transport_response.", call. = FALSE)
  }
  psl_check_response_status(x$status)
  psl_check_optional_string(x$effective_url, "effective_url")
  psl_check_optional_string(x$body_path, "body_path")
  count_ok <- is.integer(x$bytes_downloaded) &&
    length(x$bytes_downloaded) == 1L &&
    !is.na(x$bytes_downloaded) &&
    x$bytes_downloaded >= 0L
  if (!count_ok) {
    stop("`bytes_downloaded` must be a non-negative count.", call. = FALSE)
  }
  x
}

# ---------------------------------------------------------------------------
# Status classification
# ---------------------------------------------------------------------------

# Only `200` and `304` are successful refresh responses. Everything else --
# including a redirect the caller chose not to follow -- is classified here and
# acted on by the refresh state machine.
psl_response_class <- function(response) {
  status <- response$status
  if (identical(status, 200L)) {
    return("ok")
  }
  if (identical(status, 304L)) {
    return("not_modified")
  }
  if (status >= 300L && status < 400L) {
    return("redirect")
  }
  "failure"
}

# `Retry-After`, honored only where it is meaningful: a server asking a client
# to back off answers `429` or `503`.
psl_response_retry_after <- function(response) {
  if (!response$status %in% c(429L, 503L)) {
    return(NA_integer_)
  }
  psl_delta_seconds(psl_response_header(response, "retry-after"))
}

# Turn a non-successful response into the classed HTTP error, preserving a
# valid `Retry-After`. Returns the classification for `200` and `304`.
psl_require_response_status <- function(response, request_url = NA_character_) {
  classification <- psl_response_class(response)
  if (classification %in% c("ok", "not_modified")) {
    return(classification)
  }
  stop(psl_refresh_http_status_error(
    response$status,
    retry_after = psl_response_retry_after(response),
    request_url = request_url,
    effective_url = response$effective_url
  ))
}

# ---------------------------------------------------------------------------
# curl adapter
# ---------------------------------------------------------------------------

# Coarse reason token for a libcurl failure. The raw libcurl message is
# deliberately dropped rather than attached to the condition: it is the one
# string in this layer that can quote server-supplied text, and refresh errors
# must never carry transport traces. The token still tells timeout, DNS, TLS,
# and connection failures apart. The message is reduced to ASCII first, with
# every other byte written as `<xx>`: quoted server bytes need not be valid
# UTF-8, and both the lowercasing and the matching fail on such input
# (PSLR-ejksqarh).
#
# `class` is the condition's class. curl >= 6.0.0 names the libcurl error code
# there (`curl_error_couldnt_resolve_host`), and a code with a token of its own
# decides the reason outright. Otherwise the message decides, with the host
# names it quotes taken out first: a host can come from a redirect target, and
# "Could not resolve host: filesize.example" is a DNS failure, not a size limit
# (PSLR-mlnfdltl).
#
# The only callback pslr sets is the one that stops at the size ceiling.
psl_curl_reason <- function(message, class = character()) {
  codes <- c(
    limit = "^curl_error_(filesize_exceeded|aborted_by_callback)$",
    timeout = "^curl_error_operation_timedout$",
    dns = "^curl_error_couldnt_resolve_(host|proxy)$",
    tls = "^curl_error_(ssl_|peer_failed_verification$|use_ssl_failed$)",
    connect = "^curl_error_couldnt_connect$"
  )
  hit <- names(codes)[vapply(codes, \(re) any(grepl(re, class)), logical(1))]
  if (length(hit)) {
    return(hit[[1L]])
  }
  # Read as Latin-1, not in the session's encoding, which on Windows can drop
  # the top bit of a byte or stop on it (#27).
  message <- iconv(message, from = "latin1", to = "ASCII", sub = "byte")
  message <- psl_curl_strip_hosts(psl_ascii_lower(message))
  patterns <- c(
    limit = "file ?size|maximum file size|callback",
    timeout = "timed out|timeout|operation too slow",
    dns = "resolve host|resolve proxy|name or service not known",
    tls = "ssl|tls|certificate|handshake",
    connect = "connect|connection refused|network is unreachable"
  )
  hit <- names(patterns)[vapply(patterns, grepl, logical(1), x = message)]
  if (length(hit)) hit[[1L]] else "transport"
}

# A lowercased libcurl message without the host names it quotes: every
# bracketed span (curl writes the host as `[host]`, after the strerror text in
# curl 5.x and ahead of its `:` detail line from 6.0.0), every quoted span
# (libcurl quotes hosts and URLs, as in "proxy syntax in 'http://...'"; an
# apostrophe inside a word such as "Couldn't" opens none), and the bare token
# right after "host:", "proxy:", "resolve host", "host name", "subject name",
# "connect to" or "connection to". Parenthesized detail such as
# "(Connection timed out)" or "(SSL_ERROR_SYSCALL)" stays: it names the reason.
psl_curl_strip_hosts <- function(message) {
  message <- gsub("\\[[^]]*\\]", "", message)
  message <- gsub("(^|[^[:alnum:]])('[^']*'|\"[^\"]*\")", "\\1", message)
  markers <- paste0(
    "(host:|proxy:|resolve host|host name|subject name|connect to|",
    "connection to)"
  )
  token <- "(\\([^)]*\\)|[^[:space:]]+)"
  gsub(paste0(markers, "[[:space:]]+", token), "\\1", message)
}

# Build the libcurl handle for one request. No automatic retries are configured
# anywhere: a failed refresh is reported, never silently repeated.
#
# The body is asked for and stored as the server holds it. A `NULL`
# `accept_encoding` also stops libcurl from decoding one that comes encoded
# anyway, so the bytes received are the bytes written. The progress callback
# stops the transfer at the ceiling also when the server does not announce a
# size, where `maxfilesize_large` does nothing before libcurl 8.4.0. It calls
# `on_limit()` first, because curl reports a stopped transfer as an interrupt.
psl_curl_handle <- function(request, on_limit = \() NULL) {
  handle <- curl::new_handle(
    followlocation = FALSE,
    connecttimeout = as.numeric(request$connect_timeout),
    timeout = as.numeric(request$timeout),
    maxfilesize_large = as.numeric(request$max_bytes),
    useragent = psl_user_agent(),
    accept_encoding = NULL,
    noprogress = FALSE,
    progressfunction = function(down, up) {
      within <- down[[2L]] <= request$max_bytes
      if (!within) {
        on_limit()
      }
      within
    }
  )
  if (length(request$headers)) {
    curl::handle_setheaders(handle, .list = as.list(request$headers))
  }
  handle
}

# The production transport. Every failure leaves the response contract intact:
# either a validated `psl_transport_response`, or a classed refresh error.
psl_curl_transport <- function(request) {
  validate_psl_transport_request(request)
  if (!requireNamespace("curl", quietly = TRUE)) {
    stop(psl_refresh_transport_error(
      paste0(
        "psl_refresh() needs the 'curl' package to download lists. Run ",
        "install.packages(\"curl\")."
      ),
      reason = "no_transport",
      request_url = request$url
    ))
  }
  limit <- new.env(parent = emptyenv())
  limit$over <- FALSE
  handle <- psl_curl_handle(request, on_limit = \() limit$over <- TRUE)
  # An interrupt that is not ours is the user's, and goes on.
  fetched <- withCallingHandlers(
    tryCatch(
      curl::curl_fetch_disk(request$url, request$destfile, handle = handle),
      error = function(cnd) psl_curl_failed(cnd, request)
    ),
    interrupt = \(cnd) if (limit$over) psl_curl_over_limit(request)
  )
  psl_curl_response(fetched, request)
}

# Stop because the body is larger than the ceiling.
psl_curl_over_limit <- function(request) {
  psl_unlink(request$destfile)
  stop(psl_refresh_response_limit_error(
    NA_real_,
    request$max_bytes,
    request_url = request$url
  ))
}

# Translate a libcurl failure into the classed error it belongs to. A transfer
# aborted by the size ceiling is a response-limit failure, not a generic
# transport one.
psl_curl_failed <- function(cnd, request) {
  psl_unlink(request$destfile)
  reason <- psl_curl_reason(conditionMessage(cnd), class(cnd))
  if (identical(reason, "limit")) {
    psl_curl_over_limit(request)
  }
  stop(psl_refresh_transport_error(
    sprintf("Refresh transport failed (%s).", reason),
    reason = reason,
    request_url = request$url
  ))
}

# Assemble the response, enforcing the ceiling once more on what actually
# landed on disk.
psl_curl_response <- function(fetched, request) {
  status <- as.integer(fetched$status_code)
  size <- file.size(request$destfile)
  size <- if (length(size) != 1L || is.na(size)) 0 else as.numeric(size)
  if (size > request$max_bytes) {
    psl_unlink(request$destfile)
    stop(psl_refresh_response_limit_error(
      size,
      request$max_bytes,
      request_url = request$url
    ))
  }
  # A `304` has no body by definition; libcurl still opened the staging file.
  has_body <- !identical(status, 304L)
  if (!has_body) {
    psl_unlink(request$destfile)
  }
  new_psl_transport_response(
    status = status,
    headers = psl_normalize_headers(psl_curl_headers(fetched$headers)),
    effective_url = fetched$url,
    body_path = if (has_body) request$destfile else NA_character_,
    bytes_downloaded = if (has_body) as.integer(size) else 0L
  )
}

# The response's header block as the named list curl::parse_headers_list()
# returns, each value holding the bytes the server sent. That function matches
# the whole block as one string, and under a UTF-8 ctype one header byte that
# is not valid UTF-8 makes it return an empty list: ETag, Last-Modified and
# Retry-After vanish with it. Under the C ctype every byte is a character of
# its own, so a block holding any byte at or above 0x80 is parsed there,
# header by header, and psl_normalize_headers() deals with the bytes of each
# header on its own: a header that is valid UTF-8 is read exactly as sent. An
# all-ASCII block, the usual case, is parsed without touching the session's
# locale (PSLR-mlnfdltl). libcurl puts the trailers of a chunked response into
# a block of their own at the end, so the block to read is the last one that
# starts with a status line.
psl_curl_headers <- function(headers) {
  if (is.raw(headers) && any(headers >= as.raw(0x80))) {
    ctype <- Sys.getlocale("LC_CTYPE")
    on.exit(Sys.setlocale("LC_CTYPE", ctype), add = TRUE)
    Sys.setlocale("LC_CTYPE", "C")
  }
  blocks <- curl::parse_headers(headers, multiple = TRUE)
  responses <- Filter(\(block) startsWith(block[1L], "HTTP/"), blocks)
  if (length(responses)) {
    headers <- paste(responses[[length(responses)]], collapse = "\r\n")
  }
  curl::parse_headers_list(headers)
}

# Perform one request through the transport in force and validate what came
# back, so an injected transport cannot hand a malformed response to the
# refresh state machine.
psl_transport_fetch <- function(request) {
  validate_psl_transport_request(request)
  validate_psl_transport_response(psl_transport()(request))
}
