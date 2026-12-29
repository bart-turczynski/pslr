# Tests for the PSL-format parser (PRD s8.1, s11.1).

psl_cols <- c(
  "line",
  "raw",
  "section",
  "kind",
  "canonical_rule",
  "canonical_key",
  "labels"
)

# Wrap rule bodies in the two official sections so fixtures stay compact.
psl_doc <- function(icann = character(0), private = character(0)) {
  c(
    "// ===BEGIN ICANN DOMAINS===",
    icann,
    "// ===END ICANN DOMAINS===",
    "// ===BEGIN PRIVATE DOMAINS===",
    private,
    "// ===END PRIVATE DOMAINS==="
  )
}

test_that("parses normal, wildcard, and exception rules", {
  rules <- parse_psl_lines(psl_doc(
    icann = c("com", "*.kawasaki.jp", "!city.kawasaki.jp"),
    private = "googleapis.com"
  ))

  expect_s3_class(rules, "data.frame")
  expect_identical(nrow(rules), 4L)
  expect_named(rules, psl_cols)

  expect_identical(rules$kind, c("normal", "wildcard", "exception", "normal"))
  expect_identical(rules$section, c("icann", "icann", "icann", "private"))
  expect_identical(
    rules$canonical_rule,
    c("com", "*.kawasaki.jp", "!city.kawasaki.jp", "googleapis.com")
  )
  expect_identical(
    rules$canonical_key,
    c("com", "kawasaki.jp", "city.kawasaki.jp", "googleapis.com")
  )
  # Depth includes the wildcard label; '!' is not a label.
  expect_identical(rules$labels, c(1L, 3L, 3L, 2L))
})

test_that("rule content is read only up to the first whitespace", {
  rules <- parse_psl_lines(psl_doc(icann = "com // trailing comment ignored"))
  expect_identical(rules$canonical_rule, "com")
  expect_identical(rules$raw, "com")
})

test_that("comments, blank lines, and indented lines produce no rules", {
  rules <- parse_psl_lines(psl_doc(
    icann = c(
      "// a full line comment",
      "",
      "   ",
      "  indented-is-not-a-rule",
      "com"
    )
  ))
  expect_identical(rules$canonical_rule, "com")
})

test_that("preallocated storage matches explicit construction", {
  # Guards the schema single-source-of-truth refactor: the finalized frame must
  # match a hand-written data.frame in column names, order, and types.
  rules <- parse_psl_lines(psl_doc(
    icann = c("com", "*.kawasaki.jp"),
    private = "!city.kawasaki.jp"
  ))
  expected <- data.frame(
    line = c(2L, 3L, 6L),
    raw = c("com", "*.kawasaki.jp", "!city.kawasaki.jp"),
    section = c("icann", "icann", "private"),
    kind = c("normal", "wildcard", "exception"),
    canonical_rule = c("com", "*.kawasaki.jp", "!city.kawasaki.jp"),
    canonical_key = c("com", "kawasaki.jp", "city.kawasaki.jp"),
    labels = c(1L, 3L, 3L),
    stringsAsFactors = FALSE
  )
  expect_identical(rules, expected)
})

test_that("zero-rule input yields the empty typed frame", {
  empty <- parse_psl_lines(character(0))
  expect_identical(empty, parse_psl_lines(psl_doc()))
  expect_named(empty, psl_cols)
  expect_identical(nrow(empty), 0L)
  expect_type(empty$line, "integer")
  expect_type(empty$labels, "integer")
  expect_type(empty$raw, "character")
})

test_that("source order and line numbers are preserved", {
  rules <- parse_psl_lines(psl_doc(icann = c("", "com", "", "net")))
  expect_identical(rules$canonical_rule, c("com", "net"))
  expect_identical(rules$line, c(3L, 5L))
})

test_that("IDN literal rules canonicalize to A-labels", {
  rules <- parse_psl_lines(psl_doc(icann = c("中国", "*.中国")))
  expect_identical(rules$canonical_key, c("xn--fiqs8s", "xn--fiqs8s"))
  expect_identical(rules$canonical_rule, c("xn--fiqs8s", "*.xn--fiqs8s"))
  expect_identical(rules$kind, c("normal", "wildcard"))
})

test_that("the same rule may appear once per section (no dedup here)", {
  rules <- parse_psl_lines(psl_doc(icann = "example", private = "example"))
  expect_identical(nrow(rules), 2L)
  expect_identical(rules$section, c("icann", "private"))
})

test_that("empty and section-only input yields a typed zero-row table", {
  expect_identical(nrow(parse_psl_lines(character(0))), 0L)
  empty <- parse_psl_lines(psl_doc())
  expect_identical(nrow(empty), 0L)
  expect_named(empty, psl_cols)
  expect_type(empty$labels, "integer")
})

# ---- structural / grammar errors -------------------------------------------

test_that("malformed and mismatched section markers are rejected", {
  expect_error(
    parse_psl_lines(c(
      "// ===BEGIN ICANN DOMAINS===",
      "com",
      "// ===END PRIVATE DOMAINS==="
    )),
    class = "pslr_parse_error"
  )
  # A marker-like typo.
  expect_error(
    parse_psl_lines(c(
      "// ===BEGIN COFFEE DOMAINS===",
      "com",
      "// ===END COFFEE DOMAINS==="
    )),
    class = "pslr_parse_error"
  )
  # Nested BEGIN.
  expect_error(
    parse_psl_lines(c(
      "// ===BEGIN ICANN DOMAINS===",
      "// ===BEGIN PRIVATE DOMAINS==="
    )),
    class = "pslr_parse_error"
  )
  # END with no open section.
  expect_error(
    parse_psl_lines("// ===END ICANN DOMAINS==="),
    class = "pslr_parse_error"
  )
  # Section never closed.
  expect_error(
    parse_psl_lines(c("// ===BEGIN ICANN DOMAINS===", "com")),
    class = "pslr_parse_error"
  )
})

test_that("rules outside any section are rejected", {
  expect_error(parse_psl_lines("com"), class = "pslr_parse_error")
})

test_that("a repeated ICANN or PRIVATE section is rejected", {
  # Two complete ICANN sections: each is well-formed on its own, but the
  # official format carries exactly one of each (PRD s8.1).
  expect_error(
    parse_psl_lines(c(
      "// ===BEGIN ICANN DOMAINS===",
      "com",
      "// ===END ICANN DOMAINS===",
      "// ===BEGIN ICANN DOMAINS===",
      "net",
      "// ===END ICANN DOMAINS===",
      "// ===BEGIN PRIVATE DOMAINS===",
      "github.io",
      "// ===END PRIVATE DOMAINS==="
    )),
    "appears more than once"
  )
  # A repeated PRIVATE section is rejected the same way.
  expect_error(
    parse_psl_lines(c(
      "// ===BEGIN ICANN DOMAINS===",
      "com",
      "// ===END ICANN DOMAINS===",
      "// ===BEGIN PRIVATE DOMAINS===",
      "github.io",
      "// ===END PRIVATE DOMAINS===",
      "// ===BEGIN PRIVATE DOMAINS===",
      "example.com",
      "// ===END PRIVATE DOMAINS==="
    )),
    "appears more than once"
  )
})

test_that("the abort condition carries the offending line number", {
  err <- tryCatch(
    parse_psl_lines(c(
      "// ===BEGIN ICANN DOMAINS===",
      "a..b",
      "// ===END ICANN DOMAINS==="
    )),
    pslr_parse_error = function(e) e
  )
  expect_identical(err$line, 2L)
})

test_that("invalid wildcard placement is rejected", {
  for (rule in c("a.*.b", "*.*.jp", "fo*o.jp", "*")) {
    expect_error(
      parse_psl_lines(psl_doc(icann = rule)),
      class = "pslr_parse_error",
      info = rule
    )
  }
})

test_that("invalid exception markers are rejected", {
  for (rule in c("!", "a!b", "!*.foo")) {
    expect_error(
      parse_psl_lines(psl_doc(icann = rule)),
      class = "pslr_parse_error",
      info = rule
    )
  }
})

test_that("an exception rule needs a label left after its first", {
  for (rule in c("!com", "!\u4e2d\u56fd")) {
    expect_error(
      parse_psl_lines(psl_doc(icann = c("com", rule))),
      "line 3.*exception rule needs at least two labels",
      class = "pslr_parse_error"
    )
  }
  # A dot in another script separates labels too.
  rules <- parse_psl_lines(psl_doc(icann = c("*.jp", "!city\u3002jp")))
  expect_identical(rules$canonical_rule[[2L]], "!city.jp")

  path <- write_test_list("!com")
  before <- psl_version()
  expect_error(psl_use("path", path = path), "line 4.*at least two labels")
  expect_identical(psl_version(), before)
})

test_that("empty labels are rejected", {
  for (rule in c("a..b", ".foo", "foo.")) {
    expect_error(
      parse_psl_lines(psl_doc(icann = rule)),
      class = "pslr_parse_error",
      info = rule
    )
  }
})

test_that("rules that fail canonicalization are rejected", {
  # Structurally valid but no host name.
  for (rule in c("a%b.example", "xn--zzzzzz.example")) {
    expect_error(
      parse_psl_lines(psl_doc(icann = rule)),
      class = "pslr_parse_error"
    )
  }
})

test_that("invalid UTF-8 source is rejected", {
  local_utf8_ctype()
  bad <- c(
    "// ===BEGIN ICANN DOMAINS===",
    rawToChar(as.raw(c(0x63, 0xff, 0x6d))),
    "// ===END ICANN DOMAINS==="
  )
  expect_error(parse_psl_lines(bad), class = "pslr_parse_error")
})

test_that("non-character / NA line input is rejected", {
  expect_error(
    parse_psl_lines(c("com", NA_character_)),
    class = "pslr_parse_error"
  )
})

test_that("validating an empty line vector is a no-op", {
  # parse_psl_lines() returns before validating, so exercise the guard directly.
  expect_null(psl_validate_source_lines(character(0)))
})

# ---- file reader ------------------------------------------------------------

test_that("read_psl_file reads UTF-8 and delegates to the line parser", {
  path <- tempfile(fileext = ".dat")
  on.exit(unlink(path), add = TRUE)
  writeLines(psl_doc(icann = c("com", "*.kawasaki.jp")), path, useBytes = TRUE)
  rules <- read_psl_file(path)
  expect_identical(rules$canonical_rule, c("com", "*.kawasaki.jp"))
})

test_that("read_psl_file rejects a missing path and bad path argument", {
  expect_error(read_psl_file(tempfile()), class = "pslr_parse_error")
  expect_error(read_psl_file(c("a", "b")), class = "pslr_parse_error")
  expect_error(read_psl_file(NA_character_), class = "pslr_parse_error")
})

test_that("non-ASCII rules are marked UTF-8, not left native (PSLR-jzdhhugc)", {
  # "xn--nqv7f" written as its Unicode form, from explicit bytes so the fixture
  # does not depend on the locale this file is parsed under.
  unicode_rule <- rawToChar(as.raw(c(0xe7, 0xb5, 0x84, 0xe7, 0xb9, 0x94)))
  rules <- parse_psl_lines(psl_doc(icann = unicode_rule))
  expect_identical(Encoding(rules$raw), "UTF-8")
  # Unmarked input is accepted and marked, so callers need not declare it.
  expect_identical(Encoding(unicode_rule), "unknown")
  expect_true(validUTF8(rules$raw))
})

test_that("read_psl_file reads UTF-8 without native transcoding", {
  # A `file(encoding = "UTF-8")` connection truncates this file at the first
  # non-ASCII byte under a non-UTF-8 locale; declaring the encoding does not.
  path <- system.file("extdata", "public_suffix_list.dat", package = "pslr")
  skip_if(path == "", "bundled PSL source not installed")
  rules <- read_psl_file(path)
  non_ascii <- grepl("[^\001-\177]", rules$raw, useBytes = TRUE)
  expect_true(any(non_ascii))
  expect_true(all(Encoding(rules$raw[non_ascii]) == "UTF-8"))
  expect_true(all(validUTF8(rules$raw)))
})

# PSLR-yomylzid: under a Turkish or Azerbaijani locale on glibc, tolower("I")
# is the dotless "ı", which turned the ICANN section into "ıcann". Section
# names lowercase as ASCII only, so they parse the same in any locale. A
# machine without the locale skips; macOS's libc does not map "I" specially
# anyway, and .lintr bans tolower() on every machine.
#
# The locales are listed once, in fixtures/case-folding-locales.txt. CI reads
# the same file to build them, and scripts/check-locale-legs.R fails the job
# unless every leg named there ran and passed (PSLR-mgqnsbjz).
for (locale in readLines(test_path("fixtures", "case-folding-locales.txt"))) {
  test_that(paste("section names parse the same under", locale), {
    active <- suppressWarnings(
      withr::with_locale(c(LC_CTYPE = locale), Sys.getlocale("LC_CTYPE"))
    )
    available <- identical(active, locale)
    skip_if_not(available, paste(locale, "is not available"))
    rules <- withr::with_locale(
      c(LC_CTYPE = locale),
      parse_psl_lines(psl_doc(icann = "com", private = "github.io"))
    )
    expect_identical(rules$section, c("icann", "private"))
  })
}

test_that("comments and blank lines are skipped outside a section too", {
  lines <- c(
    "// a comment",
    "//com",
    "",
    " indented.example",
    psl_doc(icann = c("//net", "", "\torg", "com // trailing"))
  )
  rules <- parse_psl_lines(lines)
  expect_identical(rules$raw, "com")
  expect_identical(rules$line, match("com // trailing", lines))
  # A single leading slash is rule content, not a comment.
  expect_error(
    parse_psl_lines("/com"),
    "rule appears outside any ICANN or PRIVATE section",
    fixed = TRUE
  )
})

test_that("the version and commit lines of a download are read", {
  commit <- strrep("0a", 20L)
  read <- function(...) psl_read_list_header(write_test_list(header = c(...)))
  expect_identical(
    read(upstream_header("2026-12-23_14-22-00_UTC", commit)),
    list(content_date = "2026-12-23T14:22:00Z", commit = commit)
  )
  # Trailing blanks change nothing.
  expect_identical(read(paste0("// COMMIT: ", commit, " \t"))$commit, commit)
  # The bundled copy, from the upstream repository, has neither.
  none <- list(content_date = NA_character_, commit = NA_character_)
  expect_identical(psl_read_list_header(bundled_dat_path()), none)
  expect_identical(read(character()), none)
})

test_that("a malformed version or commit line is unknown, never an error", {
  local_utf8_ctype()
  commit <- strrep("0a", 20L)
  none <- list(content_date = NA_character_, commit = NA_character_)
  dates <- c(
    "2026-12-23",
    "2026-12-23_14-22-00",
    "2026-12-23_14-22-00_CET",
    "2026-12-23T14:22:00Z",
    "2026-02-30_00-00-00_UTC",
    "2026-12-23_14-22-00_UTC extra",
    "\xff"
  )
  commits <- c(
    strrep("a", 39L),
    strrep("a", 41L),
    strrep("A", 40L),
    strrep("g", 40L),
    "\xff"
  )
  for (value in dates) {
    path <- write_test_list(header = upstream_header(version = value))
    expect_identical(
      psl_read_list_header(path),
      none,
      info = psl_escape_invalid_utf8(value)
    )
  }
  for (value in commits) {
    path <- write_test_list(header = upstream_header(commit = value))
    expect_identical(
      psl_read_list_header(path),
      none,
      info = psl_escape_invalid_utf8(value)
    )
  }
  # Two different answers are no answer.
  twice <- upstream_header(commit = c(commit, strrep("1b", 20L)))
  path <- write_test_list(header = twice)
  expect_identical(psl_read_list_header(path), none)
})

test_that("version lines count only above the first section", {
  lines <- upstream_header("2026-12-23_14-22-00_UTC", strrep("0a", 20L))
  none <- list(content_date = NA_character_, commit = NA_character_)
  # `extra` lines sit inside the ICANN section.
  expect_identical(psl_read_list_header(write_test_list(lines)), none)
  # An empty file has no lines at all.
  empty <- withr::local_tempfile()
  file.create(empty)
  expect_identical(psl_read_list_header(empty), none)
})

test_that("the user's encoding option does not change a list", {
  path <- withr::local_tempfile()
  lines <- psl_doc(icann = "caf\u00e9.com", private = "a.com")
  writeLines(lines, path, useBytes = TRUE)
  withr::local_options(encoding = "latin1")
  expect_identical(
    read_psl_file(path)$canonical_rule,
    c("xn--caf-dma.com", "a.com")
  )
})

test_that("a path with a stray byte names no other file (#27)", {
  # In a C session, Windows drops the top bit of \xb1 and opened list1.dat.
  dir <- withr::local_tempdir()
  file.create(file.path(dir, "list1.dat"))
  # Not file.path(), which stops on such a byte in R 4.1.
  path <- paste0(file.path(dir, "list"), "\xb1.dat")
  check <- function() {
    expect_false(psl_file_exists(path))
    # The message holds the byte, so a character match would fail on it.
    message <- tryCatch(psl_use("path", path = path), error = conditionMessage)
    expect_match(message, "source file not found", useBytes = TRUE)
  }
  expect_true(psl_file_exists(file.path(dir, "list1.dat")))
  withr::with_locale(c(LC_CTYPE = "C"), check())
  local_utf8_ctype()
  check()
})

test_that("a NUL byte in a line is an error, not another rule", {
  path <- write_test_list("foo.bar")
  bytes <- readBin(path, "raw", n = file.size(path))
  at <- grepRaw("foo.bar", bytes, fixed = TRUE) + 3L
  writeBin(append(bytes, as.raw(0L), after = at - 1L), path)
  expect_error(read_psl_file(path), "NUL byte", class = "pslr_parse_error")
  expect_error(psl_use("path", path = path), "NUL byte")
})

test_that("a list of more than 100,000 lines is refused before it is parsed", {
  path <- withr::local_tempfile()
  local_mocked_bindings(parse_psl_lines = \(lines) length(lines))
  endings <- list(
    lf = "\n",
    cr = "\r",
    crlf = "\r\n",
    lf_cr = c("\n", "\r"),
    all = c("\n", "\r\n", "\r")
  )
  for (name in names(endings)) {
    # The last line has text, so that it counts without a line ending too.
    ends <- rep_len(endings[[name]], psl_max_lines + 1L)
    for (last_end in c(TRUE, FALSE)) {
      write_lines <- function(n) {
        end <- ends[seq_len(n)]
        if (!last_end) {
          end[n] <- ""
        }
        writeBin(charToRaw(paste0("a", end, collapse = "")), path)
      }
      write_lines(psl_max_lines)
      expect_identical(read_psl_file(path), psl_max_lines, info = name)
      write_lines(psl_max_lines + 1L)
      expect_error(
        read_psl_file(path),
        "more than 100,000 lines",
        class = "pslr_parse_error",
        info = name
      )
    }
  }
})

test_that("a compressed list file is refused, whatever its format", {
  local_pslr_clean()
  plain <- write_test_list("foo.bar")
  open <- list(gzip = gzfile, bzip2 = bzfile, xz = xzfile)
  for (format in names(open)) {
    packed <- withr::local_tempfile()
    con <- open[[format]](packed, open = "w")
    writeLines(readLines(plain), con)
    close(con)
    expect_error(
      read_psl_file(packed),
      "compressed file",
      class = "pslr_parse_error",
      info = format
    )
    for (load in c(psl_use, psl_engine)) {
      expect_error(load("path", path = packed), "compressed file")
    }
    expect_error(psl_diff("bundled", packed), "compressed file")
    local_fake_transport(list(list(path = packed)))
    expect_error(
      psl_refresh("https://example.test/list.dat"),
      class = "pslr_refresh_validation_error"
    )
    expect_length(psl_snapshots_published(), 0L)
    # Read for its first lines only, as a damaged file in the cache can be.
    expect_identical(psl_read_list_header(packed)$commit, NA_character_)
  }
  # R before 4.5 cannot write this one.
  expect_true(psl_is_compressed(as.raw(c(0x28, 0xb5, 0x2f, 0xfd, 0x00))))
  expect_false(psl_is_compressed(raw()))
  expect_false(psl_is_compressed(charToRaw("// a list")))
})

test_that("reading stops at the limit whatever the size of a file says", {
  path <- write_test_list(sprintf("a%d.example", 1:20000))
  bytes <- readBin(path, "raw", file.size(path))
  expect_identical(psl_read_bytes(path), bytes)
  expect_length(psl_read_bytes(path, limit = 100), 65536L)
  withr::local_options(pslr.max_bytes = 1000)
  # As when a file grows between the look at its size and the read.
  local_mocked_bindings(psl_read_bytes = \(...) bytes)
  expect_error(
    psl_load_source(write_test_list()),
    "over the 1000-byte maximum"
  )
})

test_that("a list with a byte order mark is read in every session (#38)", {
  path <- withr::local_tempfile()
  bom <- as.raw(c(0xef, 0xbb, 0xbf))
  plain <- write_test_list("foo.bar")
  writeBin(c(bom, readBin(plain, "raw", file.size(plain))), path)
  check <- \() expect_identical(read_psl_file(path), read_psl_file(plain))
  check()
  withr::with_locale(c(LC_CTYPE = "C"), check())
})

test_that("an error about a rule does not quote all of a long one (#38)", {
  long <- strrep("a", 200000L)
  message <- tryCatch(
    parse_psl_lines(c("// ===BEGIN ICANN DOMAINS===", long)),
    error = conditionMessage
  )
  expect_match(message, "could not be canonicalized")
  expect_lt(nchar(message), 200L)
})
