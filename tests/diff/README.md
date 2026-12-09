# Differential tests

`make test-differential` runs a batch of OData requests through the library
(`ODataQuery.parse` → `ODataProvider.fetch` → `ODataExpand.apply`) against a **live**
database and prints every result row as JSON. It asserts nothing. For collection requests
this is what `ODataService` runs for a GET when no authorizer is registered; the service also
calls `ODataAuth.authorizeFilterNav` and `ODataExpand.applyAuthorized`, which the harness
skips. You run it once per engine against the **same data** and diff the
two outputs, which shows where the engines (or their Genero drivers) behave differently.

It complements the portability suite (`make test-portability`), which asserts fixed
expectations. This one finds differences you did not think to assert.

## Running it

```bash
# one run per engine; the FGLPROFILE decides which database the name maps to
FGLPROFILE=$PWD/examples/fglprofile.informix ODATA_DB=adventureworks \
  make test-differential > informix.txt
FGLPROFILE=/path/to/fglprofile.pgs ODATA_DB=adventureworks \
  make test-differential > postgres.txt

# the first line names the database and driver, so skip it
diff <(tail -n +2 informix.txt) <(tail -n +2 postgres.txt)
```

`ODATA_DIFF_CONFIG` and `ODATA_DIFF_CASES` select the `.odata` config and the cases file
(absolute paths; the run happens from `examples/`). The defaults are `aw-extended.odata`
and `cases.txt`. Without `make`: `fglrun tests/ODataDiff.42m <database> <config.odata>
<cases.txt>`, with `FGLLDPATH` set as in the Makefile.

## Output

For each case: `### <label>`, then `ok count=N rows=N hasMore=B` and one JSON line per row,
or `ERR <code>: <message>`. The last line is `# cases=N errors=M`. An error is a result
like any other: the same request failing the same way on both engines is not a difference.

## Cases file

One case per line, `~`-delimited, `-` for an option that is not supplied (an empty field
means the same). Lines starting with `#` are comments.

```
coll~label~entity~select~filter~top~skip~count~orderby~expand~apply      (11 fields)
key~label~entity~key          (4 fields; key is "name=value,name=value", or a bare value)
```

A line with a different kind or field count is not run. It is printed as `### line N` (N is
the line number in the file) followed by `ERR BadCase: ...`, and counted in `errors`.

`key` cases go through `ODataProvider.fetchByKeys` with a simplified key parser, because
`ODataService.parseKeyPredicate` is private. It does not trim, does not strip the quotes
from a `'...'` string value and splits on every comma, so use numeric keys (all current `key`
cases are). A `key` case cannot carry `$expand`, which the service allows on a key request.

## Batches

| Config | Cases | What it covers |
|---|---|---|
| `aw-extended.odata` | `cases.txt` (137) | Reads across every column type, boolean/numeric/string/date filters and functions, logic and `in`, lambda `any`/`all`, ordering, paging, `$select`, `$expand`, `$apply`, key lookups |
| `aw-extended.odata` | `cases-dates.txt` (10) | Date filters whose windows contain rows (see below) |
| `aw-big.odata` | `cases-big.txt` (4) | `$expand` over up to 1000 parent rows, so the child `IN` list has up to 1000 bound parameters (`pageSize` is 1000 in this config). `U04` deliberately exceeds `expandMaxRows`, so this batch ends with `errors=1` |
| `aw-group-noquote.odata` | `cases-group.txt` (12) | Reserved-word column `salesterritory.group` in every clause the library generates, with no `identifierQuote` |
| `aw-group-quote.odata` | `cases-group.txt` (12) | The same cases with `"identifierQuote": "\""`. Needs `DELIMIDENT=y` in the environment on Informix and `ifxemul.dblquotes = false` in the FGLPROFILE on PostgreSQL; without it every case fails with `-201` |

`aw-extended.odata` exposes more columns than `examples/adventureworks.odata` so that every
`Edm` type is read. `aw-big.odata` differs from it only in `pageSize`.

## Data assumptions

The cases were written against an AdventureWorks copy whose dates are shifted to 2022–2025
(orders run from 2022-05-30 to 2025-06-29). On a copy with the original 2011–2014 dates the
date windows in `cases-dates.txt` return no rows: the two engines still agree, but the cases
no longer exercise date filtering. The cases that name specific keys or values assume the usual AdventureWorks content.

`E01`, `E02` and `E06` use the original 2011–2014 dates, so on the shifted data they return
no rows on any engine and cannot show a difference; `T01`–`T03` in `cases-dates.txt` cover
the same ground with rows. `C10` and `C14` (negative values) only show that the literal
parses, because AdventureWorks has no negative values, and `A10` is empty because no order
has a comment. These cases carry "(empty ...)" in their labels.

The lambda cases (`any()` / `all()`) look up the child rows of each parent row. On a large
copy with no indexes, such as a SQLite copy of AdventureWorks, they can run for minutes.
Index the join columns first.

## Differences to expect

Identical output is not the goal. Some differences come from the engines, not the library:
where NULLs sort, how `VARCHAR` is collated, whether a date-only string can be bound against
a `DATETIME` column, and nested `$expand=…($top=n)` without `$orderby`, which returns
arbitrary rows on every engine. The README section "Informix" lists what was seen on
Informix versus PostgreSQL.
