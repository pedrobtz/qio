# Find the null rows of a struct column

qio reads a Parquet struct as a data-frame column. A null struct and a
struct whose fields are all null both have `NA` in every field, so an
optional struct carries which rows are null itself. `is_null_struct()`
returns that.

## Usage

``` r
is_null_struct(x)
```

## Arguments

- x:

  A data-frame column that
  [`collect()`](https://pedrobtz.github.io/qio/reference/collect.md) or
  [`read_parquet()`](https://pedrobtz.github.io/qio/reference/read_parquet.md)
  returned for a Parquet struct, or any data frame.

## Value

A logical vector with one value per row of `x`: `TRUE` where the struct
is null. A required struct, or any data frame qio did not make, is never
null, so the result is all `FALSE`.

Row subsetting and row assignment (`x[i, ]`, `x[i, ] <- value`, and the
same on the data frame holding `x`) keep the mask in step, and so do
vctrs, dplyr and tibble when they reorder, filter, join or combine rows
([`dplyr::arrange()`](https://dplyr.tidyverse.org/reference/arrange.html),
[`dplyr::bind_rows()`](https://dplyr.tidyverse.org/reference/bind_rows.html),
[`vctrs::vec_rbind()`](https://vctrs.r-lib.org/reference/vec_bind.html));
a row a join adds for an unmatched key is null. Assigning whole rows
takes the mask of the rows assigned, and a plain data frame's rows are
not null; editing fields (`x$a <- value`, `x[i, "a"] <- value`) leaves
the mask as it was. Base [`rbind()`](https://rdrr.io/r/base/cbind.html)
does not carry the mask, and `is_null_struct()` then refuses, with an
error of class `qio_error_stale_null_mask`, rather than guess.

## See also

The "Nested columns" section of
[`collect()`](https://pedrobtz.github.io/qio/reference/collect.md).

## Examples

``` r
path <- tempfile(fileext = ".parquet")
write_parquet(data.frame(x = 1:3), path)
is_null_struct(read_parquet(path))
#> [1] FALSE FALSE FALSE
```
