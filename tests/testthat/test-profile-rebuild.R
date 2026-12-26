# Profile-mismatch in-memory index rebuild (PRD s8.3, s11.3).
#
# When the shipped generated index was canonicalized under a different
# normalization profile or Unicode version than the runtime normalizer,
# activation must rebuild the index from the bundled source rather than mix
# profiles. The mismatch is simulated by overriding the runtime identifiers.

# Whether the shipped index needs a rebuild is a property of the punycoder that
# happens to be installed, not of pslr, so the expectation is derived from the
# same comparison `bundled_snapshot()` makes rather than hardcoded. Asserting
# FALSE pinned a build-time coincidence -- that the index was generated under
# the profile the installed punycoder reports -- and failed against any
# punycoder that had since moved its Unicode pin (PSLR-rnfnzwqu).
test_that("the shipped index rebuilds exactly on a profile mismatch", {
  local_pslr_clean()
  bundled <- pslr_bundled$meta
  runtime <- runtime_normalizer_meta()
  expected <- !identical(
    bundled$normalization_profile,
    runtime$normalization_profile
  ) ||
    !identical(bundled$unicode_version, runtime$unicode_version)

  psl_use("bundled")
  expect_identical(the_matcher$state$snapshot$rebuilt, expected)
})

# The release contract (PSLR-fjkaqckg): the shipped index is built under the
# punycoder that `Imports:` names as its floor, so a user at that floor takes
# the no-rebuild path and saves every session about 0.2 s. This half needs no
# particular punycoder installed, so it runs everywhere, CRAN included: it
# catches an index regenerated under a newer punycoder while `Imports:` still
# names the old floor, and a floor raised without regenerating the index.
test_that("the shipped index is built under the punycoder Imports floor", {
  imports <- utils::packageDescription("pslr")$Imports
  imports_floor <- regmatches(
    imports,
    regexec("punycoder[[:space:]]*\\(>=[[:space:]]*([0-9.-]+)\\)", imports)
  )[[1]][2]

  expect_identical(pslr_bundled$meta$normalizer_version, imports_floor)
})

# The other half: against that punycoder, `bundled_snapshot()` never calls the
# rebuild, which fails the test outright. It runs only where the installed
# punycoder is the one the index records. It skips on CRAN and under any other
# punycoder, since a later one that moves its Unicode pin makes loading slower
# without making pslr wrong; failing there would redden CRAN's
# reverse-dependency check (PSLR-rnfnzwqu) and the gate on every unrelated
# branch. A development build (last version component 9000 or above) skips
# too, as its pin can run ahead of the shipped index.
test_that("the shipped index takes the no-rebuild path", {
  skip_on_cran()
  installed <- utils::packageVersion("punycoder")
  components <- unlist(installed)
  skip_if(
    components[length(components)] >= 9000L,
    paste("punycoder", installed, "is a development build")
  )
  skip_if_not(
    installed == pslr_bundled$meta$normalizer_version,
    paste(
      "punycoder",
      installed,
      "is not the",
      pslr_bundled$meta$normalizer_version,
      "the index was built under"
    )
  )
  testthat::local_mocked_bindings(
    rebuild_bundled_rules = function() {
      stop("bundled_snapshot() rebuilt the shipped index", call. = FALSE)
    }
  )

  snapshot <- bundled_snapshot()

  expect_false(snapshot$rebuilt)
})

# The table, or the error or warning, of both ways to the same rules: normalizing
# the shipped rules again, and parsing the source file.
rebuild_both_ways <- function() {
  path <- system.file("extdata", "public_suffix_list.dat", package = "pslr")
  outcome <- function(rules) {
    said <- NULL
    value <- tryCatch(
      withCallingHandlers(rules, warning = function(w) {
        said <<- c(said, conditionMessage(w))
        invokeRestart("muffleWarning")
      }),
      pslr_parse_error = conditionMessage
    )
    list(value = value, said = said)
  }
  parsed <- outcome(apply_duplicate_policy(read_psl_file(path), "lenient"))
  list(rebuilt = outcome(rebuild_bundled_rules()), parsed = parsed)
}

test_that("the rebuild gives the table that parsing the source gives", {
  both <- rebuild_both_ways()
  expect_s3_class(both$rebuilt$value, "data.frame")
  expect_identical(both$rebuilt, both$parsed)
})

test_that("a normalizer that changes names gives what parsing gives", {
  skip_on_cran()
  normalize <- punycoder::host_normalize
  names_become <- function(from, to) {
    testthat::local_mocked_bindings(
      host_normalize = function(x, ...) {
        x <- normalize(x, ...)
        replace(x, x %in% from, to)
      },
      .package = "punycoder"
    )
    both <- rebuild_both_ways()
    expect_identical(both$rebuilt, both$parsed)
    both$rebuilt
  }
  # Two rules become one, which is said and dropped.
  dropped <- names_become("edu.ac", "com.ac")
  expect_identical(nrow(dropped$value), nrow(pslr_bundled$rules) - 1L)
  expect_length(dropped$said, 1L)
  expect_match(names_become("www.ck", "ck2")$value, "at least two labels")
  expect_match(names_become("com.ac", NA)$value, "could not be canonicalized")
})

test_that("the rebuild takes every name from the runtime normalizer", {
  rules <- pslr_bundled$rules
  picked <- c(
    match("normal", rules$kind),
    match("wildcard", rules$kind),
    match("exception", rules$kind)
  )
  rules <- rules[picked, ]
  rownames(rules) <- NULL
  testthat::local_mocked_bindings(
    host_normalize = function(x, ...) paste0("new.", x),
    .package = "punycoder"
  )
  rebuilt <- rebuild_bundled_rules(rules)
  bare <- sub("^([*][.]|!)", "", rules$raw)
  expect_identical(rebuilt$canonical_key, paste0("new.", bare))
  expect_identical(
    rebuilt$canonical_rule,
    paste0(c("", "*.", "!"), "new.", bare)
  )
  expect_identical(rebuilt$labels, rules$labels + 1L)
  same <- c("line", "raw", "section", "kind")
  expect_identical(rebuilt[same], rules[same])
})

test_that("a rule the runtime normalizer refuses is named", {
  testthat::local_mocked_bindings(
    host_normalize = function(x, ...) replace(x, 2L, NA_character_),
    .package = "punycoder"
  )
  rule <- pslr_bundled$rules[2L, ]
  expect_error(
    rebuild_bundled_rules(),
    sprintf("line %d: rule '%s' could not be", rule$line, rule$raw),
    class = "pslr_parse_error",
    fixed = TRUE
  )
})

test_that("another Unicode version or profile alone rebuilds from source", {
  local_pslr_clean()
  # Not the installed punycoder's, which may differ from the shipped ones.
  shipped <- pslr_bundled$meta[names(runtime_normalizer_meta())]
  runtime <- shipped
  testthat::local_mocked_bindings(runtime_normalizer_meta = \() runtime)
  psl_use("bundled")
  expect_false(the_matcher$state$snapshot$rebuilt)
  for (field in c("normalization_profile", "unicode_version")) {
    runtime <- replace(shipped, field, "0.0.0")
    psl_use("bundled")
    expect_true(the_matcher$state$snapshot$rebuilt, info = field)
  }
  # The active matcher still resolves correctly after the in-memory rebuild.
  expect_identical(public_suffix("a.b.example.co.uk"), "co.uk")
  expect_identical(public_suffix("foo.github.io"), "github.io")
})

test_that("psl_version reports the runtime normalizer after a rebuild", {
  local_pslr_clean()
  testthat::local_mocked_bindings(
    runtime_normalizer_meta = function() {
      list(
        normalizer = "punycoder",
        normalizer_version = "9.9.9",
        normalization_profile = "fake-profile",
        unicode_version = "0.0.0"
      )
    }
  )
  psl_use("bundled")
  v <- psl_version()
  expect_identical(v$normalization_profile, "fake-profile")
  expect_identical(v$unicode_version, "0.0.0")
  expect_identical(v$normalizer_version, "9.9.9")
  # The shipped source identity is unchanged by an in-memory rebuild.
  expect_identical(v$checksum, pslr_bundled$meta$checksum)
  expect_identical(v$commit, pslr_bundled$meta$commit)
})
