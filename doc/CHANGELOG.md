# Changelog: v0.5.3 to v0.5.4

## New features

### Full YottaDB Call-In interface support

- Added `src/libs/ydbci.nim`, a complete typed wrapper for the YottaDB Call-In
  interface.
- Covers all call-in types and directions:
  - `ydb_int_t`, `ydb_uint_t`, `ydb_long_t`, `ydb_ulong_t`, `ydb_int64_t`,
    `ydb_uint64_t`, `ydb_float_t`, `ydb_double_t`
  - `ydb_char_t*`, `ydb_string_t*`, `ydb_buffer_t*`
  - input (`I`), output (`O`), input/output (`IO`) parameters and return values
- Supports `ydb_ci`, `ydb_ci_t`, `ydb_cip` and `ydb_cip_t`, including cached
  `ci_name_descriptor` handles.
- The underlying C bindings were added to `src/libs/libydb.nim`
  (`ydb_ci*`, `ydb_cip*`, `ydb_ci_tab_open/switch`, `ydb_ci_get_info`,
  `gparam_list`, `ci_name_descriptor`, `ydb_call_variadic_plist_func`,
  `ydb_zstatus`); `ydbci` is exported from `yottadb`.
- Added call-in table management and introspection:
  `ydb_ci_tab_open`, `ydb_ci_tab_switch`, `ydb_ci_get_info`.
- Added typed argument constructors (`ciInt`, `ciUint`, `ciLong`, `ciUlong`,
  `ciInt64`, `ciUint64`, `ciFloat`, `ciDouble`, the corresponding `*Ptr`
  constructors, `ciStr`, `ciChar`, `ciBuf`) and storage helpers
  (`YdbString`, `YdbBuffer`, `YdbCharArray`).
- Two invocation styles:
  - Compile-time direct variadic calls (`ciCallC`, `ciCallCT`, `ciCipC`,
    `ciCipCT`, plus `ciCallAnyC`/`ciCipAnyC` which select `_t` with
    `--threads`). These support every type, including by-value
    `ydb_float_t`/`ydb_double_t`.
  - Dynamically built argument lists (`ciCall`, `ciCallT`, `ciCallRet`,
    `ciCip`, ...) using `ydb_call_variadic_plist_func` and `gparam_list`.
- The dynamic path cannot transport by-value `ydb_float_t`/`ydb_double_t`
  (the C ABI passes those in floating-point registers); it raises a clear
  `YdbError` instead. Use the direct calls or pointer parameters
  (`I:ydb_float_t*`/`I:ydb_double_t*`) for such signatures.
- Documented that a process must not mix the Simple API and SimpleThreadAPI.

### DSL and API

- Implemented the `Order ....val` postfix. It now returns the value of the
  next/subsequent node instead of an empty string.
- The `ydb:` block now accepts indirection writes with subscripts, e.g.
  `@gbl(1) = value` in addition to `@gbl = value`.
- Exported string decompression helpers `decompressGzip`, `decompressZlib`,
  `decompressLz4` and `decompressZstd`.
- Added `src/libs/ydbgeo.nim` with `GeoPoint`/`GeoBox` (`initGeoPoint`,
  `initGeoBox`, `distanceKm`, `distanceMeters`, `distanceSquaredKm`,
  `boundingBox`, `withinRadius`, `withinSquare`, `withinBox`), exported from
  `yottadb`.
- `OrderItr` distinguishes start points from nodes: a subscript that addresses an
  existing node iterates its children (`OrderItr ^LL("HAUS")` and
  `OrderItr ^LL(house)` -> `ELEKTRIK`, ...), a key without children stays the
  start point of its level (`^LL(house, "F")` continues with `FLAECHEN`).
- Removed the unused `BROTLI` postfix entries (supported compression postfixes
  remain `.gzip`, `.zlib`, `.lz4`, `.zstd`).

### SQL-like query layer (`ydbsql`)

- Added `src/libs/ydbsql.nim`, a query layer over the serialized objects, and
  exported it from `yottadb`:
  - typed builder: `select(Person).where(age > 40).orderBy(name).limit(5)`
    with compile time checked field names and value types;
  - text form: `sql(Person, "WHERE city = 'Bern' ORDER BY name LIMIT 3")`;
  - `all`, `count`, `first`, `deleteAll` and a lazy `items` iterator;
  - index aware: `==`/`startsWith` on an `{.INDEX.}` field are answered from
    the index, `orderBy` on an indexed field walks the index in order (so
    `limit` stops early), everything else is a filtered scan;
  - joins: `for (u, o) in select(User).join(Order, id == customerId)` pairs
    the rows of two tables on one field each (the SQL
    `INNER JOIN ... ON user.id = order.customerId`). Either side may be a type
    or a `select` query; the lookup of the right rows is an index hit when the
    right join field has an `{.INDEX.}` pragma. Join fields may be unqualified,
    qualified by type name, or qualified by the enclosing loop variables
    (`c.poi == p.id`). `all`, `count` and `first` work on a join as on a query.
    When the right join field is the type's single `{.ID.}` field, the match
    lookup loads the record directly by key instead of scanning.
  - left joins: `for (u, o) in select(User).leftJoin(Order, id == customerId)`
    keeps every left row and yields `(left, Option[right])`, so a row without a
    match comes back as `none` (the SQL
    `LEFT JOIN ... ON user.id = order.customerId`).
  - right joins: `select(User).rightJoin(Order, id == customerId)` keeps every
    right row and yields `(Option[left], right)`; the left side is read once
    into a key -> rows table, so it costs one pass over each side (the SQL
    `RIGHT JOIN ... ON user.id = order.customerId`).
  - full joins: `select(User).fullJoin(Order, id == customerId)` keeps both
    sides and yields `(Option[left], Option[right])` - matches, left rows
    without a match and right rows without a match (the SQL
    `FULL OUTER JOIN ... ON user.id = order.customerId`).
  - nested field paths: `where(home.city == "Gata de Gorgos")`,
    `orderBy(home.zip)` and `WHERE home.city = 'Zug'` in the text form. Paths
    are type checked and combined freely with top level fields; a nested path
    is never index-served (only top level fields can carry an index), so it is
    answered by a scan. `groupBy` keys stay top level.
  - `like` predicate (and `LIKE` in the text form): SQL patterns with `%`
    (any run) and `_` (one character), e.g.
    `where(city like "%heim%")`. A literal prefix (`"Heim%"`) is served by the
    index, the rest is matched per record. Case sensitive.
  - `like` combines with `and` in any position
    (`where(city like "%a%" and iso3 == "DEU" and age > 1)`): because `like` is
    a command call in Nim, the parser moves the `and` into the pattern, which
    the macro rewrites back (`normalizeCond`/`toDnf`).
  - `in` predicate: SQL form `field in [v1, v2]` / `field notin [v1, v2]`
    and Nim-style membership `value in field` / `value notin field` (for a
    `seq` field every element is checked; for a `seq[object]` field its
    string/`seq[string]` fields are checked).
  - `between` predicate: `field between low and high` (inclusive), also
    `between(field, low, high)` and `field.between(low, high)`.
  - `or` and parentheses: `where(city == "Bern" or city == "Zug")`,
    `where((a == 1 or b == 2) and c == 3)`. The condition of a `where` call is
    rewritten into disjunctive normal form (`Select.groups`), `and` binds
    tighter than `or`, `where` calls are AND-ed. In the text form `OR` and
    parentheses are parsed too. When every alternative of an `or` has an
    indexable condition, the index hits are unioned and de-duplicated,
    otherwise the table is scanned.
  - SQL spelling `field = value` is accepted as `==` (Nim parses it as a named
    argument; the macro rewrites it) where Nim allows it.
  - Joins on a single `{.REF.}` field compare the stored reference id, and a
    join whose right field is the type's single `{.ID.}` field does a direct
    record lookup instead of a full scan per left row.
  - Geospatial support: `GeoPoint` with `distanceKm`, `distanceMeters`,
    `distanceSquaredKm`, `boundingBox`, `withinRadius`, `withinSquare` and
    `withinBox`; `where` accepts `withinRadius(pos, center, km)`,
    `withinSquare(pos, center, km)` and `withinBox(pos, box)` on `GeoPoint`
    fields.
  - `groupBy` with aggregation: `select(City, keyDepth = 2).groupBy(iso3,
    sum(population))` returns a `seq` of named tuples with the group keys and
    the aggregates, sorted by the keys. Aggregates: `sum`, `min`, `max`,
    `avg`/`mean`, `count()`, optionally renamed with `name = agg(field)`.
    Without an aggregate `groupBy(key)` returns the distinct key values. The
    aggregation consumes the query result, so `where`/`orderBy`/`limit` filter
    its input. A `having` on the `groupBy` result filters aggregated rows by
    their aliases (`groupBy(city, cnt = count()).having(cnt > 1)`).
- Index entries now store the **record key** instead of the id field value:
  `^%<Type><FIELD>(value, record subscripts...)`. This is what makes an index
  hit loadable for multi subscript records (`saveObject(@[country, city], o)`),
  which the old `(value, id)` form could not express. Records indexed by older
  versions have to be re-saved (the stale nodes can be removed by killing the
  index globals).
- Indexed fields may now be numeric, `char`, `enum` and `bool`; their index
  value is the canonical text (`indexValueOf`), and the query layer converts
  query text with the matching `toFieldValue`.

### Object serialization (`ydbser`)

- New `{.ID.}` and `{.REF.}` pragmas. `{.ID.}` marks the primary key field of a
  type, so `saveObject(o)` and `deleteObject(o)` derive the record key from it
  (several `{.ID.}` fields form a composite key). A `{.REF.}` field on a
  single object (`^City("C1","poi")="108"`) or a `seq[object]`
  (`^City("C1","pois",0)="107"`) stores only the ids of the referenced
  records and saves those records in the global of their own type
  (`^POI("107", ...)`, cascade). Loading resolves the references and raises
  `YdbError` for a missing referenced record; deleting the owner never deletes
  the referenced records. An `{.INDEX.}` on a `{.REF.}` field indexes the ids
  without loading them. `{.REF, LAZY.}` fields are skipped by `loadObject` by
  default (`lazy = true`); pass `lazy = false` to load them eagerly (also
  supported by `tryLoadObject`).
- **A record is now one MUMPS tree.** Embedded objects, tuples and
  `seq[object]` elements are stored *inline* below their field name
  (`^Customer(1,"profile","customerType")="1"`) instead of in a global per type
  (`^Profile(1,"customerType")="1"`). The old layout made two fields of the same
  type (`home: Address`, `work: Address`) overwrite each other, and a nested
  object collided with a top level record of the same type and id.
  `deleteObject` is now a single tree delete.
  **Data written by older versions has to be re-saved** to migrate it.
- Fixed: re-saving a shorter `seq`/`set` left the removed elements in the
  database (`@["a","b","c"]` -> `@["x"]` loaded as `@["x","b","c"]`).
- Fixed: index entries were not updated when an indexed field changed, index
  values containing a comma were split, and the index global was derived from
  `typeof(T)` instead of the saved global name.
- Fixed: loading a `char` field from an empty/missing node raised
  `IndexDefect`; the field keeps its default now.
- `array` and `Table`/`OrderedTable` fields now fail at compile time with a
  clear message instead of silently writing broken data; `seq[int]`,
  `seq[bool]`, `seq[enum]` and `set[enum]`/`set[bool]` round-trip correctly
  (enums are stored as their ordinal).
- Performance: point operations go through one thread-local view key and each
  subscript walk allocates one cursor key. Saving a record is ~25% faster,
  loading it ~2x faster.
- Index globals now start with `%` and keep the type name's case while
  upper-casing only the field name: `^CityISO3` becomes `^%CityISO3`. Kill the
  old `^<Table><FIELD>` index globals and re-save the records when upgrading.
- Index global names are now derived with `indexNamePart` (field name upper
  cased, everything YottaDB does not allow removed), so a field with an
  underscore in its name can be indexed: `user_id {.INDEX: "id".}` is stored in
  `^%OrderUSERID` instead of the invalid `^OrderUSER_ID`. All-alphanumeric field
  names keep the global they had, apart from the new `%` prefix.
- New public helpers for query layers: `indexGlobal`, `indexValueOf`,
  `indexNamePart`,
  `indexRecords`, `indexRecordsPrefix`, `indexAll`, `tryLoadObject` and
  `deleteObject` with an explicit global name.

### Database statistics and timing

- `DBStats` is now declared in `ydbtypes` (exported via `yottadb`) together with
  `hrTime(DBStats)`; `ydbutils.countKeys` and `ydbutils.countGlobalDetail`
  collect order/query counts, key and value length (total, min, max) and the
  duration of a global.
- The `ydbutils` timing helpers are exported: `getDuration` (now returns a
  `(value, unit)` tuple and has a `DBStats` overload), `timed`, `timed_ms` and
  `timed_rc`.

### Benchmarks

- Added a `nimble bench` task.
- Moved the benchmarks from `src/examples` to `src/benchmarks` and added
  `src/benchmarks/dsl_benchmarks.nim`; the `3n1` solver benchmark is now part
  of `nimble bench`.
- Benchmarks are no longer part of the unit test suite, keeping `nimble test`
  fast.

## Fixes

- Fixed `Order .val` (see above).
- Fixed indirection assignment with subscripts inside `ydb:` blocks.
- Made `src/tests/compression.nim` self-contained: it now compresses the
  project's own source code instead of reading word data from another
  project's `^stopwordsDE` global.

## Tests

- Added `src/tests/callin_types.nim`, covering every call-in type, all
  directions, return values, binary `ydb_string_t*` data, output
  `ydb_string_t*`/`ydb_buffer_t*`/`ydb_char_t*` parameters, `ydb_cip`,
  threaded entry points, call-in table switching and signature introspection.
- Added typed call-in fixtures to `m/callm.ci` and `m/callm.m`.
- Reworked and deduplicated the DSL tests (`setget`, `setgetlocal`, `dsl_test`,
  `dsliterators`, `ydbdsl_test`) into systematic coverage of variable kinds,
  subscript forms, value operations, conversions, Query/Order and
  QueryItr/OrderItr postfixes.
- `src/tests/callin.nim` now configures its own call-in fixtures and skips
  cleanly when YottaDB or the fixtures are unavailable.
- Added SQL and serialization coverage for `{.ID.}`/`{.REF.}` (single objects,
  sequences and lazy loading), index maintenance, query joins, grouping/having
  and geospatial predicates.
- All unit tests compile with both `--threads:off` and `--threads:on`.

## Tooling and documentation

- Bumped the package version from 0.5.3 to 0.5.4.
- Updated the Nimble test, example and benchmark lists.
- Added `src/tests/callin_types` and `m/*.o` to `.gitignore`.
- `src/examples/sayHello.nim` simplified to focus on `Set:`/`Get` and the
  `ydb:` block.
- Added the `src/examples/geo.nim` example: `OrderItr` over a global of
  countries and cities, including start-point traversal.
- Refreshed `README.md` for the `ydb:` block and the `OrderItr` iterators.
- Documented the typed Call-In API in `doc/callin_interface.md`,
  `doc/user_guide.md` and `doc/dsl.md`.
- Updated `bash/create_db.sh` (journaling disabled for the local test
  database).


# Changelog: v0.4.11 to v0.5.1

## Breaking changes

- Reworked the database API around `YdbKey`; `YdbKey` is now the primary key
  representation for direct API calls and iterators.
- Removed the `seq[string]` subscript API. Pass subscripts individually or
  manage them through `YdbKey.setSub`, `YdbKey.addSub`, and the related key
  methods instead.

## New features

- Added a `ydb` statement block for writing YottaDB globals and indirections
  with caret syntax:

  ```nim
  ydb:
    ^Customer(4711, "name") = "Lothar"
    let value = ^Customer(4711, "name")
  ```
- Added reusable `YdbKey` support with mutable name and subscript buffers,
  integer, float, boolean, string, and character subscript setters, subscript
  removal/clearing, key conversion, and key buffer access.
- Added support for passing Nim types to `Transaction` macros.
```nim
let obj4712 = Customer(name: "martina", age: 99)
rc = Transaction(obj4712):
    let obj = cast[ptr Customer](param)[]
    saveObject[Customer](4712, obj)
```
- Added indirection caching and an indirection-key cache that improve repeated
  indirection and DSL lookups.
- Added `OrderItr.SV` support.
- Expanded postfix support to work with integer, floating-point, and boolean
  values, YottaDB variables, and YottaDB special variables.
- Nim procedures can now be used as postfix functions on global variables.
- `Get` can now access special variables without brackets.
- Improved `Get .seqXXX` sequence handling and added a benchmark and tests.
- Added a `Ctrl-C` handler.
- `saveObject` and `loadObject` can now use a caller-selected global name.
- Added database backup and extract scripts.
- Added a YottaDB key micro-benchmark.
- Support for lz4, zstd added

## API and implementation improvements

- Simplified and unified direct database operations around `YdbKey`.
- Updated `OrderItr` and `QueryItr` to use `YdbKey` instead of separate
  subscript representations.
- Refactored postfix parsing and numeric postfix handling.
- Optimized key operations, including zero-copy `keyOf` handling.
- Optimized `ydb_get` to avoid an unnecessary `ydb_data` call.
- Added YdbVar normalization checks and reduced work in hot database paths.
- Improved indirection parsing and thread-local key reuse.
- Added configurable dynamic loading of `libyottadb.so`.
- Removed the YottaDB release-version dependency from `nim.cfg`.

## Fixes

- Fixed the `ydbkey` test.
- Updated binary and DSL tests for the new key and transaction APIs.
- Updated transaction, threaded transaction, and iterator examples.

## Tooling and documentation

- Bumped the package version from 0.4.11 to 0.5.1.
- Updated the Nimble test and example lists.
- Added new YdbKey, sequence, indirection, special-variable, and transaction
  tests.
- Expanded the DSL, user guide, YottaDB API, and changelog documentation.
- Added examples for vision processing and YdbKey benchmarking.


# Changelog for version 0.4.6
- .binary postfix has been removed. Handling of data sizes > 1MB now fully transparent with Set / Get
- .OrderedSet postfix has been removed and replaced through the seqString/seqInt/seqFloat/seqBool family.
- Each postfix returns a sequence of the given type for data that is stored in a comma separated list
  Set: ^data("int")="1,2,3,4,5"
  let s = Get ^data("int").seqInt 
  echo s -> @[1,2,3,4,5]
- dbstats added to simply write a snapshot of database statistics of the current process
- Set can now compress the value with a '.gzip' or '.zlib' postfix. This will also work for sequences.
    var data: seq[int]
    ... fill data[0]..[n] ...
    Set: ^Sequence(1) = data.gzip
    assert data == Get ^Sequence(1).seqInt.gzip
  The Get operation needs to be correctly used. In future versions there may be a Meta-Data driven approach to handle this kind of data automatically.
  The compression ratio is around 4:1 with gzip and may be faster (depends on size)
- ydb_delete_node and ydb_delete_tree are now unified to ydb_delete(.., YDB_DEL_NODE | YDB_DEL_TREE)

# Changelog for version 0.4.5
- Serialization now supports an .INDEX. pragma on data fields. The index is automatically created, modified or deleted for each field.
```nim
type
    Registration* = object of RootObj
        id*: string
        name*: string
        password*: string
        email* {.INDEX: "id".} : string
        message*: string
        country* {.INDEX: "id".} : string
        plan* {.INDEX: "id".} : string = "starter"
        terms* {.INDEX: "id".} : bool
        status* {.INDEX: "id".} : string
        time*: string
```

- The 'Transaction' macro now supports DSL when compiled with --thrads:on. The 'tptoken' is now injected into the db calls. All DSL's except 'Lock' is supported. Also Order/Query and OrderItr/QueryItr can be used inside multi-threaded 'Transaction'
- The DSL has a new `CallM` macro that allows to call the M's callin interface with either a string or a JSON Object.

## Breaking Changes
- Serialization does not longer support "Binary object stream". Only by 'decomposition' is available
- Use saveObject, loadObject, deleteObject for serialization

# Changelog for version 0.4.4
## Breaking Changes
- The DSL names have been renamed to avoid namespace problems (g.E. 'kill' is also used in std/os)
- setvar -> Set, get -> Get, kill -> Kill, etc.


# Changelog for version 0.4.2
- The transaction macros have been refactored and simplified
- There is no longer a need to number transactions (Transaction1, TransactionMT1)
  'Transaction' handles now both, single- and multi-threaded transactions
- The code for Query/Order iterators has been refactored and simplified
- Bugfix #42 (Kill: ^gbl, @gbl) Mixed Global's with Indirections
- Some code refactorings
# Changelog for version 0.4.0
- Upgrade YottaDB to version 2.03
- Added TransactionMT templates for use in multi-threaded applications
- Reworked / extended transaction examples
- YdbVar now usable in multi-threaded applications
- Reworked YottaDB error handling (Restart/Rollback/Timeout,.)
- There are now 2 basic iterators 'QueryItr' that behaves like the M-function $Query and 'OrderItr' like $Order.
- Iterators now have the postfixes:
  - "count" - Count the number of entries
  - "key" - Return the full subscripted key (^Customer(1,"Name"))
  - "keys" - Return the full key as seq[string] (@["1", "Name"])
  - "kv" - Return the key and the value as tuple (^Customer(1,"Name"), "Lothar Jöckel")
  - "val" - Returns the value for the key 
  "reverse" - Traverses in backward direction

## Breaking Changes
- Iterators are moved from the ydbapi to the DSL
- Iterators are renamed to get closer to M semantics
There is now only 'OrderItr' and 'QueryItr'. The direction is per default forward.
'.reverse' traverses in reverse direction
```nim
for key in QueryItr ^Customer.reverse
  echo key  # ^Customer(99999,profile,name)
```
.reverse can be appended to another postfix:
```nim
for keys in QueryItr ^Customer.keys.reverse
  echo keys  # @["999999","profile","name"]
```
The 'hello_customer' example show the different form on how to use the iterators with the postfix .key, .keys, .value, .count
- iterators nextKeys, prevKeys, nextValues, prevValues, nextPairs, prevPairs, nextSubscript, prevSubscript, nextSubscriptValues, prevSubscriptValues, nextSubscriptPairs, prevSubscriptPairs
are now removed and replaced with 'OrderItr' and 'QueryItr'

# Changelog for version 0.3.3
## Breaking Changes
#### Get semantic changed
'Get' now returns always an empty string if no Data found in the database. This follows the semantic of M $get function. 
Before, an exception was thrown.

#### Iterator naming
The naming for the iterators has changed:
  - 'ydb_node_next_iter' -> 'QueryItr'
  - 'ydb_node_previous_iter' -> 'prevKeys'
  - 'ydb_subscript_next_iter' -> 'nextSubscript'
  - 'ydb_subscript_previous_iter' -> 'prevSubscript'
  - 'nextValues'
  - 'prevValues'

## New functionality
#### Transaction Macro
A `Transaction` macro simplifies the execution of transactions.
Before `Transaction` you have to write the code like:
```nim
proc bidTx(p0: pointer): cint {.cdecl.} =
    try:
        let first = (pid == Get @auction("Leader"))
        if not first:
            let price = Get @auction("Price").int
            let raisedBy = rand(1..10)
            let newprice = price + raisedBy
            Set:
                @auction("Leader") = pid
                @auction("Price") = newprice
    except:
        return YDB_TP_RESTART
    YDB_OK

while (Get @auction("Active")) == "Yes":
  var rc = ydb_tp(bidTx, "") # place bid
```
With the new `Transaction` macro you can now write:
```nim
while (Get @auction("Active")) == "Yes":
  let rc = Transaction:
    let first = (pid == Get @auction("Leader"))
    if not first:
      let price = Get @auction("Price").int
      let raisedBy = rand(1..10)
      let newprice = price + raisedBy
      Set:
        @auction("Leader") = pid
        @auction("Price") = newprice
```
There is no need anymore to check for YDB_TP_RESTART. This will be done inside the macro.
You can have up to 5 Transaction per compilation unit. (Transaction, Transaction2, Transaction3, Transaction4, Transaction5)

You cannot reuse the Transaction. If you need more than 5 transactions you can append them in `dsl.nim`.
```nim
template Transaction6*(body: untyped): untyped =
  tximpl("TX6"):
    body
  ydb_tp(TX6, "")
template Transaction6*(param: string = "", body: untyped): untyped =
  tximpl("TX6P"):
    body
  ydb_tp(TX6P, param)
```
#### Improved Transaction handling on restarts
All Simple-API calls to YottaDB now handle YDB_TP_RESTART and YDB_TP_ROLLBACK.

This can happen when the client calls an API function (g.e. ydb_increment_db) and an external process has commited on the same resource. In this case, YottaDB returns a YDB_TP_RESTART and calls the transaction logic again. The client code may decide to rollback the transaction by returning YDB_TP_ROLLBACK.

To handle this in the correct way the client transaction code needs to check for an exception. Getting the value of the YottaDB special var `$TRESTART` shows how many times a restart was requested from the DB. A maximum of 4 restarts are possible. There is a new example `bidwars` in the `m` folder that implements that.

```nim
proc bizzTX(p0: pointer): cint {.cdecl.} =
  try:
    let cnt = Increment ^CNT("up")
    ...
  except:
      echo getCurrentExceptionMsg(), " # of restarts:", $(Get $TRESTART)
      return YDB_TP_RESTART
  YDB_OK
```
#### Get
- Get now returns an empty string/int/float if no Data in the database found.
- Get allows now to set a default value.
```nim
  let valdefault = Get (^GBL(4711), default=4711)
  let valint = Get (^GBL(4711), default=4711).int
  let gbl = "^GBL(4711)"
  valindirekt = Get (@gbl, default="test")
  valindirekt = Get (@gbl("Test"), default="test")
```

# Changelog for version 0.3.1
## @ Indirection Index Extension
It is now allowed to extend the index of a variable that is defined as @ indirection.
```nim
var gbl = "^GBL"
Set: @gbl(1) = 1
assert "1" == Get @gbl(1)

Set: @gbl(1,"A") = "1A"
assert "1A" == Get @gbl(1, "A")

gbl = "^GBL(1,A)"
assert "1A" == Get @gbl

# ---- test with index in the variable ----
gbl = "^GBL(123815)"
Set: @gbl = "123815"
assert "123815" == Get @gbl

# Index extended
Set: @gbl(1) = "123815,1" # -> ^GBL(123815,1)
assert "123815,1" == Get @gbl(1)
Set: @gbl("ABC") = "ABC" # -> ^GBL(123815, "ABC")
assert "ABC" == Get @gbl("ABC")
Set: @gbl(123, "ABC") = "123ABC" # -> ^GBL(123815, 123, "ABC")
assert "123ABC" == Get @gbl(123, "ABC")

# With variable in the index
let id = "4714"
Set: @gbl(id, "ABC") = "idABC"
assert "idABC" == Get @gbl(id, "ABC")
Set: @gbl(@["XYZ", id, "ABC"]) = "XYZABC"
assert "XYZABC" == Get @gbl("XYZ", id, "ABC")
```
A simple example to show customers Data:
```nim
echo "Iterate over all customers Indirection"
    var (rc, gbl) = nextsubscript @"^CUSTOMER"
    while rc == YDB_OK:
      let name = Get @gbl("Name")
      let email = Get @gbl("Email")
      echo fmt"{gbl}: name: {name}, email:{email}"
      (rc, gbl) = nextsubscript @gbl
```
Prints out:
```bash
Iterate over all customers Indirection
^CUSTOMER(1): name: John Doe, email:john-doe.@gmail.com
^CUSTOMER(2): name: Jane Smith, email:jane.smith.@yahoo.com
```


# Changelog for version 0.3.0

## Breaking Changes for version 0.3.0
- DSL `delnode` has been renamed to `Killnode`. It kills (removes) a single node independent of descendents.
- DSL `deltree` has been renamed to `Kill`. It removes the nodes and the descendents
This is to bring nim-yottadb more close to M naming.
Simply rename all `deltree` to `Kill` and `delnode` to `Killnode`.

- Utility functions are refactored `ydbutils` now. Rename `import utils` to `import ydbutils`.

- deletevar has been replaced through `Kill` which does exactly that.

- `get` has been renamed to `Get` to be more consistent with setvar.

# Changelog for version 0.2.0
## DSL rewrite
The code to implement the Domain Specific Language (DSL) has been rewritten. Most changes where related to `Indirection`.

## deletevar
Instead of calling `deleteGlobal("^solver")`you can now use the DSL `Kill: ^solver`

## Indirektion with @
With the `@` (indirection) parameter you get now the full variablename with the key components `^global(1,A)`.
With that you can access all DSL methods:
Killnode @gbl, Get @gbl, Set: @gbl, ...

The following examples show a typical usage:
```nim
proc Gets(): seq[string] =
    var (rc, gbl) = nextnode: ^hello
    while rc == YDB_OK:
        result.add(gbl)
        (rc, gbl) = nextnode: @gbl

for id in Gets():
    let val = Get @id
```
 ## Tests
 Tests are now partially factored out to seperate files. Not yet complete.

## Breaking Changes for version 0.2.0
### next/prev
The familiy of next/prev node and next/prev subscript are now defaulting to the `@` indirection form.

That means that instead of a `seq[string]` which contains the key components, a single `string` with the variable name and the keys are now returned by default.

If you need the old `seq[string]` form, you have to add `.keys`to the variable.
```nim
var (rc: int, gbl: string) = nextnode: ^BENCHMARK2
```
Returns `^BENCHMARK(1,A)`.  With that, you can now call any further DSL command, like `Get @gbl``
```nim
var (rc: int, subs: seq[string]) = nextnode: ^BENCHMARK2().keys
```
returns `@["1", "A"]`.

### getblob
The `getblob` DSL no longer exists. Instead you can use `Get` and add `.binary` at the end of the variable. This can read Data > 1MB.
```nim
let img = Get ^images(subs).binary
```
