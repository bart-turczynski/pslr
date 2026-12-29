# `wildcard_parent`: does `*.foo` make `foo` itself a public suffix (PRD s6.4)?

# An engine for a list with these rules, written and read as a file.
two_section_engine <- function(icann, private = "example.com") {
  path <- tempfile("pslr-list-", fileext = ".dat")
  writeLines(
    c(
      "// ===BEGIN ICANN DOMAINS===",
      icann,
      "// ===END ICANN DOMAINS===",
      "// ===BEGIN PRIVATE DOMAINS===",
      private,
      "// ===END PRIVATE DOMAINS==="
    ),
    path
  )
  psl_engine("path", path = path)
}

kobe_engine <- function() {
  two_section_engine(
    c("com", "jp", "*.kobe.jp", "!city.kobe.jp", "*.ck", "!www.ck"),
    c("example.com", "*.compute.com")
  )
}

# One row of `public_suffix_rule()` per host, as "suffix rule kind section".
rule_lines <- function(hosts, ...) {
  out <- public_suffix_rule(hosts, ...)
  paste(out$public_suffix_ascii, out$rule, out$kind, out$rule_section)
}

test_that("literal is the default and leaves a wildcard's parent alone", {
  engine <- kobe_engine()
  hosts <- c("kobe.jp", "ck", "compute.com")
  expect_identical(
    rule_lines(hosts, engine = engine),
    c("jp jp normal icann", "ck * default NA", "com com normal icann")
  )
  for (query in list(
    public_suffix,
    registrable_domain,
    is_public_suffix,
    suffix_extract,
    public_suffix_rule
  )) {
    expect_identical(
      query(hosts, engine = engine, wildcard_parent = "literal"),
      query(hosts, engine = engine)
    )
  }
})

test_that("implied makes the parent a public suffix in all five functions", {
  engine <- kobe_engine()
  hosts <- c(a = "kobe.jp", b = "ck", c = "compute.com", d = "KOBE.jp.")
  suffixes <- c("kobe.jp", "ck", "compute.com", "kobe.jp.")
  ask <- function(query, ...) {
    query(hosts, engine = engine, wildcard_parent = "implied", ...)
  }
  expect_identical(ask(public_suffix), stats::setNames(suffixes, names(hosts)))
  expect_identical(
    ask(registrable_domain),
    c(a = NA_character_, b = NA, c = NA, d = NA)
  )
  expect_identical(
    ask(is_public_suffix),
    c(a = TRUE, b = TRUE, c = TRUE, d = TRUE)
  )
  split <- ask(suffix_extract)
  expect_identical(split$suffix, suffixes)
  expect_identical(split$host, suffixes)
  expect_true(all(is.na(split[c(
    "subdomain",
    "domain",
    "registrable_domain"
  )])))
  # The rule is the one in the list, not an invented `kobe.jp`.
  expect_identical(
    rule_lines(hosts, engine = engine, wildcard_parent = "implied"),
    c(
      "kobe.jp *.kobe.jp wildcard icann",
      "ck *.ck wildcard icann",
      "compute.com *.compute.com wildcard private",
      "kobe.jp. *.kobe.jp wildcard icann"
    )
  )
})

test_that("implied changes no other host", {
  engine <- kobe_engine()
  hosts <- c(
    "city.kobe.jp",
    "a.city.kobe.jp",
    "x.kobe.jp",
    "a.x.kobe.jp",
    "www.ck",
    "x.ck",
    "jp",
    "a.jp",
    "com",
    "www.example.com",
    "x.compute.com",
    "madeuptld",
    "a..b",
    NA
  )
  for (section in c("all", "icann", "private")) {
    for (unknown in c("default", "na")) {
      expect_identical(
        public_suffix_rule(
          hosts,
          section = section,
          unknown = unknown,
          engine = engine,
          wildcard_parent = "implied"
        ),
        public_suffix_rule(
          hosts,
          section = section,
          unknown = unknown,
          engine = engine
        )
      )
    }
  }
})

test_that("all five functions follow section and unknown when implied", {
  engine <- two_section_engine(
    c("com", "jp", "*.kobe.jp", "*.ck", "*.xn--bcher-kva.jp"),
    c("example.com", "*.compute.com")
  )
  hosts <- c("kobe.jp", "ck", "compute.com", "B\u00fccher.jp.")
  icann <- list(
    suffix = c("kobe.jp", "ck", "com", "xn--bcher-kva.jp."),
    registrable = c(NA, NA, "compute.com", NA),
    subdomain = c(NA, NA, "", NA),
    domain = c(NA, NA, "compute", NA),
    is = c(TRUE, TRUE, FALSE, TRUE),
    rule = c("*.kobe.jp", "*.ck", "com", "*.xn--bcher-kva.jp")
  )
  all <- list(
    suffix = c("kobe.jp", "ck", "compute.com", "xn--bcher-kva.jp."),
    registrable = rep(NA_character_, 4L),
    subdomain = rep(NA_character_, 4L),
    domain = rep(NA_character_, 4L),
    is = rep(TRUE, 4L),
    rule = c("*.kobe.jp", "*.ck", "*.compute.com", "*.xn--bcher-kva.jp")
  )
  expected <- list(
    list("all", "default", all),
    list("all", "na", all),
    list("icann", "default", icann),
    list("icann", "na", icann),
    list(
      "private",
      "default",
      list(
        suffix = c("jp", "ck", "compute.com", "jp."),
        registrable = c("kobe.jp", NA, NA, "xn--bcher-kva.jp."),
        subdomain = c("", NA, NA, ""),
        domain = c("kobe", NA, NA, "xn--bcher-kva"),
        is = c(FALSE, TRUE, TRUE, FALSE),
        rule = c("*", "*", "*.compute.com", "*")
      )
    ),
    list(
      "private",
      "na",
      list(
        suffix = c(NA, NA, "compute.com", NA),
        registrable = rep(NA_character_, 4L),
        subdomain = rep(NA_character_, 4L),
        domain = rep(NA_character_, 4L),
        is = c(NA, NA, TRUE, NA),
        rule = c(NA, NA, "*.compute.com", NA)
      )
    )
  )
  # The option in a class of its own gives the same answers.
  for (reading in list("implied", structure("implied", class = "setting"))) {
    for (case in expected) {
      ask <- function(query, ...) {
        query(
          hosts,
          section = case[[1L]],
          unknown = case[[2L]],
          engine = engine,
          wildcard_parent = reading,
          ...
        )
      }
      want <- case[[3L]]
      info <- paste(case[[1L]], case[[2L]])
      expect_identical(ask(public_suffix), want$suffix, info = info)
      expect_identical(ask(registrable_domain), want$registrable, info = info)
      expect_identical(ask(is_public_suffix), want$is, info = info)
      split <- ask(suffix_extract)
      expect_identical(split$suffix, want$suffix, info = info)
      expect_identical(split$registrable_domain, want$registrable, info = info)
      expect_identical(split$subdomain, want$subdomain, info = info)
      expect_identical(split$domain, want$domain, info = info)
      rule <- ask(public_suffix_rule)
      expect_identical(rule$public_suffix_ascii, want$suffix, info = info)
      expect_identical(rule$rule, want$rule, info = info)
      # In Unicode only the last host reads differently.
      unicode <- sub("xn--bcher-kva", "b\u00fccher", want$suffix, fixed = TRUE)
      expect_identical(
        ask(public_suffix, output = "unicode"),
        unicode,
        info = info
      )
      expect_identical(
        ask(suffix_extract, output = "unicode")$suffix,
        unicode,
        info = info
      )
    }
  }
})

test_that("the matcher's six columns for an implied parent", {
  matcher <- psl_build_matcher(
    c("jp", "kobe.jp", "ck"),
    c("normal", "wildcard", "wildcard"),
    c(0L, 0L, 1L)
  )
  expect_identical(
    psl_match(matcher, c("kobe.jp", "ck", "x.kobe.jp"), 2L, TRUE),
    list(
      ps_depth = c(2L, 1L, 3L),
      kind = c(1L, 1L, 1L),
      section = c(0L, 1L, 0L),
      ps_start = c(1L, 1L, 1L),
      rd_start = c(NA_integer_, NA, NA),
      # Where the rule's text after `*.` begins: the whole host for a parent.
      ps1_start = c(1L, 1L, 3L)
    )
  )
})

test_that("only a wildcard in the chosen section implies its parent", {
  engine <- kobe_engine()
  hosts <- c("kobe.jp", "compute.com")
  implied <- function(...) {
    rule_lines(hosts, engine = engine, wildcard_parent = "implied", ...)
  }
  expect_identical(
    implied(section = "icann"),
    c("kobe.jp *.kobe.jp wildcard icann", "com com normal icann")
  )
  expect_identical(
    implied(section = "private"),
    c("jp * default NA", "compute.com *.compute.com wildcard private")
  )
  expect_identical(
    implied(section = "private", unknown = "na"),
    c("NA NA NA NA", "compute.com *.compute.com wildcard private")
  )
})

test_that("an implied parent is a listed rule for unknown = \"na\"", {
  engine <- kobe_engine()
  hosts <- c("ck", "madeuptld")
  expect_identical(
    public_suffix(hosts, unknown = "na", engine = engine),
    c(NA_character_, NA)
  )
  expect_identical(
    public_suffix(
      hosts,
      unknown = "na",
      engine = engine,
      wildcard_parent = "implied"
    ),
    c("ck", NA)
  )
})

test_that("a rule that already covers the whole host comes first", {
  # `kobe.jp` has depth 2 and kind wildcard from either rule; the text differs.
  engine <- two_section_engine(c("*.jp", "*.kobe.jp"))
  hosts <- c("jp", "kobe.jp", "x.kobe.jp")
  expect_identical(
    rule_lines(hosts, engine = engine, wildcard_parent = "implied"),
    c(
      "jp *.jp wildcard icann",
      "kobe.jp *.jp wildcard icann",
      "x.kobe.jp *.kobe.jp wildcard icann"
    )
  )
  # ICANN wins a tie between two rules of one kind, but not over a listed rule.
  engine <- two_section_engine(c("com", "*.foo.com"), "foo.com")
  sections <- c("all", "icann", "private")
  expect_identical(
    vapply(
      sections,
      \(section) {
        rule_lines(
          "foo.com",
          section = section,
          engine = engine,
          wildcard_parent = "implied"
        )
      },
      "",
      USE.NAMES = FALSE
    ),
    c(
      "foo.com foo.com normal private",
      "foo.com *.foo.com wildcard icann",
      "foo.com foo.com normal private"
    )
  )
  # The same wildcard in both sections: the ICANN one is reported.
  engine <- two_section_engine(c("com", "*.foo.com"), "*.foo.com")
  expect_identical(
    rule_lines("foo.com", engine = engine, wildcard_parent = "implied"),
    "foo.com *.foo.com wildcard icann"
  )
})

test_that("a name beside its wildcard gets one answer in both readings", {
  pairs <- list(
    list(
      rules = c("foo.com", "*.foo.com"),
      answers = c(
        "foo.com foo.com normal icann",
        "a.foo.com *.foo.com wildcard icann",
        "a.foo.com *.foo.com wildcard icann"
      )
    ),
    list(
      rules = c("!foo.com", "*.foo.com"),
      answers = rep("com !foo.com exception icann", 3L)
    )
  )
  hosts <- c("foo.com", "a.foo.com", "b.a.foo.com")
  for (pair in pairs) {
    for (rules in list(pair$rules, rev(pair$rules))) {
      engine <- two_section_engine(c("com", rules))
      for (reading in c("literal", "implied")) {
        expect_identical(
          rule_lines(hosts, engine = engine, wildcard_parent = reading),
          pair$answers
        )
      }
    }
  }
})

test_that("implied is the literal reading of the list with parents added", {
  offsets <- c("ps_depth", "ps_start", "rd_start")
  labels <- c("a", "b")
  hosts <- unlist(lapply(1:4, function(n) {
    do.call(paste, c(expand.grid(rep(list(labels), n)), sep = "."))
  }))
  kinds <- c("normal", "wildcard", "exception")
  compare <- function(key, kind, section, hosts) {
    listed <- psl_build_matcher(key, kind, section)
    parent <- kind == "wildcard"
    added <- psl_build_matcher(
      c(key, key[parent]),
      c(kind, rep("normal", sum(parent))),
      c(section, section[parent])
    )
    for (code in 0:2) {
      implied <- psl_match(listed, hosts, code, TRUE)
      expect_identical(
        implied[offsets],
        psl_match(added, hosts, code, FALSE)[offsets]
      )
      # The reported rule is one of the list's.
      rule <- psl_derive_strings(
        hosts,
        psl_match_structural(listed, hosts, code, TRUE)
      )$rule
      marks <- c(normal = "", wildcard = "*.", exception = "!")
      expect_in(rule, c("*", paste0(marks[kind], key)))
    }
  }
  withr::local_seed(50)
  for (i in 1:50) {
    n <- sample(8, 1)
    key <- sample(hosts[lengths(strsplit(hosts, ".", fixed = TRUE)) < 4], n)
    kind <- sample(kinds, n, TRUE)
    # A list can't have an exception with one label.
    kind[kind == "exception" & !grepl(".", key, fixed = TRUE)] <- "wildcard"
    compare(key, kind, sample(0:1, n, TRUE), hosts)
  }
  rules <- psl_rules()
  compare(
    sub("^(\\*\\.|!)", "", rules$canonical_rule),
    rules$kind,
    as.integer(rules$section == "private"),
    unique(sub("^(\\*\\.|!)", "", rules$canonical_rule))
  )
})

test_that("the cache keeps the two readings apart", {
  hosts <- c("kobe.jp", "ck", "x.kobe.jp")
  answers <- list(
    literal = c("jp", "ck", "x.kobe.jp"),
    implied = c("kobe.jp", "ck", "x.kobe.jp")
  )
  readings <- names(answers)
  for (order in list(readings, rev(readings))) {
    engine <- kobe_engine()
    # The second round is served from the cache.
    for (reading in rep(order, 2)) {
      expect_identical(
        public_suffix(hosts, engine = engine, wildcard_parent = reading),
        answers[[reading]]
      )
    }
    expect_identical(engine$cache$n, 6L)
  }
  withr::local_options(pslr.cache = FALSE)
  engine <- kobe_engine()
  for (reading in readings) {
    expect_identical(
      public_suffix(hosts, engine = engine, wildcard_parent = reading),
      answers[[reading]]
    )
  }
  expect_identical(engine$cache$n, 0L)
})

test_that("the comparison in the help finds each parent, also with NA", {
  engine <- kobe_engine()
  hosts <- c("kobe.jp", "ck", "x.kobe.jp", "a..b", NA, "compute.com")
  differ <- function(unknown) {
    ask <- function(reading) {
      public_suffix(
        hosts,
        unknown = unknown,
        engine = engine,
        wildcard_parent = reading
      )
    }
    literal <- ask("literal")
    implied <- ask("implied")
    hosts[which(is.na(literal) != is.na(implied) | literal != implied)]
  }
  expect_identical(differ("default"), c("kobe.jp", "compute.com"))
  expect_identical(differ("na"), c("kobe.jp", "ck", "compute.com"))
})

test_that("wildcard_parent takes one of its two values, in any dress", {
  for (query in list(
    public_suffix,
    registrable_domain,
    is_public_suffix,
    suffix_extract,
    public_suffix_rule
  )) {
    for (bad in list("strict", NA_character_, TRUE, NULL, character())) {
      expect_error(
        query("com", wildcard_parent = bad, invalid = "na"),
        "`wildcard_parent` must be one of: \"literal\", \"implied\".",
        fixed = TRUE
      )
    }
    expect_error(
      query("com", wildcard_parent = c("literal", "implied")),
      "`wildcard_parent` must be one of",
      fixed = TRUE
    )
    # Last, so that no call by position changes.
    expect_identical(
      utils::tail(names(formals(query)), 2L),
      c("engine", "wildcard_parent")
    )
    expect_identical(
      query("kobe.jp", wildcard_parent = c(x = "implied")),
      query("kobe.jp", wildcard_parent = "implied")
    )
    expect_identical(
      query(character(), wildcard_parent = "implied"),
      query(character())
    )
  }
})
