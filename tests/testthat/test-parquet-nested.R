# Nested columns (#73): structs, MAP and LIST of repetition level 1. The
# contract is .agents/TYPES.md, "Nested values"; fixtures and their provenance
# are in parquet/SOURCE.md.

# --- Values -----------------------------------------------------------------

test_that("every nested shape reads as TYPES.md describes it", {
  expect_identical(
    read_parquet(ext("nested_shapes.parquet")),
    expected_nested_shapes()
  )
})

test_that("one table written six ways reads as one R value", {
  # The differential pair: dictionary on and off, compression, small V1 and
  # V2 pages (with lists spanning pages and the empty data pages Arrow writes
  # between them), three row groups, and DELTA encodings.
  expected <- expected_nested_shapes()
  for (name in nested_shapes_variants) {
    expect_identical(read_parquet(ext(name)), expected, label = name)
    file <- open_parquet(ext(name))
    expect_identical(collect(file), expected, label = name)
    expect_identical(collect(file, batch_size = 1L), expected, label = name)
    close_parquet(file)
  }
})

test_that("row-group selection keeps nested rows aligned with flat ones", {
  file <- open_parquet(ext("nested_shapes-row-groups.parquet"))
  withr::defer(close_parquet(file))
  expected <- expected_nested_shapes()

  expect_identical(collect(file, row_groups = 2L), nested_rows(expected, 4:6))
  # Out of order, as row groups come back in file order.
  expect_identical(
    collect(file, row_groups = c(3L, 1L)),
    nested_rows(expected, -(4:6))
  )
})

test_that("a list straddling the 65,536-entry read chunk keeps its rows", {
  result <- read_parquet(ext("nested_long.parquet"))
  expect_identical(result$id, 1:5)
  expect_identical(
    result$l,
    list(as.integer(0:65534 %% 7), 7L, 8:9, integer(0), NULL)
  )
})

test_that("a zero-row file keeps the types of its nested columns", {
  result <- read_parquet(ext("nested_empty.parquet"))
  expect_identical(result, nested_rows(expected_nested_shapes(), 0))
  expect_identical(names(result$s), c("a", "b", "inner", "k"))
  expect_identical(is_null_struct(result$s), logical(0))
})

test_that("converters and their warnings reach nested leaves", {
  seen <- collect_warnings(read_parquet(ext("nested_edge.parquet")))
  result <- seen$value
  warnings <- seen$warnings
  expect_identical(result$s$v, c(NA, NA, 1))
  expect_identical(is_null_struct(result$s), c(FALSE, TRUE, FALSE))
  expect_identical(result$li, list(c(NA, 1L), integer(0), NULL))
  # One warning each, naming the complete path of the nested leaf.
  expect_length(warnings, 2L)
  expect_match(warnings[[1]], "'li.list.element'.*reserves -2147483648")
  expect_match(warnings[[2]], "'s.v'.*cannot be represented exactly")
})

test_that("int64 = \"integer64\" applies inside a struct", {
  skip_if_not_installed("bit64")
  result <- suppressWarnings(
    read_parquet(ext("nested_edge.parquet"), int64 = "integer64")
  )
  expect_s3_class(result$s$v, "integer64")
  expect_identical(
    as.character(result$s$v),
    c("9007199254740993", NA, "1")
  )
})

test_that("Delta checkpoints read with every action column", {
  path <- test_path("parquet", "delta", "deltalake-checkpoint.parquet")
  result <- read_parquet(path)
  expect_identical(
    names(result),
    c(
      "add",
      "remove",
      "metaData",
      "protocol",
      "txn",
      "domainMetadata",
      "sidecar"
    )
  )
  expect_identical(nrow(result), 11L)
  # The null counts pyarrow reports for each top-level struct.
  nulls <- vapply(result, function(x) sum(is_null_struct(x)), integer(1))
  expect_identical(unname(nulls), c(4L, 9L, 10L, 10L, 11L, 11L, 11L))

  add <- result$add[!is_null_struct(result$add), ]
  expect_identical(nrow(add), 7L)
  expect_identical(
    substr(add$path[1:2], 1L, 20L),
    c("part-00000-376dc423-", "part-00000-b637f24e-")
  )
  expect_identical(add$size[1:2], c(734, 729))
  expect_true(all(lengths(lapply(add$partitionValues, nrow)) == 1L))
  expect_identical(vapply(add$partitionValues, nrow, integer(1)), rep(0L, 7L))
  # deletionVector is null on every row, add or not.
  expect_true(all(is_null_struct(result$add$deletionVector)))

  protocol <- result$protocol[!is_null_struct(result$protocol), ]
  expect_identical(protocol$minReaderVersion, 1L)
  expect_identical(protocol$minWriterVersion, 2L)
  expect_identical(protocol$readerFeatures, list(NULL))

  meta <- result$metaData[!is_null_struct(result$metaData), ]
  expect_identical(meta$partitionColumns, list(character(0)))
  expect_identical(meta$format$provider, "parquet")
  expect_identical(
    meta$configuration[[1]],
    nested_map(character(0), character(0))
  )
})

test_that("a Spark V2 checkpoint keeps its feature lists", {
  path <- test_path("parquet", "delta", "spark-v2-checkpoint.parquet")
  result <- read_parquet(path)
  protocol <- result$protocol[!is_null_struct(result$protocol), ]
  expect_identical(protocol$minReaderVersion, 3L)
  expect_identical(protocol$readerFeatures, list("v2Checkpoint"))
  expect_identical(
    protocol$writerFeatures,
    list(c("v2Checkpoint", "appendOnly", "invariants"))
  )
  meta <- result$metaData[!is_null_struct(result$metaData), ]
  expect_identical(
    meta$configuration[[1]],
    nested_map("delta.checkpointPolicy", "v2")
  )
})

test_that("every Delta checkpoint fixture reads without skipping", {
  files <- list.files(test_path("parquet", "delta"), full.names = TRUE)
  expect_length(files, 5L)
  for (path in files) {
    expect_no_message(result <- read_parquet(path))
    plan <- read_plan(path)
    expect_true(all(plan$collectible), label = basename(path))
  }
  sidecar <- read_parquet(test_path(
    "parquet",
    "delta",
    "databricks-sidecar.parquet"
  ))
  expect_identical(sidecar$add$size[1:4], c(1045, 1044, 1186, 1185))
  expect_identical(sum(is_null_struct(sidecar$remove)), 5L)
})

# --- Projection ---------------------------------------------------------------

test_that("a leaf path prunes its struct and keeps the null mask", {
  file <- open_parquet(ext("nested_shapes.parquet"))
  withr::defer(close_parquet(file))
  expected <- expected_nested_shapes()

  result <- collect(file, columns = "s.a")
  expect_identical(names(result), "s")
  expect_identical(names(result$s), "a")
  expect_identical(result$s$a, expected$s$a)
  expect_identical(is_null_struct(result$s), is_null_struct(expected$s))

  # A nested struct alone, through its parent.
  inner <- collect(file, columns = "s.inner.x")$s
  expect_identical(names(inner), "inner")
  expect_identical(inner$inner, expected$s$inner)
})

test_that("a group path selects its leaves, in order of first mention", {
  file <- open_parquet(ext("nested_shapes.parquet"))
  withr::defer(close_parquet(file))
  expected <- expected_nested_shapes()

  expect_identical(collect(file, columns = "s"), expected["s"])
  expect_identical(
    collect(file, columns = c("tail", "m", "id")),
    expected[c("tail", "m", "id")]
  )
  # A union: the parent and one of its leaves select the parent once, with
  # its fields in schema order.
  expect_identical(collect(file, columns = c("s.k", "s")), expected["s"])
  expect_identical(
    names(collect(file, columns = c("s.k", "s.a"))$s),
    c("a", "k")
  )
  expect_identical(collect(file, columns = "sm.pv")$sm$pv, expected$sm$pv)
})

test_that("a path inside a LIST or MAP is refused with the path to use", {
  file <- open_parquet(ext("nested_shapes.parquet"))
  withr::defer(close_parquet(file))

  expect_error(
    collect(file, columns = "m.key_value.key"),
    class = "qio_error_nested_path"
  )
  expect_error(
    collect(file, columns = "l.list.element"),
    class = "qio_error_nested_path"
  )
  expect_error(
    collect(file, columns = "sm.pv.key_value"),
    class = "qio_error_nested_path"
  )
  expect_error(
    collect(file, columns = c("nope", "s.z")),
    class = "qio_error_unknown_column"
  )
  expect_snapshot(
    collect(file, columns = "sm.pv.key_value"),
    error = TRUE,
    cnd_class = TRUE
  )
  expect_snapshot(
    collect(file, columns = c("nope", "s.z")),
    error = TRUE,
    cnd_class = TRUE
  )
})

test_that("a group that holds no columns is refused as a nested path", {
  # No writer produces an empty group, so the tree is built by hand.
  nodes <- data.frame(
    element = 1:2,
    name = c("id", "g"),
    parent = 0L,
    repetition_type = "OPTIONAL",
    logical_type = NA_character_,
    leaf = c(1L, NA),
    stringsAsFactors = FALSE
  )
  plan <- data.frame(
    path = "id",
    nested = FALSE,
    collectible = TRUE,
    note = NA_character_,
    stringsAsFactors = FALSE
  )
  layout <- qio_nested_layout(nodes)
  expect_error(
    qio_select(plan, "g", layout),
    class = "qio_error_nested_path"
  )
})

# --- Unsupported shapes -------------------------------------------------------

test_that("unsupported shapes are skipped with one classed message", {
  path <- ext("nested_unsupported.parquet")
  condition <- NULL
  result <- withCallingHandlers(
    read_parquet(path),
    qio_message_nested_skipped = function(m) {
      condition <<- m
      invokeRestart("muffleMessage")
    }
  )
  expect_identical(names(result), c("id", "s", "tail"))
  expect_identical(result$tail, c("x", NA, "z"))
  expect_identical(result$s$v, c(1.5, NA, NA))
  expect_s3_class(condition, "qio_message_nested_skipped")
  expect_match(
    conditionMessage(condition),
    "Skipping 2 nested Parquet columns that qio cannot read: `ls` \\(list of structs\\), `ll` \\(nested list\\)"
  )
  expect_identical(
    condition$columns,
    data.frame(
      path = c("ls.list.element.a", "ll.list.element.list.element"),
      group = c("ls", "ll"),
      reason = c("list of structs", "nested list"),
      stringsAsFactors = FALSE
    )
  )
  plan <- read_plan(path)
  expect_identical(plan$collectible, c(TRUE, FALSE, TRUE, FALSE, TRUE))
  expect_match(
    plan$note[[2]],
    "`ls` is a list of structs, which qio does not read"
  )
})

test_that("the skip message names five groups, then a count (#96)", {
  skip_message <- function(n) {
    # One unreadable leaf per group, and a second leaf under the first group,
    # which the text names once.
    groups <- paste0("g", c(seq_len(n), 1L))
    plan <- data.frame(
      path = paste0(groups, ".list.element.v", seq_along(groups)),
      stringsAsFactors = FALSE
    )
    layout <- list(
      leaves = data.frame(
        group = groups,
        reason = "list of structs",
        stringsAsFactors = FALSE
      )
    )
    tryCatch(
      qio_message_nested_skipped(plan, layout, seq_along(groups)),
      qio_message_nested_skipped = identity
    )
  }
  five <- skip_message(5L)
  six <- skip_message(6L)
  expect_match(
    conditionMessage(five),
    "Skipping 6 nested Parquet columns that qio cannot read: `g1` ",
    fixed = TRUE
  )
  expect_match(
    conditionMessage(five),
    "`g5` (list of structs).\n",
    fixed = TRUE
  )
  expect_no_match(conditionMessage(five), "more", fixed = TRUE)
  expect_match(
    conditionMessage(six),
    "`g5` (list of structs), and 1 more.\n",
    fixed = TRUE
  )
  expect_no_match(conditionMessage(six), "`g6`", fixed = TRUE)
  # The field lists every leaf, whatever the text shows.
  expect_identical(five$columns$group, paste0("g", c(1:5, 1L)))
  expect_identical(six$columns$group, paste0("g", c(1:6, 1L)))
  expect_identical(nrow(six$columns), 7L)
})

test_that("selecting an unsupported shape is an error naming it", {
  file <- open_parquet(ext("nested_unsupported.parquet"))
  withr::defer(close_parquet(file))
  expect_error(
    collect(file, columns = "ls"),
    class = "qio_error_nested_unsupported"
  )
  expect_error(
    collect(file, columns = "ls.list.element.a"),
    class = "qio_error_nested_unsupported"
  )
  expect_error(
    collect(file, columns = "ll"),
    class = "qio_error_nested_unsupported"
  )
  expect_snapshot(
    collect(file, columns = "ls.list.element.a"),
    error = TRUE,
    cnd_class = TRUE
  )
})

test_that("walk_batches() stays flat and says so", {
  file <- open_parquet(ext("nested_shapes.parquet"))
  withr::defer(close_parquet(file))
  seen <- list()
  expect_message(
    walk_batches(file, function(batch, index) seen[[index]] <<- batch),
    "Skipping 15 nested Parquet columns: walk_batches\\(\\) reads flat columns only; use collect\\(\\)",
    class = "qio_message_nested_skipped"
  )
  expect_identical(
    do.call(rbind, seen),
    expected_nested_shapes()[c("id", "tail")]
  )
})

test_that("read_plan() places leaves only for the schema in file order (#90)", {
  file <- open_parquet(ext("nested_shapes.parquet"))
  withr::defer(close_parquet(file))
  sch <- schema(file)
  plan <- read_plan(sch)
  flat <- plan$path %in% c("id", "tail")
  no_tree <- function(rows) {
    p <- read_plan(sch[rows, ])
    expect_identical(p$path, sch$path[rows])
    expect_identical(p$shape, ifelse(flat[rows], "flat", NA_character_))
    expect_identical(p$collectible, flat[rows])
    expect_match(p$note[!flat[rows]], "no group structure to place it")
  }

  # A reordered schema gets no shapes from the tree rather than wrong ones.
  no_tree(rev(seq_len(nrow(sch))))
  # A subset is a schema without its tree, not an error.
  no_tree(c(1L, 12:14))
  # Two leaves of one struct swapped.
  no_tree(c(1L, 3L, 2L, 4:nrow(sch)))
  # In file order the tree still places every leaf.
  expect_identical(read_plan(sch[seq_len(nrow(sch)), ]), plan)
  expect_true(all(plan$collectible))
})

test_that("a nested read inside a walk_batches() callback is refused (#95)", {
  file <- open_parquet(ext("nested_shapes.parquet"))
  withr::defer(close_parquet(file))
  errors <- list()
  walk_batches(
    file,
    function(batch, index) {
      errors$collect <<- tryCatch(
        collect(file, columns = "s"),
        error = identity
      )
      # The leaf read itself, which collect() reaches only once the flat read
      # has passed its own busy check.
      errors$leaf <<- tryCatch(
        qio_read_nested_item(
          file,
          list(leaves = 2L, top = 2L),
          read_plan(schema(file)),
          schema(file),
          qio_plan_layout(schema(file)),
          NULL,
          0L,
          8L,
          new.env()
        ),
        error = identity
      )
    },
    columns = "id"
  )
  # The busy error comes from C and has no class; its text is stable.
  expect_s3_class(errors$collect, "error")
  expect_s3_class(errors$leaf, "error")
  expect_match(
    conditionMessage(errors$collect),
    "already has an active read",
    fixed = TRUE
  )
  expect_match(
    conditionMessage(errors$leaf),
    "already has an active read",
    fixed = TRUE
  )
  # The handle is not left busy.
  expect_identical(
    collect(file, columns = "s"),
    expected_nested_shapes()["s"]
  )
})

# --- Null structs ---------------------------------------------------------------

test_that("is_null_struct() follows row subsetting and refuses a stale mask", {
  result <- read_parquet(ext("nested_shapes.parquet"))
  s <- result$s
  expect_identical(
    is_null_struct(s),
    c(FALSE, TRUE, FALSE, FALSE, FALSE, FALSE, TRUE, FALSE)
  )
  expect_identical(is_null_struct(s[2:3, ]), c(TRUE, FALSE))
  expect_identical(
    is_null_struct(s[c(TRUE, FALSE), ]),
    c(FALSE, FALSE, FALSE, TRUE)
  )
  expect_identical(is_null_struct(result[7:8, ]$s), c(TRUE, FALSE))
  expect_identical(is_null_struct(head(result, 2L)$s$inner), c(FALSE, TRUE))
  expect_identical(is_null_struct(subset(result, id > 6L)$s), c(TRUE, FALSE))
  # Column selection keeps every row's mask.
  expect_identical(is_null_struct(s["a"]), is_null_struct(s))
  expect_identical(is_null_struct(s[, c("a", "b")]), is_null_struct(s))
  expect_identical(s[, "a"], s$a)
  # A required struct, and any other data frame, is never null.
  expect_identical(is_null_struct(result$rs), rep(FALSE, 8L))
  expect_identical(is_null_struct(mtcars[1:2, ]), c(FALSE, FALSE))
  expect_error(is_null_struct(1:3), "must be a data frame")
  # A mask whose length no longer matches the rows is refused, never guessed.
  stale <- s[1:3, ]
  attr(stale, "null") <- c(FALSE, TRUE)
  expect_error(is_null_struct(stale), class = "qio_error_stale_null_mask")
  expect_snapshot(is_null_struct(stale), error = TRUE, cnd_class = TRUE)
})

test_that("rbind() carries the mask or refuses (#83)", {
  result <- read_parquet(ext("nested_shapes.parquet"))
  null <- c(FALSE, TRUE, FALSE, FALSE, FALSE, FALSE, TRUE, FALSE)
  # sm holds lists and maps but no struct, so rbind() assigns its whole rows.
  flat <- result[c("id", "sm")]
  combined <- rbind(flat[c(7L, 1L), ], flat[2:3, ])
  expect_identical(combined$id, c(7L, 1L, 2L, 3L))
  expect_identical(
    is_null_struct(combined$sm),
    c(FALSE, FALSE, TRUE, FALSE)
  )
  # s holds the struct inner, whose rows rbind() extends without a mask.
  expect_error(
    rbind(result[1:2, ], result[3:4, ]),
    class = "qio_error_stale_null_mask"
  )
  expect_snapshot(
    rbind(result[1:2, ], result[3:4, ]),
    error = TRUE,
    cnd_class = TRUE
  )
})

test_that("the null mask follows vctrs, dplyr and tibble reordering (#83)", {
  skip_if_not_installed("vctrs")
  result <- read_parquet(ext("nested_shapes.parquet"))
  null <- c(FALSE, TRUE, FALSE, FALSE, FALSE, FALSE, TRUE, FALSE)
  inner <- c(FALSE, TRUE, TRUE, FALSE, FALSE, FALSE, TRUE, FALSE)
  # Not its own reverse, so a mask kept in place or reversed is wrong.
  perm <- c(2L, 1L, 3:8)
  check <- function(x, rows, label) {
    expect_identical(is_null_struct(x$s), null[rows], label = label)
    expect_identical(is_null_struct(x$s$inner), inner[rows], label = label)
    expect_identical(x$s$a, result$s$a[rows], label = label)
    expect_identical(x$id, rows, label = label)
  }

  check(result[perm, ], perm, "base `[`")
  check(vctrs::vec_slice(result, perm), perm, "vec_slice()")
  expect_identical(
    is_null_struct(vctrs::vec_slice(result$s, perm)),
    null[perm]
  )

  skip_if_not_installed("dplyr")
  ordered <- result
  ordered$.o <- perm
  check(dplyr::arrange(ordered, .o), perm, "arrange()")
  check(dplyr::filter(result, id %in% c(7L, 2L, 4L)), c(2L, 4L, 7L), "filter()")
  check(dplyr::slice(result, perm), perm, "slice()")

  skip_if_not_installed("tibble")
  check(tibble::as_tibble(result)[perm, ], perm, "tibble `[`")
})

test_that("vctrs and dplyr combine rows with their masks (#83)", {
  skip_if_not_installed("vctrs")
  result <- read_parquet(ext("nested_shapes.parquet"))
  null <- c(FALSE, TRUE, FALSE, FALSE, FALSE, FALSE, TRUE, FALSE)
  both <- vctrs::vec_rbind(result[c(7L, 1L), ], result[2:3, ])
  expect_identical(is_null_struct(both$s), null[c(7L, 1L, 2L, 3L)])
  expect_identical(both$s$a, result$s$a[c(7L, 1L, 2L, 3L)])
  inner <- c(FALSE, TRUE, TRUE, FALSE, FALSE, FALSE, TRUE, FALSE)
  expect_identical(is_null_struct(both$s$inner), inner[c(7L, 1L, 2L, 3L)])
  expect_identical(names(both$s), names(result$s))
  expect_identical(
    is_null_struct(vctrs::vec_c(result$s[2L, ], result$s[1L, ])),
    c(TRUE, FALSE)
  )
  expect_identical(is_null_struct(vctrs::vec_rbind(result)$s), null)
  chopped <- vctrs::vec_chop(result$s, sizes = c(3L, 5L))
  expect_identical(
    is_null_struct(vctrs::list_unchop(chopped[2:1])),
    null[c(4:8, 1:3)]
  )
  # A plain data frame, as a required struct reads, has no null rows.
  plain <- data.frame(id = 9L)
  plain$s <- data.frame(a = 5L)
  mixed <- vctrs::vec_rbind(result[2L, c("id", "s")], plain)
  expect_identical(is_null_struct(mixed$s), c(TRUE, FALSE))
  expect_identical(mixed$s$a, c(NA, 5L))

  skip_if_not_installed("dplyr")
  bound <- dplyr::bind_rows(result[c(7L, 1L), ], result[2:3, ])
  expect_identical(is_null_struct(bound$s), null[c(7L, 1L, 2L, 3L)])
  # A row a join adds for an unmatched key has no struct: it is null.
  joined <- dplyr::left_join(
    data.frame(id = c(4L, 99L, 2L)),
    result[c("id", "s")],
    by = "id"
  )
  expect_identical(is_null_struct(joined$s), c(FALSE, TRUE, TRUE))
  expect_identical(joined$s$a, c(4L, NA, NA))
})

test_that("row assignment keeps the null mask right (#83)", {
  result <- read_parquet(ext("nested_shapes.parquet"))
  null <- c(FALSE, TRUE, FALSE, FALSE, FALSE, FALSE, TRUE, FALSE)

  # Whole rows take the mask of the rows assigned.
  s <- result$s
  s[1, ] <- s[2, ]
  expect_identical(is_null_struct(s), replace(null, 1L, TRUE))
  expect_identical(s$a[[1]], NA_integer_)
  s <- result$s
  s[c(1L, 2L), ] <- result$s[c(2L, 1L), ]
  expect_identical(is_null_struct(s), null[c(2L, 1L, 3:8)])
  s <- result$s
  s[c(FALSE, TRUE), ] <- result$s[c(1L, 3L, 5L, 8L), ]
  expect_identical(
    is_null_struct(s),
    c(FALSE, FALSE, FALSE, FALSE, FALSE, FALSE, TRUE, FALSE)
  )
  # A plain data frame has no null rows.
  s <- result$s
  s[2, ] <- as.data.frame(lapply(result$s[1, ], identity))
  expect_false(is_null_struct(s)[[2]])

  # Through the data frame that holds the struct.
  x <- result
  x[1, ] <- result[2, ]
  expect_identical(is_null_struct(x$s), replace(null, 1L, TRUE))
  expect_identical(is_null_struct(x$s$inner)[[1]], TRUE)

  # Editing fields leaves the mask as it was, as `$<-` does.
  s <- result$s
  s[2, "a"] <- 5L
  expect_identical(is_null_struct(s), null)
  s$k <- 0
  expect_identical(is_null_struct(s), null)
  s[["b"]] <- NULL
  expect_identical(is_null_struct(s), null)
  expect_identical(names(s), c("a", "inner", "k"))
})

test_that("an assignment that adds rows without a mask is refused (#83)", {
  s <- read_parquet(ext("nested_shapes.parquet"))$sm
  expect_error(s[10, "tags"] <- list("q"), class = "qio_error_stale_null_mask")
  expect_identical(nrow(s), 8L)
  s[9, ] <- s[2, ]
  expect_identical(is_null_struct(s)[[9]], TRUE)
})

# --- Internal consistency -------------------------------------------------------

test_that("a LIST assembled without its leaf is an internal error", {
  file <- open_parquet(ext("nested_shapes.parquet"))
  withr::defer(close_parquet(file))
  layout <- qio_plan_layout(schema(file))
  l <- match("l", layout$path)
  expect_error(
    qio_build_container(l, "list", list(), layout, 8L),
    class = "qio_error_internal"
  )
  expect_snapshot(
    qio_build_container(l, "list", list(), layout, 8L),
    error = TRUE,
    cnd_class = TRUE
  )
})

# --- Failure part way ---------------------------------------------------------

test_that("a decode error part way through a nested column leaves no result", {
  path <- withr::local_tempfile(fileext = ".parquet")
  file.copy(ext("nested_shapes-plain.parquet"), path)
  probe <- open_parquet(path)
  chunks <- column_chunks(probe)
  close_parquet(probe)
  # The chunks follow the 4-byte magic back to back (no dictionary pages in
  # this variant), so this is where `m.key_value.value` starts: overwrite its
  # page header, which is read after `m`'s key has been.
  at <- which(chunks$path == "m.key_value.value")
  offset <- 4 + sum(chunks$compressed_bytes[seq_len(at - 1L)])
  bytes <- readBin(path, "raw", file.size(path))
  expect_identical(bytes[[offset + 1]], as.raw(0x15)) # a page header's first field
  bytes[offset + seq_len(8L)] <- as.raw(0xff)
  writeBin(bytes, path)

  file <- open_parquet(path)
  withr::defer(close_parquet(file))
  expect_error(result <- collect(file), "m.key_value.value")
  expect_false(exists("result", inherits = FALSE))
  # The handle is not left busy: the columns before the damage still read.
  expect_identical(
    collect(file, columns = c("id", "s")),
    expected_nested_shapes()[c("id", "s")]
  )
})

# --- Refused shapes from other writers (#93) ----------------------------------

test_that("legacy lists are refused, never read as lists of one value (#93)", {
  # A repeated group named `array`, or `<list>_tuple`, with one field is the
  # element itself (a struct): Parquet's backward-compatibility rules.
  path <- ext("nested_legacy.parquet")
  seen <- read_skipping(path)
  expect_identical(seen$result, data.frame(id = 1:4))
  expect_identical(
    seen$condition$columns,
    data.frame(
      path = c("a.array.x", "b.b_tuple.x"),
      group = c("a", "b"),
      reason = c("legacy list", "legacy list"),
      stringsAsFactors = FALSE
    )
  )
  plan <- read_plan(path)
  expect_identical(plan$shape, c("flat", NA, NA))
  expect_identical(
    plan$note[2:3],
    c(
      "`a` is a legacy list, which qio does not read",
      "`b` is a legacy list, which qio does not read"
    )
  )
  file <- open_parquet(path)
  withr::defer(close_parquet(file))
  for (selector in c("a", "a.array", "a.array.x", "b", "b.b_tuple.x")) {
    expect_error(
      collect(file, columns = selector),
      class = "qio_error_nested_unsupported",
      label = selector
    )
  }

  # A LIST whose middle level is not repeated, or whose element is: a
  # repetition_type in the footer changed, zigzag 0x04 (REPEATED) to 0x00
  # (REQUIRED) for l.list, 0x02 (OPTIONAL) to 0x04 for l.list.element. The
  # shape is refused before any page is read, so the levels never matter.
  for (edit in list(c(1913, 0x04, 0x00), c(1926, 0x02, 0x04))) {
    path <- patched_fixture("nested_shapes-plain.parquet", list(edit))
    seen <- read_skipping(path)
    expected <- expected_nested_shapes()
    expected$l <- NULL
    expect_identical(seen$result, expected)
    expect_identical(seen$condition$columns$path, "l.list.element")
    expect_identical(seen$condition$columns$reason, "legacy list")
  }

  # parquet-mr's two-level list of lists.
  path <- ext("old_list_structure.parquet")
  seen <- read_skipping(path)
  expect_identical(ncol(seen$result), 0L)
  expect_identical(nrow(seen$result), 1L)
  expect_identical(seen$condition$columns$path, "a.array.array")
  expect_identical(seen$condition$columns$reason, "legacy list")
  expect_identical(read_plan(path)$shape, NA_character_)
  expect_error(
    read_parquet(path, columns = "a"),
    class = "qio_error_nested_unsupported"
  )
})

test_that("bare repeated fields are refused at any depth (#93)", {
  # An unannotated group over a repeated group.
  path <- ext("repeated_no_annotation.parquet")
  seen <- read_skipping(path)
  expect_identical(seen$result, data.frame(id = 1:6))
  expect_identical(
    seen$condition$columns,
    data.frame(
      path = c("phoneNumbers.phone.number", "phoneNumbers.phone.kind"),
      group = c("phoneNumbers.phone", "phoneNumbers.phone"),
      reason = c("repeated field", "repeated field"),
      stringsAsFactors = FALSE
    )
  )
  expect_identical(
    read_plan(path)$note[[2]],
    "`phoneNumbers.phone` is a repeated field, which qio does not read"
  )
  # Its ancestor is not refused: selecting it skips the same leaves.
  expect_message(
    expect_identical(
      read_parquet(path, columns = "phoneNumbers"),
      nested_frame(stats::setNames(list(), character(0)), 6L)
    ),
    class = "qio_message_nested_skipped"
  )
  for (selector in c("phoneNumbers.phone", "phoneNumbers.phone.kind")) {
    expect_error(
      read_parquet(path, columns = selector),
      class = "qio_error_nested_unsupported",
      label = selector
    )
  }

  # Repeated leaves, top level and inside a required group.
  path <- ext("repeated_primitive_no_list.parquet")
  seen <- read_skipping(path)
  expect_identical(dim(seen$result), c(4L, 0L))
  expect_identical(
    seen$condition$columns,
    data.frame(
      path = c(
        "Int32_list",
        "String_list",
        "group_of_lists.Int32_list_in_group",
        "group_of_lists.String_list_in_group"
      ),
      group = c(
        "Int32_list",
        "String_list",
        "group_of_lists.Int32_list_in_group",
        "group_of_lists.String_list_in_group"
      ),
      reason = rep("repeated field", 4L),
      stringsAsFactors = FALSE
    )
  )
  expect_identical(read_plan(path)$shape, rep(NA_character_, 4L))
  for (selector in c("Int32_list", "group_of_lists.Int32_list_in_group")) {
    expect_error(
      read_parquet(path, columns = selector),
      class = "qio_error_nested_unsupported",
      label = selector
    )
  }
})

test_that("a MAP without a value is a legacy map; its neighbours read (#93)", {
  path <- ext("map_no_value.parquet")
  seen <- read_skipping(path)
  keys <- list(1:3, 4:6, 7:9)
  expect_identical(
    seen$result$my_map,
    lapply(keys, function(k) nested_map(k, rep(NA_integer_, 3L)))
  )
  expect_identical(seen$result$my_list, keys)
  expect_identical(names(seen$result), c("my_map", "my_list"))
  expect_identical(
    seen$condition$columns,
    data.frame(
      path = "my_map_no_v.key_value.key",
      group = "my_map_no_v",
      reason = "legacy map",
      stringsAsFactors = FALSE
    )
  )
  plan <- read_plan(path)
  expect_identical(plan$shape, c("map", "map", NA, "list"))
  expect_identical(
    plan$note[[3]],
    "`my_map_no_v` is a legacy map, which qio does not read"
  )
  expect_error(
    read_parquet(path, columns = "my_map_no_v"),
    class = "qio_error_nested_unsupported"
  )

  # A MAP whose middle level is not repeated, or whose value is: in
  # nested_shapes-plain.parquet's footer, m.key_value's repetition_type goes
  # from zigzag 0x04 (REPEATED) to 0x00 (REQUIRED), or m.key_value.value's
  # from 0x02 (OPTIONAL) to 0x04.
  for (edit in list(c(1998, 0x04, 0x00), c(2032, 0x02, 0x04))) {
    path <- patched_fixture("nested_shapes-plain.parquet", list(edit))
    seen <- read_skipping(path)
    expected <- expected_nested_shapes()
    expected$m <- NULL
    expect_identical(seen$result, expected)
    expect_identical(
      seen$condition$columns$path,
      c("m.key_value.key", "m.key_value.value")
    )
    expect_identical(seen$condition$columns$reason, rep("legacy map", 2L))
  }
})

test_that("a VARIANT group is refused whole, shredded or not (#93)", {
  # Without the VARIANT rule its `metadata` and `value` leaves would read as
  # an ordinary struct of binaries.
  path <- ext("shredded_variant-case-001.parquet")
  seen <- read_skipping(path)
  expect_identical(seen$result, data.frame(id = 1L))
  expect_identical(
    seen$condition$columns$path,
    c(
      "var.metadata",
      "var.value",
      "var.typed_value.list.element.value",
      "var.typed_value.list.element.typed_value"
    )
  )
  expect_identical(seen$condition$columns$group, rep("var", 4L))
  expect_identical(seen$condition$columns$reason, rep("VARIANT", 4L))
  plan <- read_plan(path)
  expect_identical(plan$shape, c("flat", rep(NA, 4L)))
  expect_identical(
    unique(plan$note[-1]),
    "`var` is a VARIANT, which qio does not read"
  )
  for (selector in c("var", "var.metadata", "var.typed_value")) {
    expect_error(
      read_parquet(path, columns = selector),
      class = "qio_error_nested_unsupported",
      label = selector
    )
  }
})

# --- Corrupt files (#89) ---------------------------------------------------------
#
# Each test changes bytes of nested_shapes-plain.parquet (uncompressed, no
# dictionary pages, one row group) at offsets read from a hex dump with a
# Thrift compact-protocol decoder; patched_fixture() checks the old byte first.
#
# Native guards of qio_file.c that no file can reach from R, and why:
# - "repetition level of %d, above its maximum": every leaf qio reads has a
#   maximum repetition level of 1, a bit width of 1, so no bit-packed value
#   exceeds it, and carquet masks an RLE run's value to the bit width (#88).
# - "yielded %lld of %lld values": carquet returns 0 values only once the
#   chunk's footer count is used up, which ends the loop first, or for an
#   empty page, which it skips; it never returns more than asked. A footer
#   count above or below what the pages hold fails as "cannot decode"
#   instead.
# - "cannot open column" and "cannot inspect column": carquet fails to open
#   a chunk only for a row group or column out of range or a chunk without
#   metadata, and each of those already failed carquet's chunk-metadata
#   call, reported as "cannot read the value count".
# - "cannot read schema element", "has more leaves than columns" and "does
#   not describe all %d columns": carquet counts the leaves and builds their
#   paths from the same schema elements qio walks.
# - R's "decoded N values for M present entries" (R/parquet-nested.R): C
#   counts the present values with the same rule, maximum definition level,
#   and places exactly that many.

test_that("a definition level above its maximum is an error (#89)", {
  # s.a: maximum definition level 2, a bit width of 2. Its levels are one
  # bit-packed group, 2,0,1,2 in byte 135; row 2's 0 becomes 3.
  path <- patched_fixture(
    "nested_shapes-plain.parquet",
    list(c(135, 0x92, 0x9e))
  )
  expect_error(
    read_parquet(path, columns = "s"),
    "column 's.a' of row group 1 has a definition level of 3, above its maximum of 2"
  )
})

test_that("a row group whose first entry continues a row is an error (#89)", {
  # l.list.element: the first repetition level, bit 0 of byte 598, set to 1.
  path <- patched_fixture(
    "nested_shapes-plain.parquet",
    list(c(598, 0x86, 0x87))
  )
  expect_error(
    read_parquet(path, columns = "l"),
    "column 'l.list.element' of row group 1 does not start at a row"
  )
})

test_that("a negative value count in the footer is an error (#89)", {
  # s.a's ColumnMetaData num_values, zigzag 0x10 (8), becomes 0x0f (-8).
  path <- patched_fixture(
    "nested_shapes-plain.parquet",
    list(c(2409, 0x10, 0x0f))
  )
  expect_error(
    read_parquet(path, columns = "s"),
    "cannot read the value count of column 's.a' in row group 1"
  )
})

test_that("a footer row count the levels disagree with is an error (#89)", {
  # The row group's num_rows, zigzag 0x10 (8), becomes 0x12 (9): a struct
  # leaf and a list leaf each still hold eight rows.
  path <- patched_fixture(
    "nested_shapes-plain.parquet",
    list(c(3748, 0x10, 0x12))
  )
  expect_error(
    read_parquet(path, columns = "s"),
    "column 's.a' has 8 rows; the file's row groups have 9",
    fixed = TRUE
  )
  expect_error(
    read_parquet(path, columns = "l"),
    "column 'l.list.element' has 8 rows; the file's row groups have 9",
    fixed = TRUE
  )
})

test_that("a MAP whose key and value disagree on entries is an error (#89)", {
  # m.key_value.value gains a tenth level entry: its page header's and
  # chunk's num_values go from 9 to 10 (zigzag 0x12 to 0x14), and the spare
  # padding slot after its nine repetition levels (bit 1 of byte 1245)
  # becomes 1, an extra entry in row 8 at definition level 0, so it has no
  # value and the row count holds. The key keeps nine.
  path <- patched_fixture(
    "nested_shapes-plain.parquet",
    list(c(1200, 0x12, 0x14), c(3095, 0x12, 0x14), c(1245, 0x00, 0x02))
  )
  expect_error(
    read_parquet(path, columns = "m"),
    "the key and value of a MAP disagree on their entries"
  )
})

test_that("a schema whose groups miscount their children is an error (#89)", {
  # s's num_children, zigzag 0x08 (4), becomes 3: k moves up beside s, so
  # the elements after it no longer follow carquet's column paths.
  path <- patched_fixture(
    "nested_shapes-plain.parquet",
    list(c(1829, 0x08, 0x06))
  )
  expect_error(read_plan(path), "cannot place leaf 17 in the schema tree")
  # The root's, zigzag 0x16 (11), becomes 10: tail is left outside it.
  path <- patched_fixture(
    "nested_shapes-plain.parquet",
    list(c(1812, 0x16, 0x14))
  )
  expect_error(read_plan(path), "cannot place leaf 17 in the schema tree")
})

test_that("a schema tree that misses a column is an error (#89)", {
  file <- open_parquet(ext("nested_shapes.parquet"))
  withr::defer(close_parquet(file))
  full <- schema(file)
  short <- full[-17, ]
  attr(short, "qio_nodes") <- attr(full, "qio_nodes")
  expect_error(
    read_plan(short),
    "the schema tree does not describe every column"
  )
})

# --- read_plan() (#108) -----------------------------------------------------------

test_that("read_plan() gives every leaf's shape, and says when it cannot (#108)", {
  file <- open_parquet(ext("nested_shapes.parquet"))
  withr::defer(close_parquet(file))
  plan <- read_plan(file)
  expect_identical(
    plan$shape,
    c(
      "flat",
      rep("struct", 5L),
      "list",
      "list",
      rep("map", 4L),
      rep("list", 4L),
      "flat"
    )
  )
  expect_true(all(plan$collectible))
  expect_true(all(is.na(plan$note)))

  # A schema data frame without its tree cannot place the nested leaves.
  bare <- schema(file)
  attr(bare, "qio_nodes") <- NULL
  plan <- read_plan(bare)
  expect_identical(plan$shape, c("flat", rep(NA, 15L), "flat"))
  expect_identical(plan$collectible, c(TRUE, rep(FALSE, 15L), TRUE))
  expect_identical(
    unique(plan$note[2:16]),
    paste0(
      "nested or repeated column is skipped; the schema has no group ",
      "structure to place it"
    )
  )
})

test_that("`tz` applies to a timestamp inside a list (#108)", {
  # ts holds UTC-adjusted instants: `tz` changes only how they print.
  result <- read_parquet(
    ext("nested_shapes.parquet"),
    columns = "ts",
    tz = "America/New_York"
  )
  expected <- lapply(expected_nested_shapes()$ts, function(x) {
    if (!is.null(x)) {
      attr(x, "tzone") <- "America/New_York"
    }
    x
  })
  expect_identical(result$ts, expected)
})
