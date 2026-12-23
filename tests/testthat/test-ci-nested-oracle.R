# Nested reading (#73) against an independent implementation: Apache Arrow's
# R package reads each file, and every column qio returns must hold the same
# values, nulls and empties as Arrow's at every level (helper-ci-nested.R has
# the canonical form). Left out of the tarball like the other test-ci-* files.

test_that("every nested column qio reads matches Arrow", {
  skip_without_oracle("arrow")
  skip_if_not_installed("bit64")
  for (name in nested_oracle_files()) {
    path <- test_path(name)
    # integer64, so that an INT64 past 2^53 is compared rather than the NA
    # qio's double mode substitutes for it by contract.
    skipped <- character(0)
    result <- withCallingHandlers(
      suppressWarnings(read_parquet(path, int64 = "integer64")),
      qio_message_nested_skipped = function(m) {
        skipped <<- m$columns$path
        invokeRestart("muffleMessage")
      }
    )
    expected <- canon_arrow_table(path, skipped)
    # Every field Arrow reads is returned unless qio said it skipped it (#97).
    returned <- character(0)
    for (j in seq_along(result)) {
      returned <- c(returned, qio_fields(result[[j]], names(result)[[j]]))
    }
    expect_identical(
      returned,
      expected$fields,
      label = paste0(name, ": the fields returned")
    )
    # By position: two columns can share a name (#97).
    expect_identical(names(result), names(expected$values), label = name)
    for (j in seq_along(result)) {
      expect_equal(
        canon_qio(result[[j]]),
        expected$values[[j]],
        label = paste0(name, ": ", names(result)[[j]], " (column ", j, ")")
      )
    }
  }
})

test_that("a projected struct matches Arrow's column", {
  skip_without_oracle("arrow")
  path <- test_path("parquet", "delta", "deltalake-checkpoint.parquet")
  file <- open_parquet(path)
  withr::defer(close_parquet(file))
  result <- collect(
    file,
    columns = c("add.path", "add.size", "add.partitionValues")
  )
  full <- canon_arrow_table(path)$values$add
  pruned <- lapply(full, function(row) {
    if (is.null(row)) NULL else row[c("path", "partitionValues", "size")]
  })
  expect_equal(canon_qio(result$add), pruned)
})
