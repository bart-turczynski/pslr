# Addresses that hold a login, or the first part of one, where the URL grammar
# does not see it. No message, condition field, warning or printed line may
# quote any of them.
secret_urls <- c(
  "user:secret@e.test/",
  "https:/user:secret@e.test/",
  "https:user:secret@e.test/",
  "//user:secret@e.test/",
  " https://user:secret@e.test/",
  "https://user:secret",
  "https://user:secret%40e.test/",
  "https://user:se/secret@e.test/",
  "https://user:1/secret@e.test/",
  "https://user:1?secret@e.test/",
  "https://user:1#secret@e.test/",
  "https://us@er:1/secret@e.test/",
  "https://e.test/https://user:secret@f.test/"
)

# Everything a user can see of a condition: its message, its fields, its print.
condition_text <- function(cnd) {
  fields <- unlist(lapply(unclass(cnd), format))
  paste(c(fields, format(cnd), capture.output(print(cnd))), collapse = "\n")
}
