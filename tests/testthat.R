library(testthat)
library(pslr)

# DESCRIPTION lets testthat run the test files side by side. R's check can
# report tests that take much more processor time than time on the clock: here
# 2.1 times as much with two processes, near the 2.5 that CRAN reports. So on
# CRAN the files run one at a time.
if (!identical(Sys.getenv("NOT_CRAN"), "true")) {
  Sys.setenv(TESTTHAT_PARALLEL = "false")
}

test_check("pslr")
