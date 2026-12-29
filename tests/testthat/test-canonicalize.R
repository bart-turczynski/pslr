# Input contract + canonicalization layer (PRD s5).

test_that("NA is missing, not invalid", {
  canon <- psl_canonicalize(c("example.com", NA, ""), invalid = "na")
  expect_identical(canon$status, c("ok", "na", "invalid"))
  # invalid = "error" ignores the NA and aborts only on the "" element.
  expect_error(
    psl_canonicalize(c("example.com", NA, ""), invalid = "error"),
    "position 3"
  )
})

test_that("the documented invalid host shapes are rejected", {
  bad <- c(
    "",
    "   ",
    ".com",
    "a..b",
    "a.b..",
    "example.com..",
    "http://example.com",
    "user@example.com",
    "example.com:80",
    "example.com/path",
    "[::1]",
    "::1",
    "a b.com",
    "a%b.com",
    "a+b.com",
    "a.com\n",
    "a.\n",
    "a\uff0fb.com", # a full-width slash
    "xn--zzzzzz.com" # no punycode
  )
  status <- psl_canonicalize(bad, invalid = "na")$status
  expect_true(all(status == "invalid"))
})

test_that("hyphens anywhere and underscores are part of a host (#42)", {
  # Pairs, not names, which a Latin-9 session cannot hold.
  pairs <- c(
    c("r3---sn-abc.googlevideo.com", "googlevideo.com"),
    c("ab--cd.com", "ab--cd.com"),
    c("-a.b-.com", "b-.com"),
    c("foo_bar.example.com", "example.com"),
    c("_dmarc.example.com", "example.com"),
    c("www.a_b.co.uk", "a_b.co.uk"),
    c("a\uff3fb.com", "a_b.com"), # a full-width underscore
    c("www.\u00fc_b.com", "xn--_b-wka.com"),
    c("_dmarc.\u00fc--b.com", "xn----b-goa.com")
  )
  host <- c(TRUE, FALSE)
  expect_identical(registrable_domain(pairs[host]), pairs[!host])
  expect_identical(public_suffix("www.my_site.ck"), "my_site.ck")
  # Rules are read alike.
  path <- write_test_list(c("ab--cd.com", "foo_bar.com"))
  engine <- psl_engine("path", path = path)
  expect_identical(
    public_suffix(c("x.ab--cd.com", "x.foo_bar.com"), engine = engine),
    c("ab--cd.com", "foo_bar.com")
  )
  expect_identical(nrow(psl_diff(engine, path)), 0L)
})

test_that("canonical dotted-decimal IPv4 literals are invalid", {
  ipv4 <- psl_canonicalize(
    c("1.2.3.4", "1.2.3.4.", "0.0.0.0", "255.255.255.255")
  )
  expect_true(all(ipv4$status == "invalid"))
})

test_that("an IPv4 address is invalid however it is written (#33)", {
  hosts <- c(
    "\uff11\uff10.0.0.1", # full-width digits
    "172.16.0\u30021", # ideographic full stop
    "1\uff0e2\uff613.4", # full-width and half-width stops
    "192.168.0.\u00b9", # superscript digit
    "\u2461.2.3.4", # circled digit
    "1\u00ad0.0.0.1", # soft hyphen
    "\uff11\uff10.0.0.1." # final dot
  )
  expect_identical(
    psl_canonicalize(hosts)$status,
    rep("invalid", length(hosts))
  )
  expect_true(all(is.na(public_suffix(hosts))))
  expect_true(all(is.na(registrable_domain(hosts))))
  expect_true(all(is.na(is_public_suffix(hosts))))
  expect_true(all(is.na(suffix_extract(hosts)[-1L])))
  expect_true(all(is.na(public_suffix_rule(hosts)[-1L])))
  for (host in hosts) {
    expect_error(registrable_domain(host, invalid = "error"), "Invalid host")
  }
  # As in ASCII, only the canonical form is an address.
  expect_identical(
    registrable_domain("\uff10\uff11.2.3.4"),
    registrable_domain("01.2.3.4")
  )
})

test_that("non-canonical or non-IPv4 dotted forms stay valid hostnames", {
  # 999 > 255, a leading zero, and a 5th label each fail the literal predicate
  # and continue through ordinary hostname validation.
  ok <- psl_canonicalize(c("999.1.1.1", "01.2.3.4", "1.2.3.4.example"))
  expect_true(all(ok$status == "ok"))
})

test_that("numeric names other than IPv4 addresses are names (#52)", {
  expect_identical(
    registrable_domain(c("1.2.3.4", "1.2.3", "0x7f.1", "256.1.1.1")),
    c(NA, "2.3", "0x7f.1", "1.1")
  )
})

test_that("the terminal root dot is recorded and stripped from the core", {
  canon <- psl_canonicalize(c("example.com.", "example.com"))
  expect_identical(canon$had_dot, c(TRUE, FALSE))
  expect_identical(canon$host, c("example.com.", "example.com"))
  expect_identical(canon$core, c("example.com", "example.com"))
})

test_that("mixed case, U-labels, A-labels canonicalize to lowercase ASCII", {
  canon <- psl_canonicalize(c("WwW.Example.COM", "food.com.cn"))
  expect_identical(canon$core[1], "www.example.com")
  u <- psl_canonicalize("食狮.com.cn")$core # IDN labels
  a <- psl_canonicalize("xn--85x722f.com.cn")$core
  expect_identical(u, a)
})

test_that("non-character domain aborts regardless of length", {
  expect_error(psl_canonicalize(1:3), "must be a character vector")
  # Zero-length non-character is still a type error, not an empty result.
  expect_error(psl_canonicalize(numeric(0)), "must be a character vector")
  expect_error(psl_canonicalize(NULL), "must be a character vector")
  # The valid empty character vector passes through.
  expect_identical(psl_canonicalize(character(0))$status, character(0))
})

test_that("invalid = \"error\" reports the first invalid one-based index", {
  expect_error(
    psl_canonicalize(c("ok.com", "ok.org", "[::1]"), invalid = "error"),
    "position 3"
  )
})

test_that("a missing host and the host \"NA\" stay apart in any order", {
  hosts <- c(NA, "NA", "\u00e9.com")
  suffix <- c(NA, "na", "com")
  is_suffix <- c(NA, TRUE, FALSE)
  domain <- c(NA, NA, "xn--9ca.com")
  orders <- list(1:3, c(1, 3, 2), c(2, 1, 3), c(2, 3, 1), c(3, 1, 2), 3:1)
  for (i in orders) {
    x <- hosts[i]
    info <- toString(i)
    expect_identical(public_suffix(x), suffix[i], info = info)
    expect_identical(is_public_suffix(x), is_suffix[i], info = info)
    expect_identical(
      registrable_domain(x, invalid = "error"),
      domain[i],
      info = info
    )
    expect_identical(suffix_extract(x)$suffix, suffix[i], info = info)
    expect_identical(public_suffix_rule(x)$rule, suffix[i], info = info)
  }
})

test_that("the error-message helper renders NA and truncates long values", {
  # An NA element collapses to the literal "NA" rather than propagating.
  expect_identical(trunc_for_msg(NA_character_), "NA")
  # A short value is echoed verbatim; a value over 60 chars is truncated.
  expect_identical(trunc_for_msg("short.example"), "short.example")
  long <- strrep("a", 70L)
  expect_identical(trunc_for_msg(long), paste0(substr(long, 1L, 60L), "..."))
})

test_that("invalid = \"error\" truncates a pathological host in the message", {
  # A >60-char invalid host must not dump an unbounded string into the abort.
  long_bad <- paste0(strrep("_", 70L), ".example") # a label takes 63
  expect_error(
    psl_canonicalize(long_bad, invalid = "error"),
    "\\.\\.\\.$" # the truncation ellipsis closes the message
  )
})

test_that("an all-missing vector skips the IPv4-literal scan", {
  # is_ipv4_literal short-circuits when no element is present.
  expect_identical(
    is_ipv4_literal(c(NA_character_, NA_character_)),
    c(FALSE, FALSE)
  )
  canon <- psl_canonicalize(c(NA_character_, NA_character_))
  expect_identical(canon$status, c("na", "na"))
})

test_that("aborting on invalid hosts is a no-op when none are invalid", {
  expect_null(psl_abort_invalid_host("ok.com", FALSE))
})

# Encoding resolution (PSLR-jzdhhugc). Hosts are built from explicit UTF-8
# bytes rather than source literals so the fixtures mean the same thing in any
# locale -- a literal in this file would itself be reinterpreted.
utf8_host <- function() {
  # "www.bucher.de" with U+00FC in place of the first "u".
  bytes <- as.raw(c(
    0x77,
    0x77,
    0x77,
    0x2e,
    0x62,
    0xc3,
    0xbc,
    0x63,
    0x68,
    0x65,
    0x72,
    0x2e,
    0x64,
    0x65
  ))
  rawToChar(bytes)
}

test_that("an unmarked UTF-8 host canonicalizes like a marked one", {
  unmarked <- utf8_host()
  marked <- unmarked
  Encoding(marked) <- "UTF-8"
  # Same bytes, different declared encoding: the answer must not depend on it.
  expect_identical(Encoding(unmarked), "unknown")
  expect_identical(
    psl_canonicalize(unmarked)$host,
    psl_canonicalize(marked)$host
  )
  expect_identical(psl_canonicalize(unmarked)$status, "ok")
})

test_that("psl_declare_utf8 marks non-ASCII and leaves ASCII alone", {
  marked <- psl_declare_utf8(c("example.com", utf8_host(), NA_character_))
  expect_identical(Encoding(marked), c("unknown", "UTF-8", "unknown"))
  # Already-marked input is returned untouched.
  already <- utf8_host()
  Encoding(already) <- "UTF-8"
  expect_identical(psl_declare_utf8(already), already)
})

test_that("undecodable bytes are invalid input, not an error", {
  local_utf8_ctype()
  # A lone 0xFC is valid Latin-1 but not valid UTF-8.
  undecodable <- rawToChar(as.raw(c(0x62, 0xfc, 0x2e, 0x64, 0x65)))
  expect_false(validUTF8(undecodable))
  canon <- psl_canonicalize(undecodable)
  expect_identical(canon$status, "invalid")
  expect_identical(canon$host, NA_character_)
  # It is malformed input, not absent input, so `invalid = "error"` aborts.
  expect_error(
    psl_canonicalize(undecodable, invalid = "error"),
    "Invalid host at position 1"
  )
})

test_that("a byte that cannot be translated stays as it is", {
  # enc2utf8() writes it as "<fc>" on R 4.1, and in a C session on every R
  # but on Windows, which drops the top bit.
  undecodable <- rawToChar(as.raw(c(0x62, 0xfc, 0x2e, 0x64, 0x65)))
  check <- function() {
    expect_identical(psl_declare_utf8(undecodable), undecodable)
    expect_error(
      psl_canonicalize(undecodable, invalid = "error"),
      "Invalid host at position 1: <undecodable bytes>",
      fixed = TRUE
    )
    expect_error(
      parse_psl_lines(c("// a", undecodable)),
      "line 2: source is not valid UTF-8",
      class = "pslr_parse_error"
    )
  }
  withr::with_locale(c(LC_CTYPE = "C"), check())
  local_utf8_ctype()
  check()
})

test_that("no stray byte turns a host into another one (#27)", {
  # Windows drops the top bit of such a byte in a C session: b\xb1.de was read
  # as b1.de, and byte 80 stopped the call. Other systems cannot show it.
  hosts <- vapply(
    0x80:0xff,
    \(byte) rawToChar(as.raw(c(0x62, byte, 0x2e, 0x64, 0x65))),
    character(1)
  )
  hosts <- c(hosts, "espa\xf1a.com")
  check <- function() {
    expect_identical(psl_canonicalize(hosts)$status, rep("invalid", 129L))
    expect_identical(registrable_domain(hosts), rep(NA_character_, 129L))
    # Beside text that is marked or valid, which still gets its answer.
    expect_identical(
      registrable_domain(c("b\xb1.de", "b\xc3\xbccher.de", "b\u00fccher.de")),
      c(NA, "xn--bcher-kva.de", "xn--bcher-kva.de")
    )
  }
  withr::with_locale(c(LC_CTYPE = "C"), check())
  local_utf8_ctype()
  check()
})

test_that("a host in a Latin-1 session is read as R reads it (#27)", {
  # As Windows-1252: \x9a is an s with a caron, not a control character.
  local_first_ctype(c("en_US.ISO8859-1", "English_United States.1252"))
  host <- "\x9akoda.\xe9.com"
  expect_identical(Encoding(host), "unknown")
  expect_identical(psl_declare_utf8(host), "\u0161koda.\u00e9.com")
  expect_identical(psl_readable_text(host), "\u0161koda.\u00e9.com")
  expect_identical(registrable_domain("\x9akoda.com"), "xn--koda-f6a.com")
  # A byte that has no character there names no host.
  expect_identical(registrable_domain("b\x81.com"), NA_character_)
})

test_that("a host in the session's own Russian charset is still read", {
  # That charset has no Latin letters with accents, but it is not ASCII either.
  local_first_ctype(
    c("ru_RU.CP1251", "ru_RU.cp1251", "Russian_Russia.1251")
  )
  host <- "\xef\xf0\xe8\xec\xe5\xf0.\xf0\xf4"
  expect_identical(Encoding(host), "unknown")
  expect_identical(registrable_domain(host), "xn--e1afmkfd.xn--p1ai")
  expect_identical(
    psl_readable_text(host),
    "\u043f\u0440\u0438\u043c\u0435\u0440.\u0440\u0444"
  )
})

test_that("a host in the session's own Japanese charset is still read", {
  local_first_ctype(c("ja_JP.SJIS", "ja_JP.SHIFT_JIS", "Japanese_Japan.932"))
  host <- "\x93\xfa\x96\x7b.jp"
  expect_identical(Encoding(host), "unknown")
  expect_identical(registrable_domain(host), "xn--wgv71a.jp")
  expect_identical(psl_readable_text(host), "\u65e5\u672c.jp")
})

test_that("unmarked UTF-8 is read where the session's charset cannot read it", {
  # nchar() and trimws() take unmarked text for EUC-JP here, and it is not.
  local_first_ctype(c("ja_JP.eucJP", "ja_JP.EUC-JP", "Japanese_Japan.20932"))
  host <- "\xe6\x97\xa5\xe6\x9c\xac.jp"
  expect_identical(Encoding(host), "unknown")
  expect_true(is.na(nchar(host, allowNA = TRUE)))
  expect_identical(registrable_domain(host), "xn--wgv71a.jp")
  expect_identical(psl_readable_text(host), "\u65e5\u672c.jp")
  # The session's own charset, and bytes that are text in neither.
  expect_identical(psl_readable_text("\xc6\xfc\xcb\xdc.jp"), "\u65e5\u672c.jp")
  expect_identical(psl_readable_text("\xff.jp"), NA_character_)
  expect_identical(
    psl_redirect_target("https://a.test/", paste0("https://a.test/", host)),
    "https://a.test/\u65e5\u672c.jp"
  )
  # trimws() read the two bytes of this letter as one Japanese character.
  expect_identical(
    psl_redirect_target("https://a.test/", " https://a.test/\xc3\xbc "),
    "https://a.test/\u00fc"
  )
  headers <- psl_normalize_headers(c(
    "X-\xe6\x97\xa5" = "a",
    "Age" = host,
    "Cache-Control" = paste0("foo=\"", host, "\", max-age=90000")
  ))
  expect_identical(psl_delta_seconds(headers[["age"]]), NA_integer_)
  expect_identical(psl_cache_max_age(headers[["cache-control"]]), 90000L)
})

test_that("a folder named in unmarked UTF-8 is created in an EUC-JP session", {
  local_first_ctype(c("ja_JP.eucJP", "ja_JP.EUC-JP", "Japanese_Japan.20932"))
  folder <- paste0(file.path(withr::local_tempdir(), "a"), "\xe6\x97\xa5")
  # R 4.1, and every R on Windows, stop on such a name themselves.
  readable <- tryCatch(is.character(dirname(folder)), error = \(e) FALSE)
  skip_if_not(readable, "R's own dirname() stops on the name")
  expect_null(psl_dir_create_problem(folder))
  expect_true(dir.exists(folder))
})

test_that("a host marked Latin-1 gives the answers of its UTF-8 twin (#26)", {
  utf8 <- c("b\u00fccher.de", "www.caf\u00e9.co.uk.", "\u20ac.com", "a.com")
  latin1 <- iconv(utf8, "UTF-8", "CP1252")
  Encoding(latin1) <- "latin1"
  expect_identical(Encoding(latin1), c("latin1", "latin1", "latin1", "unknown"))
  check <- function() {
    for (query in list(
      public_suffix,
      registrable_domain,
      suffix_extract,
      is_public_suffix,
      public_suffix_rule
    )) {
      expect_identical(query(latin1, invalid = "error"), query(utf8))
    }
    # Both spellings are one host in one call.
    expect_identical(
      registrable_domain(c(latin1[[1L]], utf8[[1L]])),
      rep("xn--bcher-kva.de", 2L)
    )
  }
  withr::with_locale(c(LC_CTYPE = "C"), check())
  local_utf8_ctype()
  check()
  refused <- "b\xfc cher.de"
  Encoding(refused) <- "latin1"
  expect_error(
    registrable_domain(refused, invalid = "error"),
    "position 1: b\u00fc cher.de",
    fixed = TRUE
  )
})

test_that("a Latin-1 byte without a character stays invalid", {
  # The bytes of the second one are valid UTF-8, but its mark says otherwise.
  undefined <- c("a\x81.de", "\xc2\x81.de")
  Encoding(undefined) <- "latin1"
  expect_identical(registrable_domain(undefined), c(NA_character_, NA))
  for (host in undefined) {
    expect_error(
      registrable_domain(host, invalid = "error"),
      "Invalid host at position 1: <undecodable bytes>",
      fixed = TRUE
    )
  }
})

test_that("trunc_for_msg renders undecodable bytes as a fixed stand-in", {
  local_utf8_ctype()
  # nchar()/substr() abort on such a string, and the raw bytes would render
  # differently per locale.
  undecodable <- rawToChar(as.raw(c(0x62, 0xfc)))
  expect_identical(trunc_for_msg(undecodable), "<undecodable bytes>")
})
