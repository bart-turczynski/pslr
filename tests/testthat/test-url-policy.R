# Every test here is fully offline: URL policy is pure string work, and the
# redirect tests drive a scripted transport injected through the
# `pslr.transport` option. Nothing in this file opens a socket.

# The scripted transport for a chain of hops. `location` adds the header a
# redirect needs, every hop but a `304` carries a body, and anything past the
# end of the script answers 200.
local_scripted_transport <- function(script, .env = parent.frame()) {
  steps <- lapply(script, function(hop) {
    list(
      status = hop$status,
      headers = c(psl_empty_headers(), location = hop$location),
      body = "body"
    )
  })
  local_fake_transport(steps, then = list(body = "body"), .env = .env)
}

# The address of every request the scripted transport saw.
request_urls <- function(state) {
  vapply(state$requests, \(request) request$url, character(1))
}

# ---------------------------------------------------------------------------
# Normalization
# ---------------------------------------------------------------------------

test_that("normalization lowercases the scheme and the host", {
  expect_equal(
    psl_normalize_source_url("HTTPS://PubliCSuffix.ORG/list/psl.dat"),
    "https://publicsuffix.org/list/psl.dat"
  )
})

test_that("normalization removes the default https port only", {
  expect_equal(
    psl_normalize_source_url("https://example.org:443/list.dat"),
    "https://example.org/list.dat"
  )
  expect_equal(
    psl_normalize_source_url("https://example.org:8443/list.dat"),
    "https://example.org:8443/list.dat"
  )
})

test_that("normalization turns an empty path into a root path", {
  expect_equal(
    psl_normalize_source_url("https://example.org"),
    "https://example.org/"
  )
  expect_equal(
    psl_normalize_source_url("https://example.org:443"),
    "https://example.org/"
  )
})

test_that("normalization preserves every other path byte verbatim", {
  expect_equal(
    psl_normalize_source_url("https://Example.ORG/List/%7Euser/PSL.dat"),
    "https://example.org/List/%7Euser/PSL.dat"
  )
  expect_equal(
    psl_normalize_source_url("https://example.org//a//b/"),
    "https://example.org//a//b/"
  )
  expect_equal(
    psl_normalize_source_url("https://example.org/%2e%2E/x"),
    "https://example.org/%2e%2E/x"
  )
})

test_that("normalized identity is what the source stream name hashes", {
  spellings <- c(
    "https://example.org:443/list.dat",
    "HTTPS://Example.ORG/list.dat"
  )
  names <- vapply(
    spellings,
    \(url) psl_source_stream_name(psl_normalize_source_url(url)),
    character(1)
  )

  expect_equal(unname(names[[2L]]), unname(names[[1L]]))
  expect_false(
    identical(
      names[[1L]],
      psl_source_stream_name(
        psl_normalize_source_url("https://example.org/List.dat")
      )
    )
  )
})

# ---------------------------------------------------------------------------
# Acceptance
# ---------------------------------------------------------------------------

test_that("a query string is rejected so a token cannot be persisted", {
  err <- expect_error(
    psl_normalize_source_url("https://example.org/list.dat?token=secret"),
    class = "pslr_refresh_url_policy_error"
  )

  expect_match(conditionMessage(err), "query string")
  expect_error(
    psl_normalize_source_url("https://example.org/list.dat?"),
    "query string"
  )
})

test_that("a fragment is rejected", {
  err <- expect_error(
    psl_normalize_source_url("https://example.org/list.dat#part"),
    class = "pslr_refresh_url_policy_error"
  )

  expect_match(conditionMessage(err), "fragment")
})

test_that("userinfo is rejected and redacted in the message", {
  err <- expect_error(
    psl_normalize_source_url("https://user:hunter2@example.org/list.dat"),
    class = "pslr_refresh_url_policy_error"
  )

  expect_match(conditionMessage(err), "credentials")
  expect_match(conditionMessage(err), "<redacted>@example.org", fixed = TRUE)
  expect_no_match(conditionMessage(err), "hunter2", fixed = TRUE)
  expect_no_match(err$request_url, "hunter2", fixed = TRUE)
})

test_that("a non-https scheme is rejected", {
  expect_error(
    psl_normalize_source_url("http://example.org/list.dat"),
    class = "pslr_refresh_url_policy_error"
  )
  expect_error(
    psl_normalize_source_url("ftp://example.org/list.dat"),
    "not an https URL"
  )
  expect_error(
    psl_normalize_source_url("file:///etc/passwd"),
    "not an https URL"
  )
})

test_that("a relative or malformed URL is rejected", {
  expect_error(
    psl_normalize_source_url("/list/psl.dat"),
    "not an absolute URL"
  )
  expect_error(
    psl_normalize_source_url("example.org/list.dat"),
    "not an absolute URL"
  )
  expect_error(
    psl_normalize_source_url("//example.org/list.dat"),
    class = "pslr_refresh_url_policy_error"
  )
})

test_that("a missing or unusable host is rejected", {
  expect_error(psl_normalize_source_url("https:///list.dat"), "usable host")
  expect_error(
    psl_normalize_source_url("https://example.org:80x/list.dat"),
    "usable host"
  )
  expect_error(
    psl_normalize_source_url("https://ex ample.org/list.dat"),
    class = "pslr_refresh_url_policy_error"
  )
})

test_that("a control character in the URL is rejected", {
  expect_error(
    psl_normalize_source_url("https://example.org/list\r\nX-Evil: 1"),
    "control characters"
  )
})

test_that("whitespace beyond ASCII is rejected in every session", {
  check <- function() {
    for (blank in c(
      "\u0085",
      "\u00a0",
      "\u202f",
      "\u2003",
      "\u2028",
      "\u3000"
    )) {
      url <- paste0("https://e.com/", blank)
      unmarked <- url
      Encoding(unmarked) <- "unknown"
      expect_error(psl_normalize_source_url(url), "control characters")
      expect_error(
        psl_normalize_source_url(unmarked),
        "control characters"
      )
      expect_identical(psl_redact_url(url), NA_character_)
    }
  }
  withr::with_locale(c(LC_CTYPE = "C"), check())
  local_utf8_ctype()
  check()
})

test_that("a URL that is not valid UTF-8 is a policy error", {
  local_utf8_ctype()
  local_pslr_clean()
  undefined <- "https://e.com/\x81"
  Encoding(undefined) <- "latin1"
  marked <- "https://e.com/\xff"
  Encoding(marked) <- "bytes"
  for (url in list("https://e.com/\xff", undefined, marked)) {
    expect_no_warning(
      expect_error(
        psl_refresh(url),
        "Refresh refused: the URL is not valid UTF-8.",
        class = "pslr_refresh_url_policy_error",
        fixed = TRUE
      )
    )
  }
})

test_that("a stray byte never brings a credential into the error", {
  local_utf8_ctype()
  for (url in c(
    "https://user:secret\xff@e.com/",
    "\xffhttps://user:secret@e.com/",
    "user:secret@e.com/\xff",
    "https://user:secret/\xff@e.com/"
  )) {
    cnd <- expect_error(
      psl_normalize_source_url(url),
      class = "pslr_refresh_url_policy_error"
    )
    expect_no_match(paste(format(cnd), collapse = "\n"), "secret")
    expect_identical(cnd$request_url, NA_character_)
  }
})

test_that("a stray byte is a policy error in a C session too", {
  withr::local_locale(c(LC_CTYPE = "C"))
  for (url in c("https://e.com/\xff", "https://user:secret\xff@e.com/")) {
    expect_error(
      psl_normalize_source_url(url),
      "the URL is not valid UTF-8",
      class = "pslr_refresh_url_policy_error",
      fixed = TRUE
    )
  }
  # Unmarked UTF-8 is still UTF-8 there.
  utf8 <- "https://e.com/\xc3\xbc"
  expect_identical(charToRaw(psl_normalize_source_url(utf8)), charToRaw(utf8))
})

test_that("no stray byte turns an address into another one (#27)", {
  # Windows drops the top bit of such a byte in a C session.
  urls <- vapply(
    0x80:0xff,
    \(byte) rawToChar(c(charToRaw("https://e.com/"), as.raw(byte))),
    character(1)
  )
  check <- function() {
    expect_identical(psl_readable_text(urls), rep(NA_character_, 128L))
  }
  withr::with_locale(c(LC_CTYPE = "C"), check())
  local_utf8_ctype()
  check()
})

test_that("readable text is marked UTF-8, whatever its mark was (#27)", {
  text <- "https://e.com/\u00f1"
  unmarked <- "https://e.com/\xc3\xb1"
  latin1 <- "https://e.com/\xf1"
  Encoding(latin1) <- "latin1"
  bytes <- unmarked
  Encoding(bytes) <- "bytes"
  check <- function() {
    readable <- psl_readable_text(c(
      a = "a.com",
      b = unmarked,
      c = latin1,
      d = bytes,
      e = text,
      f = NA
    ))
    expect_named(readable, letters[1:6])
    readable <- unname(readable)
    expect_identical(readable, c("a.com", rep(text, 4L), NA))
    expect_identical(
      Encoding(readable),
      c("unknown", rep("UTF-8", 4L), "unknown")
    )
    # The cache folder of an address does not depend on the mark: enc2utf8()
    # changes unmarked UTF-8 in a C session.
    expect_identical(
      psl_source_stream_name(psl_normalize_source_url(unmarked)),
      psl_source_stream_name(psl_normalize_source_url(text))
    )
  }
  withr::with_locale(c(LC_CTYPE = "C"), check())
  local_utf8_ctype()
  check()
})

test_that("Latin-1 bytes that have no character are not text", {
  local_utf8_ctype()
  for (byte in 0x80:0xff) {
    url <- rawToChar(c(charToRaw("https://e.com/"), as.raw(byte)))
    Encoding(url) <- "latin1"
    expect_identical(
      is.na(psl_readable_text(url)),
      byte %in% c(0x81, 0x8d, 0x8f, 0x90, 0x9d)
    )
  }
})

test_that("a valid URL is accepted in whatever encoding it is marked with", {
  local_utf8_ctype()
  utf8 <- "https://e.com/\u00fc"
  latin1 <- "https://e.com/\xfc"
  Encoding(latin1) <- "latin1"
  bytes <- utf8
  Encoding(bytes) <- "bytes"
  for (url in list(utf8, latin1, bytes)) {
    expect_identical(psl_normalize_source_url(url), utf8)
  }
})

test_that("a refused address never brings its login into the error", {
  # Accepted, because the URL grammar sees no login in them: the first has the
  # host "user" and the port 1, the second has the other address as its path.
  accepted <- c(
    "https://user:1/secret@e.test/",
    "https://e.test/https://user:secret@f.test/"
  )
  for (url in c(
    setdiff(secret_urls, accepted),
    "https://user:secret@e.test/"
  )) {
    cnd <- expect_error(
      psl_normalize_source_url(url),
      class = "pslr_refresh_url_policy_error"
    )
    expect_no_match(condition_text(cnd), "secret")
    expect_no_match(condition_text(cnd), "user")
  }
  for (url in accepted) {
    cnd <- psl_refresh_transport_error("Failed.", "dns", request_url = url)
    expect_identical(cnd$request_url, NA_character_)
  }
})

test_that("a refused redirect target never brings its login into the error", {
  current <- "https://lists.test/list.dat"
  for (url in c(secret_urls, "secret", "https://user:secret@f.test/")) {
    cnd <- expect_error(
      psl_redirect_target(current, url),
      class = "pslr_refresh_url_policy_error"
    )
    expect_no_match(condition_text(cnd), "secret")
  }
})

test_that("a non-string URL is rejected", {
  expect_error(psl_normalize_source_url(NA_character_), "single non-empty")
  expect_error(psl_normalize_source_url(""), "single non-empty")
  expect_error(psl_normalize_source_url(character()), "single non-empty")
  expect_error(psl_normalize_source_url(42), "single non-empty")
})

# ---------------------------------------------------------------------------
# Redirect targets
# ---------------------------------------------------------------------------

test_that("a redirect target may be absolute or root-relative", {
  current <- "https://example.org/list.dat"

  expect_equal(
    psl_redirect_target(current, "https://EXAMPLE.org:443/new.dat"),
    "https://example.org/new.dat"
  )
  expect_equal(
    psl_redirect_target(current, "/new/list.dat"),
    "https://example.org/new/list.dat"
  )
  expect_equal(
    psl_redirect_target(current, "//example.org/new.dat"),
    "https://example.org/new.dat"
  )
})

test_that("a cross-origin redirect target is refused", {
  current <- "https://example.org/list.dat"

  expect_error(
    psl_redirect_target(current, "https://evil.example/list.dat"),
    class = "pslr_refresh_url_policy_error"
  )
  expect_error(
    psl_redirect_target(current, "https://example.org:8443/list.dat"),
    "same-origin"
  )
  expect_error(
    psl_redirect_target(current, "//evil.example/list.dat"),
    "same-origin"
  )
})

test_that("a redirect to plain http is refused", {
  expect_error(
    psl_redirect_target(
      "https://example.org/list.dat",
      "http://example.org/list.dat"
    ),
    "not an https URL"
  )
})

test_that("an unresolvable or absent Location is refused", {
  current <- "https://example.org/a/list.dat"

  expect_error(psl_redirect_target(current, "new.dat"), "absolute URL")
  expect_error(
    psl_redirect_target(current, NA_character_),
    "without a usable Location"
  )
  expect_error(psl_redirect_target(current, ""), "without a usable Location")
})

test_that("a redirect to an address that is not valid UTF-8 is refused (#27)", {
  # Escaped, it named another address: https://example.org/li<b1>t.dat.
  local_utf8_ctype()
  headers <- psl_normalize_headers(c(
    Location = "/li\xb1t.dat",
    Server = "\xb1"
  ))
  expect_identical(headers, c(server = "<b1>"))
  # Nor is a second one followed instead.
  twice <- psl_normalize_headers(list(
    Location = c("/li\xb1t.dat", "/ok.dat")
  ))
  expect_length(twice, 0L)
  utf8 <- psl_normalize_headers(c(Location = "/li\xc3\xb1t.dat"))
  expect_identical(
    psl_redirect_target("https://example.org/list.dat", utf8[["location"]]),
    "https://example.org/li\u00f1t.dat"
  )
})

test_that("same-origin compares scheme, host, and port", {
  expect_true(psl_same_origin(
    "https://example.org/a",
    "https://example.org/b/c"
  ))
  expect_false(psl_same_origin(
    "https://example.org/a",
    "https://example.org:8443/a"
  ))
})

# ---------------------------------------------------------------------------
# Validator scope
# ---------------------------------------------------------------------------

test_that("a validator is scoped to the exact issuer URL", {
  validator <- c("If-None-Match" = "\"abc\"")

  expect_named(
    psl_scoped_validator_headers(
      "https://example.org/list.dat",
      validator,
      "https://example.org/list.dat"
    ),
    "if-none-match"
  )
  expect_length(
    psl_scoped_validator_headers(
      "https://example.org/list.dat",
      validator,
      "https://example.org/other.dat"
    ),
    0L
  )
  expect_length(
    psl_scoped_validator_headers(
      "https://example.org/list.dat",
      validator,
      NA_character_
    ),
    0L
  )
})

# ---------------------------------------------------------------------------
# Policy-driven fetch
# ---------------------------------------------------------------------------

test_that("a fetch normalizes the request URL before asking the transport", {
  state <- local_scripted_transport(list(list(status = 200L)))

  result <- psl_fetch_with_policy(
    "HTTPS://Example.ORG:443/list.dat",
    local_destfile()
  )

  expect_equal(result$request_url, "https://example.org/list.dat")
  expect_equal(result$effective_url, "https://example.org/list.dat")
  expect_equal(result$redirects, 0L)
  expect_equal(request_urls(state), "https://example.org/list.dat")
})

test_that("a fetch follows up to five same-origin hops one at a time", {
  script <- c(
    lapply(1:5, \(n) list(status = 302L, location = sprintf("/hop%d", n))),
    list(list(status = 200L))
  )
  state <- local_scripted_transport(script)

  result <- psl_fetch_with_policy(
    "https://example.org/list.dat",
    local_destfile()
  )

  expect_equal(result$redirects, 5L)
  expect_equal(result$response$status, 200L)
  expect_equal(result$request_url, "https://example.org/list.dat")
  expect_equal(result$effective_url, "https://example.org/hop5")
  expect_length(state$requests, 6L)
})

test_that("a sixth redirect is refused", {
  script <- lapply(1:6, \(n) list(status = 302L, location = sprintf("/h%d", n)))
  state <- local_scripted_transport(script)

  expect_error(
    psl_fetch_with_policy("https://example.org/list.dat", local_destfile()),
    class = "pslr_refresh_url_policy_error"
  )
  expect_length(state$requests, 6L)
})

test_that("a cross-origin redirect ends the fetch before the next request", {
  state <- local_scripted_transport(list(
    list(status = 301L, location = "https://evil.example/list.dat")
  ))
  destfile <- local_destfile()

  err <- expect_error(
    psl_fetch_with_policy("https://example.org/list.dat", destfile),
    class = "pslr_refresh_url_policy_error"
  )

  expect_match(conditionMessage(err), "same-origin")
  expect_length(state$requests, 1L)
  expect_false(file.exists(destfile))
})

test_that("a redirect to plain http ends the fetch", {
  state <- local_scripted_transport(list(
    list(status = 302L, location = "http://example.org/list.dat")
  ))

  expect_error(
    psl_fetch_with_policy("https://example.org/list.dat", local_destfile()),
    "not an https URL"
  )
  expect_length(state$requests, 1L)
})

test_that("a validator is sent when the target equals the issuer", {
  state <- local_scripted_transport(list(list(status = 304L)))

  result <- psl_fetch_with_policy(
    "https://example.org/list.dat",
    local_destfile(),
    validator_headers = c("If-None-Match" = "\"abc\""),
    validator_issuer = "https://example.org/list.dat"
  )

  expect_true(result$validator_sent)
  expect_equal(request_header(state, 1L, "if-none-match"), "\"abc\"")
})

test_that("a validator is never forwarded to a changed redirect target", {
  state <- local_scripted_transport(list(
    list(status = 302L, location = "/moved.dat"),
    list(status = 200L)
  ))

  result <- psl_fetch_with_policy(
    "https://example.org/list.dat",
    local_destfile(),
    validator_headers = c("If-None-Match" = "\"abc\""),
    validator_issuer = "https://example.org/list.dat"
  )

  expect_equal(request_header(state, 1L, "if-none-match"), "\"abc\"")
  expect_equal(request_header(state, 2L, "if-none-match"), NA_character_)
  expect_equal(result$effective_url, "https://example.org/moved.dat")
  expect_false(result$validator_sent)
})

test_that("a validator issued by another source URL is never sent", {
  state <- local_scripted_transport(list(list(status = 200L)))

  result <- psl_fetch_with_policy(
    "https://example.org/list.dat",
    local_destfile(),
    validator_headers = c("If-None-Match" = "\"abc\""),
    validator_issuer = "https://other.example/list.dat"
  )

  expect_false(result$validator_sent)
  expect_equal(request_header(state, 1L, "if-none-match"), NA_character_)
})

test_that("a fetch keeps sending the caller's own headers across hops", {
  state <- local_scripted_transport(list(
    list(status = 307L, location = "/moved.dat"),
    list(status = 200L)
  ))

  psl_fetch_with_policy(
    "https://example.org/list.dat",
    local_destfile(),
    headers = c("Accept" = "text/plain"),
    validator_headers = c("If-None-Match" = "\"abc\""),
    validator_issuer = "https://example.org/list.dat"
  )

  expect_equal(request_header(state, 2L, "accept"), "text/plain")
})

test_that("a fetch rejects an unknown request argument", {
  local_scripted_transport(list(list(status = 200L)))

  expect_error(
    psl_fetch_with_policy(
      "https://example.org/list.dat",
      local_destfile(),
      timeoot = 5
    ),
    class = "error"
  )
})

test_that("a URL with several faults is refused for the first one checked", {
  # Each URL repairs the fault the one before it was refused for.
  faults <- c(
    "ftp://u:p@bad_host_/a b?q#f" = "whitespace or control characters",
    "ftp://u:p@bad_host_/a?q#f" = "is not an https URL",
    "https://u:p@bad_host_/a?q#f" = "must not embed credentials",
    "https://bad_host_/a?q#f" = "must not carry a fragment",
    "https://bad_host_/a?q" = "must not carry a query string",
    "https://bad_host_/a" = "has no usable host"
  )
  for (url in names(faults)) {
    err <- expect_error(
      psl_normalize_source_url(url),
      class = "pslr_refresh_url_policy_error"
    )
    expect_match(conditionMessage(err), faults[[url]], fixed = TRUE)
    expect_identical(err$request_url, psl_redact_url(url))
  }
})
