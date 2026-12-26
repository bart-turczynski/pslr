# psl_version() and psl_rules() metadata APIs (PRD s7.4, s11.3).

test_that("psl_version reports the documented columns and types", {
  local_pslr_clean()
  v <- psl_version()
  expect_s3_class(v, "data.frame")
  expect_identical(nrow(v), 1L)
  expect_named(
    v,
    c(
      "source",
      "url",
      "path",
      "retrieved_at",
      "list_date",
      "commit",
      "size",
      "checksum",
      "normalizer",
      "normalizer_version",
      "normalization_profile",
      "unicode_version"
    )
  )
  expect_type(v$size, "integer")
  expect_type(v$checksum, "character")
})

test_that("the bundled list reports runtime normalizer identifiers", {
  local_pslr_clean()
  psl_use("bundled")
  v <- psl_version()
  expect_identical(v$source, "bundled")
  expect_identical(v$normalizer, "punycoder")
  prof <- punycoder::normalization_profile_info(
    check_hyphens = FALSE,
    use_std3 = FALSE
  )
  expect_identical(v$normalization_profile, as.character(prof$profile))
  expect_identical(v$unicode_version, as.character(prof$unicode_version))
  expect_identical(
    v$normalizer_version,
    as.character(utils::packageVersion("punycoder"))
  )
})

test_that("the normalizer version is the loaded one, not the installed (#39)", {
  loaded <- unname(getNamespaceVersion("punycoder"))
  local_mocked_bindings(
    packageVersion = \(...) package_version("99.0"),
    .package = "utils"
  )
  expect_identical(runtime_normalizer_meta()$normalizer_version, loaded)
})

test_that("checksum carries an algorithm prefix and path is typed NA", {
  local_pslr_clean()
  v <- psl_version()
  expect_match(v$checksum, "^sha256:[0-9a-f]{64}$")
  expect_true(is.na(v$path))
  expect_type(v$path, "character")
})

test_that("psl_rules returns the documented schema, ordered", {
  local_pslr_clean()
  r <- psl_rules()
  expect_named(
    r,
    c("rule", "canonical_rule", "kind", "section", "labels")
  )
  expect_type(r$labels, "integer")
  expect_true(all(r$kind %in% c("normal", "wildcard", "exception")))
  expect_true(all(r$section %in% c("icann", "private")))
  # ICANN rows come before PRIVATE rows.
  sec_run <- rle(r$section)$values
  expect_identical(sec_run, c("icann", "private"))
})

test_that("psl_rules filters by section and never includes the default rule", {
  local_pslr_clean()
  icann <- psl_rules("icann")
  private <- psl_rules("private")
  expect_true(all(icann$section == "icann"))
  expect_true(all(private$section == "private"))
  expect_identical(nrow(psl_rules("all")), nrow(icann) + nrow(private))
  expect_false(any(psl_rules()$canonical_rule == "*"))
  # An explicit non-scalar section aborts, even when equal to the default.
  expect_error(
    psl_rules(c("all", "icann", "private")),
    "must be one of"
  )
})

test_that("psl_parse_list_date reads ISO, space, and plain-date forms", {
  ref <- as.POSIXct("2026-06-13 21:47:08", tz = "UTC")
  expect_identical(psl_parse_list_date("2026-06-13T21:47:08Z"), ref)
  expect_identical(psl_parse_list_date("2026-06-13 21:47:08"), ref)
  expect_identical(
    psl_parse_list_date("2026-06-13"),
    as.POSIXct("2026-06-13", tz = "UTC")
  )
  expect_true(is.na(psl_parse_list_date(NA_character_)))
  expect_true(is.na(psl_parse_list_date("not a date")))
})

test_that("canonical_rule keeps wildcard and exception markers", {
  local_pslr_clean()
  r <- psl_rules()
  wild <- r[r$kind == "wildcard", , drop = FALSE]
  exc <- r[r$kind == "exception", , drop = FALSE]
  expect_true(all(startsWith(wild$canonical_rule, "*.")))
  expect_true(all(startsWith(exc$canonical_rule, "!")))
})

test_that("psl_identity names the bundled, cached and custom list in use", {
  local_pslr_clean()
  bundled <- psl_identity()
  expect_identical(bundled, psl_version()$checksum)
  expect_identical(bundled, psl_source_checksum(bundled_dat_path()))

  # Another list active: another identity, that of its bytes.
  custom <- write_test_list("custom.example")
  psl_use("path", path = custom)
  expect_identical(psl_identity(), psl_source_checksum(custom))
  expect_identical(psl_identity(), psl_version()$checksum)

  downloaded <- write_test_list("cached.example")
  local_fake_transport(list(list(path = downloaded)))
  psl_refresh()
  expect_identical(psl_identity(), psl_source_checksum(custom))
  psl_use("cache")
  expect_identical(psl_identity(), psl_source_checksum(downloaded))
  expect_identical(psl_identity(), psl_version()$checksum)

  psl_use("bundled")
  expect_identical(psl_identity(), bundled)
})

test_that("psl_identity names the list of an engine, whatever is active", {
  local_pslr_clean()
  custom <- write_test_list("custom.example")
  engine <- psl_engine("path", path = custom)

  expect_identical(psl_identity(engine), psl_source_checksum(custom))
  expect_identical(psl_identity(), psl_identity(psl_engine("bundled")))
})

test_that("psl_identity refuses what is not an engine, as the queries do", {
  local_pslr_clean()
  for (engine in list(NULL, "bundled", psl_version())) {
    expect_error(
      psl_identity(engine),
      "`engine` must be a `psl_engine` object, e.g. from `psl_engine()`.",
      fixed = TRUE
    )
  }
})
